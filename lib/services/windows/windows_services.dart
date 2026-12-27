import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:purer/ref/mime_types.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/device_service.dart';
import 'package:purer/services/share_service.dart';
import 'package:purer/services/storage_service.dart';
import 'package:purer/services/window_service.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer_model/purer_model.dart';

// ---------------------------------------------------------------------------
// Device / window
//
// On Windows the cloud app's platform bridge is much smaller than on Android:
// there is no MediaStore, no SAF, no Activity lifecycle to mirror. These
// implementations replace the Android method-channel services for the parts
// the cloud path actually calls, and return safe defaults for the rest.

class WindowsDeviceService implements DeviceService {
  @override
  Future<Map<String, Object?>> getCapabilities() async => <String, Object?>{
    // none of the Android-only capabilities exist here; the cloud UI reads
    // these flags only for Android-specific behaviour (cutouts, PiP, dynamic
    // colour availability, edge-to-edge)
    'canPinShortcut': false,
    'canRenderSubdivisionFlagEmojis': true,
    'canRequestMediaManagementPermission': false,
    'canRequestNotificationPermission': false,
    'hasGeocoder': false,
    'isDynamicColorAvailable': true, // Windows accent colour via dynamic_color
    'showPinShortcutFeedback': false,
    'supportEdgeToEdgeUIMode': false,
    'supportPictureInPicture': false,
  };

  @override
  Future<List<ui.Locale>> getLocales() async {
    // the UI ships in Simplified Chinese only; the platform locale is unused
    return const [ui.Locale('zh', 'CN')];
  }

  @override
  Future<void> setLocaleConfig(List<ui.Locale> locales) async {}

  @override
  Future<int?> getFirstDayOfWeekIndex() async {
    // Windows' zh-CN region defaults to Monday; this API uses 0 = Sunday
    return 1;
  }

  @override
  Future<int> getMediaPerformanceClass() async => 0;

  @override
  Future<double?> getWidgetCornerRadiusPx() async => 8;

  @override
  Future<bool> isLocked() async => false;

  @override
  Future<bool> isSystemFilePickerEnabled() async => true;

  @override
  Future<bool> isMediaManagementGranted() async => true;

  @override
  Future<void> requestMediaManagementPermission() async {}

  @override
  Future<Map<MemorySizeType, int?>> getHeapSizes(Set<MemorySizeType> types) async {
    final rss = ProcessInfo.currentRss;
    return {for (final type in types) type: rss};
  }

  @override
  Future<Map<MemorySizeType, int?>> getRamSizes(Set<MemorySizeType> types) async {
    final total = totalPhysicalMemoryBytes();
    final values = <MemorySizeType, int?>{
      MemorySizeType.total: total,
      MemorySizeType.advertised: total,
      MemorySizeType.max: total,
    };
    return {for (final type in types) type: values[type]};
  }

  @override
  Future<void> requestGarbageCollection() async {
    // nothing to do: the VM's GC runs on its own
  }
}

class WindowsWindowService implements WindowService {
  bool _fullScreen = false;

  @override
  Future<bool> isActivity() async => true;

  @override
  Future<void> keepScreenOn(bool on) async => setKeepScreenOn(on);

  @override
  Future<void> secureScreen(bool on) async {
    // no Android FLAG_SECURE equivalent needed
  }

  @override
  Future<void> setStatusBarHidden(bool hidden) async {
    // On Windows "full screen" is the whole window going borderless fullscreen
    // (the setting keeps its name and meaning: use the whole screen).
    if (_fullScreen == hidden) return;
    _fullScreen = hidden;
    await windowsWindow.setFullscreen(hidden);
  }

  @override
  Future<bool> isCrossWindowBlurEnabled() async => true;

  @override
  Future<bool> isInMultiWindowMode() async => false;

  @override
  Future<bool> isInPictureInPictureMode() async => false;

  @override
  Future<bool> isRotationLocked() async => false;

  @override
  Future<int> getOrientation() async => 0;

