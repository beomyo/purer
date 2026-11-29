import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/utils/cloud_url.dart';
import 'package:flutter/foundation.dart';

// Severity of a log record. The log page colors the records by level, and the
// user can filter on them.
enum PurerLogLevel {
  debug('调试'),
  info('信息'),
  success('成功'),
  warn('警告'),
  error('错误');

  final String label;

  new(this.label);

  // the on-disk/plain text name, stable so logs can be grepped
  String get key => switch (this) {
    PurerLogLevel.debug => 'DEBUG',
    PurerLogLevel.info => 'INFO',
    PurerLogLevel.success => 'OK',
    PurerLogLevel.warn => 'WARN',
    PurerLogLevel.error => 'ERROR',
  };
}

// What a record is about, so the log page can filter on it (and the user can
// follow one kind of operation without the noise of the others).
enum PurerLogCategory {
  app('应用'),
  network('网络'),
  thumbnail('缩略图'),
  scrape('刮削'),
  cache('缓存'),
  video('视频');

  final String label;

  new(this.label);

  String get key => switch (this) {
    PurerLogCategory.app => 'APP',
    PurerLogCategory.network => 'NET',
    PurerLogCategory.thumbnail => 'THUMB',
    PurerLogCategory.scrape => 'SCRAPE',
    PurerLogCategory.cache => 'CACHE',
    PurerLogCategory.video => 'VIDEO',
  };
}

class PurerLogRecord {
  final DateTime time;
  final PurerLogLevel level;
  final PurerLogCategory category;
  final String message;

  const new(this.time, this.level, this.category, this.message);

  String get timeText => '${_two(time.hour)}:${_two(time.minute)}:${_two(time.second)}.${time.millisecond.toString().padLeft(3, '0')}';

  String get dateTimeText => '${time.year}-${_two(time.month)}-${_two(time.day)} $timeText';

  String toLine() => '$dateTimeText ${level.key.padRight(5)} [${category.key.padRight(6)}] $message';

  static String _two(int value) => value.toString().padLeft(2, '0');

  // reads back a line written by `toLine` (the previous launch's log)
  static PurerLogRecord? fromLine(String line) {
    final match = _linePattern.firstMatch(line);
    if (match == null) return null;
    try {
      final time = DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4)!),
        int.parse(match.group(5)!),
        int.parse(match.group(6)!),
        int.parse(match.group(7)!),
      );
      final level = PurerLogLevel.values.firstWhere((v) => v.key == match.group(8));
      final category = PurerLogCategory.values.firstWhere((v) => v.key == match.group(9));
      return PurerLogRecord(time, level, category, match.group(10) ?? '');
    } catch (_) {
      return null;
    }
  }

  static final _linePattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})\.(\d{3}) ([A-Z]+) +\[([A-Z]+) *\] ?(.*)$');
}

// In-memory ring buffer of the operations of the app, with an optional
// best-effort copy on disk so a problem can still be diagnosed after a restart.
//
// Every call is cheap when logging is turned off (`enabled` is read first), and
// the buffer is bounded, so the instrumentation can stay in the hot paths
// (network requests, thumbnail extraction) without growing memory over time.
class PurerLog {
  static const int maxRecords = 4000;
  // how much of the previous launch's log is kept in memory for the log page
  static const int maxPreviousRecords = 2000;
  // a crash/post-mortem copy, capped so it cannot grow without bound
  static const int maxFileBytes = 2 << 20;
  // records reach the file quickly: after a native crash (or a kill by the
  // system) only what was already written survives
  static const int flushDelayMillis = 1000;
  static const int urgentFlushDelayMillis = 200;

  final List<PurerLogRecord> _records = [];
  final List<PurerLogRecord> _previousRecords = [];
  final ValueNotifier<int> revision = ValueNotifier(0);

  final StringBuffer _pending = StringBuffer();
  Timer? _flushTimer;
  File? _file;
  File? _previousFile;
  bool _fileUnavailable = false;
  Future<void>? _persistence;
  Future<void> _flushChain = Future.value();

