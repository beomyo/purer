import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/webdav_client.dart';

// Keeps the browsing record of several devices on one account together.
//
// The record is a single JSON file next to the shared thumbnail cache
// (`<cache folder>/config/browsing.json`). It holds the last folder opened, the
// per-folder browsing progress, the dimmed "already seen" files, the scroll
// offsets, the per-folder layouts and the video playback positions, so a phone
// and a tablet that share an account continue from the same place.
//
// Merging never replaces the stored file with what this device happens to know:
// the file is read, both sides are merged (counts never go down, marks are
// unioned, the single last-location entry is decided by its timestamp) and the
// merged result is written back. A device may therefore write the whole file
// without losing what another device recorded in the meantime.
class CloudProgressSync {
  // the record is a progress backup, not user data: a lost write only costs a
  // stale position, so every request stays short
  static const Duration _timeout = Duration(seconds: 20);
  // an unreachable cache server pauses retries for a while instead of making
  // every start, folder change and app resume wait for its own timeout
  static const Duration _backOff = Duration(seconds: 60);
  // edits made while the app runs are written once they settle
  static const Duration _writeDelay = Duration(seconds: 2);
  // a sync that took nothing from the shared copy and has no new local state
  // does not upload again; nor does one that runs again within this window
  // (browsing through folders opens one after another)
  static const Duration _minWriteInterval = Duration(seconds: 30);

  DateTime? _unavailableUntil;
  Future<bool>? _syncing;
  bool _dirty = false;
  DateTime? _lastWriteAt;
  Timer? _writeTimer;
  bool _disabledLogged = false;

  bool get isAvailable => settings.cloudProgressSyncEnabled && settings.cloudThumbnailCacheReady;

  // Pulls the shared record, merges it in and writes the merged result back.
  // Runs once at a time: the app start, regaining focus and opening a folder
  // may all ask together.
  //
  // `force` writes even right after a previous write (leaving the app, a video
  // position that matters).
  Future<bool> sync({bool force = false}) {
    if (!isAvailable) {
      if (!_disabledLogged) {
        _disabledLogged = true;
        purerLog.debug(PurerLogCategory.cache, '浏览记录同步未启用（需要启用共用缩略图缓存并选择文件夹）');
      }
      return Future.value(false);
    }
    final unavailableUntil = _unavailableUntil;
    if (unavailableUntil != null && DateTime.now().isBefore(unavailableUntil)) return Future.value(false);
    final running = _syncing;
    if (running != null) return running;
    final future = _sync(force: force).whenComplete(() => _syncing = null);
    _syncing = future;
    return future;
  }

  // Schedules a write of this device's state into the shared record, merging
  // whatever is there first. Returns a future that completes when the record is
  // written, for the callers that already have something to await on.
  Future<void> scheduleWrite() {
    if (!isAvailable) return Future.value();
    settings.cloudProgressSyncPending = true;
    _dirty = true;
    _writeTimer?.cancel();
    final completer = Completer<void>();
    _writeTimer = Timer(_writeDelay, () async {
      _writeTimer = null;
      if (!_dirty) {
        completer.complete();
        return;
      }
      _dirty = false;
      await sync();
      completer.complete();
    });
    return completer.future;
  }

  // Writes now, for the moments where the process may go away (leaving the
  // app, moving to the background).
  Future<void> flush() async {
    _writeTimer?.cancel();
    _writeTimer = null;
    if (!_dirty) return;
    _dirty = false;
    await sync(force: true);
  }

  WebDavClient? _client() {
    final root = settings.cloudThumbnailCacheFolderUrl;
    if (root == null || root.isEmpty) return null;
    final server = cloudRegistry.serverForUrl(root);
    if (server == null) return null;
    final client = cloudRegistry.clientForServer(server);
    return client is WebDavClient ? client : null;
  }

