import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/common/services.dart';
import 'package:flutter/foundation.dart';

// simple LRU disk cache for downloaded cloud payloads (WebDAV),
// keyed by URL via a stable FNV-1a hash
class CloudDiskCache {
  // the budget is a user setting; it is read on every check so a change (and a
  // trim) applies at once. A budget of 0 means unlimited: nothing is evicted
  // until the user changes the setting or clears the cache.
  bool get _unlimited => settings.cloudDiskCacheSizeMb <= 0;
  int get _maxBytes => _unlimited ? 0 : settings.cloudDiskCacheSizeMb << 20;
  // trim below the limit so the directory is not rescanned on every write
  int get _evictTargetBytes => (_maxBytes * 0.8).round();
  bool get _overBudget => !_unlimited && (_totalBytes ?? 0) > _maxBytes;
  // 64 bit FNV-1a: with a 32 bit key a library of a few thousand files has a
  // measurable chance of two URLs colliding, and a collision serves one file's
  // bytes for another (which then never decodes)
  static const int _fnvOffset = 0xcbf29ce484222325;
  static const int _fnvPrime = 0x100000001b3;

  Directory? _dir;
  // tests point the cache at a temporary directory instead of the app cache
  final Directory? _directoryOverride;

  new({Directory? directory}) : _directoryOverride = directory;

  // rough total of the cached files, so a write does not have to list and stat
  // the whole directory (which used to happen once per downloaded image).
  // Null while the initial scan is still running; writes made during the scan
  // are summed in `_pendingBytes` and merged into its result.
  int? _totalBytes;
  int _pendingBytes = 0;
  // the scan in progress, shared by every caller that needs the total
  Future<void>? _scanFuture;
  // bumped by `clear`: a scan that finishes afterwards must not resurrect a
  // total for a directory that no longer exists
  int _generation = 0;
  // writes, removals and clears are serialized: they all read and rewrite
  // `_totalBytes` and the directory, and running several at once used to
  // corrupt the accounting (or race an eviction with a fresh write)
  Future<void> _ioQueue = Future.value();
  // the eviction in flight. It is deliberately kept OUT of `_ioQueue`: it
  // rescans the whole directory (list + stat per file), and every tile's write
  // used to queue behind that walk, so a burst of thumbnails stalled for
  // seconds whenever the cache went over budget.
  Future<void>? _evictFuture;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _ioQueue.then((_) => action());
    // keep the chain alive when an action throws: its own caller still gets
    // the error, but the next queued action must run
    _ioQueue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<Directory> _cacheDir() async {
    final existing = _dir;
    if (existing != null) return existing;
    final override = _directoryOverride;
    final dir = override ?? Directory('${await storageService.getExternalCacheDirectory()}/cloud');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _dir = dir;
    return dir;
  }

  static String _key(String url) {
    var hash = _fnvOffset;
    for (final codeUnit in url.codeUnits) {
      hash ^= codeUnit;
      // multiplication wraps at 64 bits, which is what FNV wants
      hash *= _fnvPrime;
    }
    return hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
  }

  Future<File> _fileFor(String url) async {
    final dir = await _cacheDir();
    return File('${dir.path}/${_key(url)}');
  }

  // total size on disk, for the settings page. Scans the directory once when
  // the running total is not known yet.
  Future<int> usageBytes() async {
    final known = _totalBytes;
    if (known != null) return known;
    await _ensureTotal();
    return _totalBytes ?? 0;
  }

  // Recomputes the total in the background. `put` used to await this scan
  // before the first thumbnail could decode, which made the first image of a
  // session wait for a full directory walk.
  Future<void> _ensureTotal() {
    if (_totalBytes != null) return Future.value();
    final pending = _scanFuture;
    if (pending != null) return pending;
    final generation = _generation;
    late final Future<void> future;
    future = _refreshTotal(generation).whenComplete(() {
      if (identical(_scanFuture, future)) _scanFuture = null;
    });
    _scanFuture = future;
    return future;
  }

  Future<void> _refreshTotal(int generation) async {
    try {
      final total = await _scanTotal(await _cacheDir());
      // the cache was cleared while the scan ran: its result is stale
      if (generation != _generation) return;
      // writes made while scanning were already applied to their files, so the
      // scanned total does not include them: merge their delta. (A file the
      // scan happened to catch after it was written may be counted twice,
      // which a rough cache total tolerates.)
      _totalBytes = total + _pendingBytes;
      _pendingBytes = 0;
      if (_overBudget) _scheduleEvict();
    } catch (error) {
      debugPrint('cloud cache scan failed error=$error');
    }
  }