  bool get enabled => settings.cloudLogEnabled;

  // oldest first, so the log page can show the newest at the top
  List<PurerLogRecord> get records => _records;

  // The tail of the log of the launch before this one. A crash is diagnosed
  // from what was written before it; without this the buffer starts empty and
  // the evidence is gone after every restart.
  List<PurerLogRecord> get previousRecords => _previousRecords;

  void log(PurerLogLevel level, PurerLogCategory category, String message) {
    if (!enabled) return;
    final record = PurerLogRecord(DateTime.now(), level, category, message);
    _records.add(record);
    if (_records.length > maxRecords) {
      _records.removeRange(0, _records.length - maxRecords);
    }
    revision.value++;
    if (kDebugMode) {
      debugPrint('[${category.key}] ${level.key} $message');
    }
    _pending.writeln(record.toLine());
    _scheduleFlush(urgent: level == PurerLogLevel.warn || level == PurerLogLevel.error);
  }

  void _scheduleFlush({bool urgent = false}) {
    if (urgent) {
      _flushTimer?.cancel();
      _flushTimer = null;
    } else if (_flushTimer != null) {
      return;
    }
    _flushTimer = Timer(Duration(milliseconds: urgent ? urgentFlushDelayMillis : flushDelayMillis), () {
      _flushTimer = null;
      unawaited(_flushToFile());
    });
  }

  void debug(PurerLogCategory category, String message) => log(PurerLogLevel.debug, category, message);

  void info(PurerLogCategory category, String message) => log(PurerLogLevel.info, category, message);

  void success(PurerLogCategory category, String message) => log(PurerLogLevel.success, category, message);

  void warn(PurerLogCategory category, String message) => log(PurerLogLevel.warn, category, message);

  void error(PurerLogCategory category, String message) => log(PurerLogLevel.error, category, message);

  // Called once at startup, before the first log record: the log of the
  // previous launch is rotated to `purer.previous.log` and its tail is read
  // back into memory, so the log page shows both launches.
  Future<void> initPersistence() => _persistence ??= _initPersistence();

  Future<void> _initPersistence() async {
    try {
      await _initPersistenceUnsafe();
    } catch (_) {
      _fileUnavailable = true;
    }
  }

  Future<void> _initPersistenceUnsafe() async {
    final dir = await _logDirectory();
    if (dir == null) return;
    final current = File('${dir.path}/purer.log');
    final previous = File('${dir.path}/purer.previous.log');
    _file = current;
    if (!await current.exists()) return;
    try {
      if (await previous.exists()) await previous.delete();
      await current.rename(previous.path);
    } catch (_) {
      // rotation failed (storage busy): keep appending to the same file instead
      // of losing the new records
      _previousFile = null;
      return;
    }
    _previousFile = previous;
    try {
      final lines = const LineSplitter().convert(await previous.readAsString());
      final start = lines.length > maxPreviousRecords ? lines.length - maxPreviousRecords : 0;
      for (var i = start; i < lines.length; i++) {
        final record = PurerLogRecord.fromLine(lines[i]);
        if (record != null) _previousRecords.add(record);
      }
      if (_previousRecords.isNotEmpty) revision.value++;
    } catch (_) {
      // the history is a bonus; the current session still logs
    }
  }

  void clear() {
    _records.clear();
    _previousRecords.clear();
    _pending.clear();
    revision.value++;
    unawaited(_truncateFiles());
  }

  String exportText() {
    final buffer = StringBuffer();
    if (_previousRecords.isNotEmpty) {
      buffer.writeln('===== 上次启动 =====');
      for (final record in _previousRecords) {
        buffer.writeln(record.toLine());
      }
    }
    if (_records.isNotEmpty) {
      buffer.writeln('===== 本次启动 =====');
      for (final record in _records) {
        buffer.writeln(record.toLine());
      }
    }
    return buffer.toString().trimRight();
  }

  Future<File?> exportFile() async {
    final file = await _sureFile();
    if (file == null) return null;
    try {
      await file.writeAsString(exportText(), flush: true);
      return file;
    } catch (_) {
      return null;
    }
  }