  Future<bool> _sync({bool force = false}) async {
    final client = _client();
    final fileUrl = settings.cloudPortableConfigFile;
    if (client == null || fileUrl == null) return false;
    // a local change still waiting to be published is written even when this
    // sync takes nothing from the shared copy
    final pending = settings.cloudProgressSyncPending;
    try {
      Object? remote;
      var reachable = true;
      try {
        final bytes = await client.getBytes(fileUrl).timeout(_timeout);
        remote = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      } on CloudException catch (error) {
        if (error.statusCode != 404) {
          // the record could not be read: merging would forget what it holds,
          // so the local read below is skipped and only a pending write goes
          reachable = false;
          _unavailableUntil = DateTime.now().add(_backOff);
        }
      } on FormatException {
        // a truncated record from an interrupted write: replace it
      }

      final merged = reachable && settings.importCloudBrowsingState(remote);
      if (!reachable && !pending) return false;
      // a background sync writes only when there is something to publish; the
      // last location and the progress are read at start, so a run that took
      // nothing and has nothing new would touch the file (and every other
      // device's copy of it) for no reason
      final recentlyWritten = _lastWriteAt != null && DateTime.now().difference(_lastWriteAt!) < _minWriteInterval;
      if (!force && !merged && !settings.cloudProgressSyncPending) return false;
      if (!force && recentlyWritten && !merged) return false;
      // the shared copy is rewritten even when nothing could be merged: it
      // carries the merged result, not merely this device's own state
      final data = utf8.encode(const JsonEncoder.withIndent('  ').convert(settings.exportCloudBrowsingState()));
      await _write(client, fileUrl, data);
      settings.cloudProgressSyncPending = false;
      _lastWriteAt = DateTime.now();
      _unavailableUntil = null;
      purerLog.info(
        PurerLogCategory.cache,
        '浏览记录已${merged ? '合并并同步' : '同步'} folders=${settings.cloudProgressFolderCount} visits=${settings.cloudVisited.length}',
      );
      return merged;
    } on CloudException catch (error) {
      settings.cloudProgressSyncPending = true;
      _unavailableUntil = DateTime.now().add(_backOff);
      purerLog.warn(PurerLogCategory.cache, '同步浏览记录失败 error=$error');
      return false;
    } on TimeoutException {
      settings.cloudProgressSyncPending = true;
      _unavailableUntil = DateTime.now().add(_backOff);
      purerLog.warn(PurerLogCategory.cache, '同步浏览记录超时');
      return false;
    } catch (error) {
      settings.cloudProgressSyncPending = true;
      _unavailableUntil = DateTime.now().add(_backOff);
      purerLog.warn(PurerLogCategory.cache, '同步浏览记录失败 error=$error');
      return false;
    }
  }

  Future<void> _write(WebDavClient client, String fileUrl, List<int> bytes) async {
    await _ensureFolder(client, fileUrl);
    try {
      await client.putBytes(fileUrl, Uint8List.fromList(bytes)).timeout(_timeout);
    } on CloudException catch (error) {
      // The folder chain is created one level at a time and may have been
      // removed on the server since (a cache cleanup, another device). A 404 or
      // 409 is the server saying the parent is not there: create it again and
      // upload once more.
      final status = error.statusCode;
      if (status != 404 && status != 409) rethrow;
      _ensured.clear();
      await _ensureFolder(client, fileUrl);
      await client.putBytes(fileUrl, Uint8List.fromList(bytes)).timeout(_timeout);
    }
  }

  // creates the folders leading to the record, one level at a time: MKCOL does
  // not create intermediate collections, and every level may legitimately
  // already exist (405)
  final Set<String> _ensured = {};

  Future<void> _ensureFolder(WebDavClient client, String fileUrl) async {
    final folder = settings.cloudPortableConfigFolder;
    if (folder == null) return;
    if (_ensured.contains(folder)) return;
    final root = settings.cloudThumbnailCacheFolderUrl;
    final levels = <String>[];
    var base = root == null || root.isEmpty ? folder : (root.endsWith('/') ? root : '$root/');
    if (!_ensured.contains(base)) levels.add(base);
    if (folder.startsWith(base) && folder.length > base.length) {
      for (final segment in folder.substring(base.length).split('/').where((s) => s.isNotEmpty)) {
        base = '$base$segment/';
        levels.add(base);
      }
    }
    for (final level in levels) {
      if (_ensured.contains(level)) continue;
      try {
        await client.makeDirectory(level).timeout(_timeout);
      } on CloudException catch (error) {
        // 405 (already a collection) and 409 (its parent was created by the
        // previous step a moment ago) are both fine here
        final status = error.statusCode;
        if (status != 405 && status != 409) rethrow;
      }
      _ensured.add(level);
    }
  }
}

final cloudProgressSync = CloudProgressSync();