  @override
  Future<void> requestOrientation([Orientation? orientation]) async {
    // a desktop window has no orientation; the video page's rotate button is
    // hidden on Windows, so this is only reached by code paths that reset the
    // orientation on dispose
  }

  @override
  Future<bool> isCutoutAware() async => false;

  @override
  Future<EdgeInsets> getCutoutInsets() async => EdgeInsets.zero;

  @override
  Future<bool> supportsWideGamut() async => false;

  @override
  Future<bool> supportsHdr() async => false;

  @override
  Future<bool> isInWideColorGamutMode() async => false;

  @override
  Future<bool> isInHdrMode() async => false;

  @override
  Future<double?> getDisplayHdrSdrRatio() async => null;

  @override
  Future<double?> getDesiredHdrHeadroom() async => null;

  @override
  Future<void> setColorMode({required bool wideColorGamut, required bool hdr, double? desiredHdrHeadroom}) async {}

  @override
  Future<bool> startGlobalDrag(String uri, String? label, Size shadowSize, Uint8List shadowBytes) async => false;
}

// ---------------------------------------------------------------------------
// Storage
//
// Directories live under %LOCALAPPDATA%\Purer (`data` for persistent state,
// `cache` for clearable data). Saving a remote file streams it straight to the
// chosen path so a multi-GB video never sits in memory; the Android
// `saveRemoteFile` contract (progress events, cancellable, returns null when
// the user cancels the picker) is preserved.

// `MimeTypes.extensionFor` only covers images and a few data types; videos are
// named by the server with their extension already, so this rarely matters, but
// the save dialog filter and a missing extension still need a best guess.
const Map<String, String> _videoExtensions = {
  MimeTypes.mp4: '.mp4',
  MimeTypes.mkv: '.mkv',
  MimeTypes.mkvX: '.mkv',
  MimeTypes.mov: '.mov',
  MimeTypes.movX: '.mov',
  MimeTypes.avi: '.avi',
  MimeTypes.webm: '.webm',
  MimeTypes.mpeg: '.mpg',
  MimeTypes.hls: '.m3u8',
  MimeTypes.hlsX: '.m3u8',
};

String _extensionOf(String mimeType) => MimeTypes.extensionFor(mimeType) ?? _videoExtensions[mimeType] ?? '';

String withExtension(String name, String mimeType) {
  final ext = _extensionOf(mimeType);
  if (ext.isEmpty) return name;
  if (name.toLowerCase().endsWith(ext.toLowerCase())) return name;
  return '$name$ext';
}

file_selector.XTypeGroup typeGroupFor(String mimeType, String name) {
  final ext = _extensionOf(mimeType);
  final extensions = <String>[];
  if (ext.isNotEmpty) {
    extensions.add(ext.replaceFirst('.', ''));
  } else {
    final derived = p.extension(name).replaceFirst('.', '');
    if (derived.isNotEmpty) extensions.add(derived);
  }
  return file_selector.XTypeGroup(label: _typeLabel(mimeType), extensions: extensions);
}

String _typeLabel(String mimeType) {
  if (mimeType == MimeTypes.json) return 'JSON';
  if (MimeTypes.isVideo(mimeType)) return '视频';
  if (MimeTypes.isImage(mimeType)) return '图片';
  return '文件';
}

// Application data lives under %LOCALAPPDATA%\Purer (a per-user, non-roaming
// location): `data` for persistent state (progress, settings-adjacent files)
// and `cache` for anything the system or the user may clear. Falling back to
// %APPDATA% / %USERPROFILE% keeps it working if LOCALAPPDATA is missing.
Directory _appRoot() {
  final env = Platform.environment;
  final base = env['LOCALAPPDATA'] ?? env['APPDATA'] ?? env['USERPROFILE'] ?? Directory.systemTemp.path;
  return Directory(p.join(base, 'Purer'));
}

class WindowsStorageService implements StorageService {
  Directory? _filesDir;
  Directory? _cacheDir;