  // The complete log for the user to save: the previous launch, then the
  // on-disk history of this one plus anything still pending. `header` carries
  // what a diagnosis needs to identify the app, the device and the current
  // transfers.
  Future<String> exportCompleteText({String? header}) async {
    await initPersistence();
    await _flushToFile();
    final buffer = StringBuffer();
    if (header != null && header.trim().isNotEmpty) {
      buffer.writeln(header.trimRight());
      buffer.writeln();
    }
    var wrote = false;
    final previous = await _readFile(_previousFile, fallback: _previousRecords);
    if (previous.trim().isNotEmpty) {
      buffer.writeln('===== 上次启动 =====');
      buffer.writeln(previous.trimRight());
      buffer.writeln();
      wrote = true;
    }
    final current = await _readFile(_file, fallback: _records);
    if (current.trim().isNotEmpty) {
      buffer.writeln('===== 本次启动 =====');
      buffer.writeln(current.trimRight());
      wrote = true;
    }
    if (!wrote) buffer.writeln('（无日志记录）');
    return buffer.toString();
  }

  Future<String> _readFile(File? file, {required List<PurerLogRecord> fallback}) async {
    if (file != null) {
      try {
        if (await file.exists()) {
          final text = await file.readAsString();
          if (text.trim().isNotEmpty) return text;
        }
      } catch (_) {
        // fall back to the in-memory records below
      }
    }
    return fallback.map((r) => r.toLine()).join('\n');
  }

  // hides credentials that may be embedded in a URL (`scheme://user:pass@host`),
  // and decodes the path so Chinese folder names are readable in the log
  static String redactUrl(String url) {
    final schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return decodeCloudUrl(url);
    final at = url.indexOf('@', schemeEnd + 3);
    if (at < 0) return decodeCloudUrl(url);
    // only redact when the `@` belongs to the authority, not to a path segment
    final authorityEnd = url.indexOf('/', schemeEnd + 3);
    if (authorityEnd >= 0 && at > authorityEnd) return decodeCloudUrl(url);
    return decodeCloudUrl('${url.substring(0, schemeEnd + 3)}***@${url.substring(at + 1)}');
  }

  Future<Directory?> _logDirectory() async {
    try {
      final root = await storageService.getExternalCacheDirectory();
      final dir = Directory('$root/logs');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (_) {
      _fileUnavailable = true;
      return null;
    }
  }

  Future<File?> _sureFile() async {
    if (_fileUnavailable) return null;
    // always wait for the rotation, even when `_file` is already set: it is
    // assigned before the previous log is moved, and an append racing a rename
    // would put this launch's first lines into the previous one
    await initPersistence();
    return _fileUnavailable ? null : _file;
  }

  // Flushes are serialized: a timer, an urgent warning and an export can ask
  // for one at the same time, and two appends reading the same pending buffer
  // would duplicate lines or lose them.
  Future<void> _flushToFile() {
    final next = _flushChain.then((_) => _flushToFileNow());
    _flushChain = next.catchError((_) {});
    return next;
  }

  Future<void> _flushToFileNow() async {
    if (_pending.isEmpty) return;
    final file = await _sureFile();
    final text = _pending.toString();
    _pending.clear();
    if (file == null) return;
    try {
      if (await file.exists() && await file.length() > maxFileBytes) {
        // rewrite with the newest history instead of growing without bound;
        // the previous launch lives in its own file and is not duplicated here
        await file.writeAsString(_records.map((r) => r.toLine()).join('\n'), flush: true);
        return;
      }
      await file.writeAsString(text, mode: FileMode.append, flush: true);
    } catch (_) {
      _fileUnavailable = true;
    }
  }

  Future<void> _truncateFiles() async {
    for (final file in [_file, _previousFile]) {
      if (file == null) continue;
      try {
        if (await file.exists()) await file.writeAsString('', flush: true);
      } catch (_) {
        // ignore
      }
    }
  }
}

final purerLog = PurerLog();
