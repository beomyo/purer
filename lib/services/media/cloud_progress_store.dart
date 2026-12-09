import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:purer/services/common/services.dart';
import 'package:flutter/foundation.dart';

// Bulk, mostly-append data that must not live in `SharedPreferences`.
//
// The folder-progress hash sets alone can hold 200 000 entries, plus a few
// thousand playback positions, visited folders and image dimensions. Every one
// of those writes rewrote the *entire* preferences file (and its in-memory
// map), so a flush every ten seconds competed with the scroll that produced it,
// and a cold start parsed the same megabytes synchronously before the first
// frame could be built.
//
// It is now one JSON file in the app's private files directory, keyed by the
// same setting keys, written in the background and parsed once, off the UI
// isolate when it is large. The settings layer keeps its `List<String>` rows
// exactly as before, so nothing that reads or writes them had to change.
class CloudProgressStore {
  static const String _fileName = 'cloud_progress.json';
  static const int _version = 1;
  // a write this soon after the previous one is folded into it, so a burst of
  // tiles recording progress causes one file write instead of dozens
  static const Duration _writeDelay = Duration(milliseconds: 800);
  // below this the JSON fits in a frame; above it, decoding moves off the UI
  // isolate (the same threshold the WebDAV listing uses for its XML)
  static const int _isolateThreshold = 256 * 1024;

  final Map<String, List<String>> _rows = {};
  bool _ready = false;
  bool _dirty = false;
  Timer? _writeTimer;
  Future<void>? _loadFuture;
  Future<void>? _writeFuture;
  File? _file;

  // true once the file (or the migrated legacy values) has been read: before
  // that, callers must not treat an empty map as "no progress recorded"
  bool get ready => _ready;

  List<String>? rows(String key) => _rows[key];

  // Replaces the whole in-memory store without touching the file, and marks it
  // ready: a test sets up the rows it needs without the app's storage
  // services.
  void replaceRowsForTest(Map<String, List<String>> rows) {
    _rows
      ..clear()
      ..addAll(rows);
    _ready = true;
  }

  // replaces the rows of one key. `null` removes the key.
  void setRows(String key, List<String>? rows) {
    if (rows == null) {
      if (_rows.remove(key) == null) return;
    } else {
      _rows[key] = rows;
    }
    _dirty = true;
    _writeTimer?.cancel();
    _writeTimer = Timer(_writeDelay, () => unawaited(flush()));
  }

  Future<File> _resolveFile() async {
    final existing = _file;
    if (existing != null) return existing;
    final dirPath = await storageService.getFilesDirectory();
    final dir = Directory(dirPath.isEmpty ? '${await storageService.getExternalCacheDirectory()}/store' : dirPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return _file = File('${dir.path}/$_fileName');
  }

  // Reads the file once. `legacyReader` supplies the values that used to live in
  // the preferences (empty on a clean install); they are migrated into this
  // file and then removed from there.
  Future<void> load({
    required List<String>? Function(String key) legacyReader,
    required List<String> Function() legacyKeys,
    required Future<void> Function(String key) legacyRemover,
  }) {
    final pending = _loadFuture;
    if (pending != null) return pending;
    final future = _load(legacyReader, legacyKeys, legacyRemover);
    _loadFuture = future;
    return future;
  }

  Future<void> _load(
    List<String>? Function(String key) legacyReader,
    List<String> Function() legacyKeys,
    Future<void> Function(String key) legacyRemover,
  ) async {
    try {
      final file = await _resolveFile();
      Map<String, Object?>? decoded;
      if (await file.exists()) {
        final text = await file.readAsString();
        if (text.isNotEmpty) {
          decoded = text.length > _isolateThreshold ? await Isolate.run(() => _decode(text)) : _decode(text);
        }
      }
      final values = decoded?['values'];
      if (values is Map) {
        for (final entry in values.entries) {
          final key = entry.key;
          final value = entry.value;
          if (key is! String || value is! List) continue;
          _rows[key] = value.whereType<String>().toList();
        }
      } else {
        // first run with this store: take over what SharedPreferences still
        // holds, then drop it so the preferences file stops carrying it
        var migrated = false;
        for (final key in legacyKeys()) {
          final legacy = legacyReader(key);
          if (legacy == null || legacy.isEmpty) continue;
          _rows[key] = legacy;
          await legacyRemover(key);
          migrated = true;
        }
        if (migrated) {
          _dirty = true;
          unawaited(flush());
        }
      }
    } catch (error) {
      // an unreadable store must not stop the app: the next flush rewrites it
      debugPrint('cloud progress load failed error=$error');
    } finally {
      _ready = true;
    }
  }

  static Map<String, Object?>? _decode(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  // Writes now, instead of waiting for the debounce (page disposal, app
  // shutdown).
  Future<void> flush() {
    _writeTimer?.cancel();
    _writeTimer = null;
    if (!_dirty) return _writeFuture ?? Future.value();
    // one write at a time: two concurrent renames of the same temp file would
    // race and could lose the newer content
    final pending = _writeFuture;
    if (pending != null) {
      // the running write captured the state before this change: chain another
      return pending.then((_) => flush());
    }
    late final Future<void> future;
    future = _write().whenComplete(() {
      if (identical(_writeFuture, future)) _writeFuture = null;
    });
    _writeFuture = future;
    return future;
  }

  Future<void> _write() async {
    _dirty = false;
    final payload = jsonEncode({
      'version': _version,
      'values': {
        for (final entry in _rows.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value,
      },
    });
    try {
      final file = await _resolveFile();
      // rename over the target, so a crash never leaves a half written store
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(payload, flush: false);
      await temp.rename(file.path);
    } catch (error) {
      debugPrint('cloud progress write failed error=$error');
      // try again on the next flush
      _dirty = true;
    }
  }
}

final cloudProgressStore = CloudProgressStore();