  final Map<String, _DownloadTask> _downloads = {};

  Future<Directory> filesDirectory() async {
    final existing = _filesDir;
    if (existing != null) return existing;
    final sub = Directory(p.join(_appRoot().path, 'data'));
    await sub.create(recursive: true);
    return _filesDir = sub;
  }

  Future<Directory> cacheDirectory() async {
    final existing = _cacheDir;
    if (existing != null) return existing;
    final sub = Directory(p.join(_appRoot().path, 'cache'));
    await sub.create(recursive: true);
    return _cacheDir = sub;
  }

  @override
  Future<Map<String, int>> getDataUsage() async => const {};

  @override
  Future<Set<StorageVolume>> getStorageVolumes() async => const {};

  @override
  Future<String> getExternalCacheDirectory() async => (await cacheDirectory()).path;

  @override
  Future<String> getFilesDirectory() async => (await filesDirectory()).path;

  @override
  Future<Set<String>> getUntrackedTrashPaths(Iterable<String> knownPaths) async => const {};

  @override
  Future<Set<String>> getUntrackedVaultPaths(String vaultName, Iterable<String> knownPaths) async => const {};

  @override
  Future<String> getVaultRoot() async => (await filesDirectory()).path;

  @override
  Future<int?> getFreeSpace(StorageVolume volume) async => null;

  @override
  Future<int> deleteEmptyRegularDirectories(Set<String> dirPaths) async => 0;

  @override
  Future<bool> deleteTempDirectory() async => true;