  Future<int> _scanTotal(Directory dir) async {
    var total = 0;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      try {
        total += (await entity.stat()).size;
      } catch (_) {
        // a file removed while scanning
      }
    }
    return total;
  }

  // cheap existence check: a tile only needs to know whether an entry is there
  // (e.g. a sprite animation), not its bytes
  Future<bool> has(String url) async {
    try {
      final file = await _fileFor(url);
      return await file.exists();
    } catch (_) {
      return false;
    }
  }

  // The first `count` bytes of a cached payload, without reading the whole
  // file. A thumbnail copy keeps its decoded size in a 4 byte header, so
  // deciding whether a copy is large enough used to pull the entire JPEG into
  // memory just to read those four bytes.
  Future<Uint8List?> readHeader(String url, int count) async {
    if (count <= 0) return null;
    RandomAccessFile? handle;
    try {
      final file = await _fileFor(url);
      if (!await file.exists()) return null;
      handle = await file.open();
      final length = await handle.length();
      if (length <= 0) return null;
      return await handle.read(math.min(count, length));
    } catch (error) {
      debugPrint('cloud cache header read failed for $url error=$error');
      return null;
    } finally {
      try {
        await handle?.close();
      } catch (_) {
        // already closed
      }
    }
  }

  Future<Uint8List?> get(String url) async {
    try {
      final file = await _fileFor(url);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      // touch for LRU, but not on every read: a stat is much cheaper than a
      // metadata write, and an hour of resolution is plenty for eviction order
      try {
        final modified = (await file.stat()).modified;
        if (DateTime.now().difference(modified) > const Duration(hours: 1)) {
          await file.setLastModified(DateTime.now());
        }
      } catch (_) {
        // best effort
      }
      return bytes;
    } catch (error) {
      debugPrint('cloud cache read failed for $url error=$error');
      return null;
    }
  }

  Future<void> put(String url, Uint8List bytes) {
    return _serialized(() async {
      try {
        final file = await _fileFor(url);
        final stat = await file.stat();
        final previous = stat.type == FileSystemEntityType.notFound ? 0 : stat.size;
        // write to a sibling file and rename it over the target, so a reader
        // (or a crash) never observes a half written payload
        final temp = File('${file.path}.tmp');
        // this is a cache: losing the last writes on a crash only costs a
        // re-download, while flushing would force an fsync for every tile
        await temp.writeAsBytes(bytes, flush: false);
        await temp.rename(file.path);
        final delta = bytes.length - previous;
        final total = _totalBytes;
        if (total == null) {
          // the directory total is still unknown: keep the delta aside and let
          // the scan in progress add it, instead of marking the total known
          // (which used to cancel the scan and lose every earlier file)
          _pendingBytes += delta;
          unawaited(_ensureTotal());
        } else {
          _totalBytes = math.max(0, total + delta);
          // not awaited: the caller is a network slot that must be released as
          // soon as the bytes are written, and eviction rescans the directory
          _scheduleEvict();
        }
      } catch (error) {
        debugPrint('cloud cache write failed for $url error=$error');
      }
    });
  }

  Future<void> remove(String url) {
    return _serialized(() async {
      try {
        final file = await _fileFor(url);
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.notFound) return;
        await file.delete();
        final total = _totalBytes;
        if (total == null) {
          _pendingBytes -= stat.size;
        } else {
          _totalBytes = math.max(0, total - stat.size);
        }
      } catch (error) {
        debugPrint('cloud cache remove failed for $url error=$error');
      }
    });
  }

  // Starts an eviction unless one is already running. Runs outside `_ioQueue`
  // on purpose: it rescans the directory, and holding the write chain for that
  // long made every queued thumbnail wait for the walk.
  void _scheduleEvict() {
    if (_unlimited || !_overBudget) return;
    if (_evictFuture != null) return;
    late final Future<void> future;
    future = _evict()
        .catchError((Object error) => debugPrint('cloud cache eviction failed error=$error'))
        .whenComplete(() {
          if (identical(_evictFuture, future)) _evictFuture = null;
          // writes that landed while this ran may have pushed it over again
          if (_overBudget) _scheduleEvict();
        });
    _evictFuture = future;
  }

  // rescans the directory and drops the oldest files down to the trim target.
  // It rewrites `_totalBytes` from its own scan, so it is self correcting; a
  // write that lands while it runs may make the total momentarily imprecise,
  // which a cache can afford (the next scan fixes it).
  Future<void> _evict() async {
    // no budget: the scan is still useful for `usageBytes`, but nothing is
    // removed
    if (_unlimited) return;
    final generation = _generation;
    try {
      final dir = await _cacheDir();
      final entries = <(File, FileStat)>[];
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          entries.add((entity, stat));
          total += stat.size;
        } catch (_) {
          // removed while scanning
        }
      }
      // the cache was cleared (or its budget lifted) while this ran: its
      // result describes a directory that no longer exists
      if (generation != _generation || _unlimited) return;
      _totalBytes = total;
      if (total <= _maxBytes) return;
      entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (file, stat) in entries) {
        if (total <= _evictTargetBytes) break;
        try {
          await file.delete();
          total -= stat.size;
        } catch (_) {
          // already gone
        }
      }
      if (generation != _generation) return;
      _totalBytes = total;
    } catch (error) {
      debugPrint('cloud cache eviction failed error=$error');
    }
  }

  // applies a lowered budget right away (from the settings page)
  Future<void> trim() async {
    if (_unlimited) return;
    await _ensureTotal();
    if (!_overBudget) return;
    final pending = _evictFuture;
    if (pending != null) {
      await pending;
      return;
    }
    _scheduleEvict();
    await _evictFuture;
  }

  Future<void> clear() {
    return _serialized(() async {
      try {
        final dir = await _cacheDir();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
        _dir = null;
        // a scan started before this point must not restore the old total
        _generation++;
        _scanFuture = null;
        _pendingBytes = 0;
        _totalBytes = 0;
      } catch (error) {
        debugPrint('cloud cache clear failed error=$error');
      }
    });
  }
}

final cloudDiskCache = CloudDiskCache();