  @override
  Future<bool> deleteExternalCache() async {
    final dir = await cacheDirectory();
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // ignore
    }
    _cacheDir = null;
    return true;
  }

  @override
  Future<bool?> createFile({
    String? dirPath,
    required String basename,
    required String mimeType,
    required Uint8List bytes,
    bool reportErrors = true,
  }) async {
    try {
      final name = '$basename${MimeTypes.extensionFor(mimeType) ?? ''}';
      String? targetPath;
      if (dirPath == null || dirPath.isEmpty) {
        final location = await file_selector.getSaveLocation(
          suggestedName: name,
          acceptedTypeGroups: [typeGroupFor(mimeType, name)],
        );
        if (location == null) return null;
        targetPath = location.path;
      } else {
        targetPath = p.join(dirPath, name);
      }
      await File(targetPath).writeAsBytes(bytes, flush: true);
      return true;
    } catch (error) {
      if (reportErrors) await reportService.recordError(error);
      return false;
    }
  }

  @override
  Future<Uint8List> openFile([String? mimeType]) async {
    try {
      final groups = mimeType == null ? const <file_selector.XTypeGroup>[] : [typeGroupFor(mimeType, '')];
      final file = await file_selector.openFile(acceptedTypeGroups: groups);
      if (file == null) return Uint8List(0);
      return await file.readAsBytes();
    } catch (error) {
      await reportService.recordError(error);
      return Uint8List(0);
    }
  }

  @override
  Future<bool?> copyFile({
    required String basename,
    required String mimeType,
    required String sourceUri,
  }) async {
    // used only by local-media actions, which the cloud build does not offer
    return false;
  }

  @override
  Future<bool?> saveRemoteFile({
    required String url,
    required Map<String, String> headers,
    required String name,
    required String mimeType,
    String? transferId,
    void Function(int done, int total)? onProgress,
  }) async {
    // Ask where to save before opening the network stream, so the transfer
    // dialog is the only thing that runs while bytes arrive.
    final suggested = withExtension(name, mimeType);
    final location = await file_selector.getSaveLocation(
      suggestedName: suggested,
      acceptedTypeGroups: [typeGroupFor(mimeType, suggested)],
    );
    if (location == null) return null;
    return _downloadToFile(
      url: url,
      headers: headers,
      targetPath: location.path,
      transferId: transferId,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> cancelSaveTransfer(String transferId) async {
    _downloads[transferId]?.cancel();
  }

  Future<bool> _downloadToFile({
    required String url,
    required Map<String, String> headers,
    required String targetPath,
    String? transferId,
    void Function(int done, int total)? onProgress,
  }) async {
    final task = _DownloadTask();
    if (transferId != null) _downloads[transferId] = task;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..idleTimeout = const Duration(seconds: 30);
    IOSink? sink;
    final part = File('$targetPath.part');
    try {
      final request = await client.getUrl(Uri.parse(url));
      headers.forEach((key, value) => request.headers.set(key, value));
      final response = await request.close();
      if (response.statusCode >= 400) {
        await response.drain<void>();
        return false;
      }
      final total = response.contentLength;
      await part.parent.create(recursive: true);
      // write to a sibling temp file first so a cancelled or failed transfer
      // does not leave a truncated file behind under the real name
      sink = part.openWrite();
      var done = 0;
      await for (final chunk in response) {
        if (task.cancelled) break;
        sink.add(chunk);
        done += chunk.length;
        onProgress?.call(done, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (task.cancelled) {
        try {
          await part.delete();
        } catch (_) {}
        return false;
      }
      final file = File(targetPath);
      if (await file.exists()) await file.delete();
      await part.rename(file.path);
      return true;
    } catch (error) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      await reportService.recordError(error);
      return false;
    } finally {
      if (transferId != null) _downloads.remove(transferId);
      client.close(force: true);
    }
  }
}

class _DownloadTask {
  bool cancelled = false;
  void cancel() => cancelled = true;
}

// ---------------------------------------------------------------------------
// Share
//
// Windows has no system share sheet. The chosen behaviour is "show in folder":
// the remote file is downloaded into the user's Downloads folder and Explorer
// is opened with the file selected. `shareRemoteFile` returns true when the
// action succeeded, null when the user cancelled.

class WindowsShareService implements ShareService {
  final Map<String, _DownloadTask> _tasks = {};

  @override
  Future<bool?> shareRemoteFile({
    required String url,
    Map<String, String> headers = const {},
    required String name,
    required String mimeType,
    String? transferId,
  }) async {
    final downloads = await _downloadsDirectory();
    if (downloads == null) return false;
    final target = File(p.join(downloads.path, _uniqueName(downloads, withExtension(name, mimeType))));
    final task = _DownloadTask();
    if (transferId != null) _tasks[transferId] = task;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    IOSink? sink;
    final part = File('${target.path}.part');
    try {
      final request = await client.getUrl(Uri.parse(url));
      headers.forEach((key, value) => request.headers.set(key, value));
      final response = await request.close();
      if (response.statusCode >= 400) {
        await response.drain<void>();
        return false;
      }
      sink = part.openWrite();
      await for (final chunk in response) {
        if (task.cancelled) break;
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (task.cancelled) {
        try {
          await part.delete();
        } catch (_) {}
        return null;
      }
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
      await _revealInExplorer(target.path);
      return true;
    } catch (error) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      await reportService.recordError(error);
      return false;
    } finally {
      if (transferId != null) _tasks.remove(transferId);
      client.close(force: true);
    }
  }

  @override
  Future<void> cancelShare(String transferId) async {
    _tasks[transferId]?.cancel();
  }

  Future<Directory?> _downloadsDirectory() async {
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    if (home == null) return null;
    final dir = Directory(p.join(home, 'Downloads'));
    await dir.create(recursive: true);
    return dir;
  }

  static String _uniqueName(Directory dir, String name) {
    final base = p.basenameWithoutExtension(name);
    final ext = p.extension(name);
    var candidate = name;
    var i = 1;
    while (File(p.join(dir.path, candidate)).existsSync()) {
      candidate = '$base ($i)$ext';
      i++;
    }
    return candidate;
  }

  static Future<void> _revealInExplorer(String path) async {
    // explorer.exe /select,"path" opens the folder with the file selected
    await Process.run('explorer.exe', ['/select,"$path"']);
  }
}
