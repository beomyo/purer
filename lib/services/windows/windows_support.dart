import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// Low-level helpers the Windows port needs from Win32. Everything here is
// guarded so the file can be imported (and analyzed, and unit-tested) on other
// platforms: `kernel32.dll` is only opened when `Platform.isWindows` is true.

bool get isWindowsPlatform => !kIsWeb && Platform.isWindows;

bool get isDesktopPlatform => !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

// ---------------------------------------------------------------------------
// Physical memory
//
// The Android app reads `/proc/meminfo` to size its decoded-bitmap budget and
// the adaptive defaults. Windows has no /proc, so the same number is read
// through `GlobalMemoryStatusEx`.

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;

  @Uint32()
  external int dwMemoryLoad;

  @Uint64()
  external int ullTotalPhys;

  @Uint64()
  external int ullAvailPhys;

  @Uint64()
  external int ullTotalPageFile;

  @Uint64()
  external int ullAvailPageFile;

  @Uint64()
  external int ullTotalVirtual;

  @Uint64()
  external int ullAvailVirtual;

  @Uint64()
  external int ullAvailExtendedVirtual;
}

DynamicLibrary? _kernel32;

DynamicLibrary get _kernel => _kernel32 ??= DynamicLibrary.open('kernel32.dll');

int? _totalPhysicalMemoryBytes;

// Total physical RAM in bytes, or null when it cannot be read (non-Windows, or
// the call failed). Cached: it never changes during a session.
int? totalPhysicalMemoryBytes() {
  final cached = _totalPhysicalMemoryBytes;
  if (cached != null) return cached;
  if (!isWindowsPlatform) return null;
  Pointer<_MemoryStatusEx>? ptr;
  try {
    final globalMemoryStatusEx = _kernel.lookupFunction<Int32 Function(Pointer<_MemoryStatusEx>), int Function(Pointer<_MemoryStatusEx>)>(
      'GlobalMemoryStatusEx',
    );
    ptr = calloc<_MemoryStatusEx>();
    ptr.ref.dwLength = sizeOf<_MemoryStatusEx>();
    final ok = globalMemoryStatusEx(ptr);
    if (ok == 0) return null;
    final total = ptr.ref.ullTotalPhys;
    if (total <= 0) return null;
    return _totalPhysicalMemoryBytes = total;
  } catch (error) {
    debugPrint('totalPhysicalMemoryBytes failed error=$error');
    return null;
  } finally {
    if (ptr != null) calloc.free(ptr);
  }
}

// ---------------------------------------------------------------------------
// Keep the screen awake while a remote video plays (the Android build uses
// `FLAG_KEEP_SCREEN_ON`).

const int _esContinuous = 0x80000000;
const int _esSystemRequired = 0x00000001;
const int _esDisplayRequired = 0x00000002;

bool _keepScreenOn = false;

void setKeepScreenOn(bool on) {
  if (!isWindowsPlatform) return;
  if (_keepScreenOn == on) return;
  _keepScreenOn = on;
  try {
    final setThreadExecutionState = _kernel.lookupFunction<Uint32 Function(Uint32), int Function(int)>('SetThreadExecutionState');
    setThreadExecutionState(on ? (_esContinuous | _esSystemRequired | _esDisplayRequired) : _esContinuous);
  } catch (error) {
    debugPrint('setKeepScreenOn failed error=$error');
  }
}

// ---------------------------------------------------------------------------
// Window control (borderless fullscreen).
//
// Handled by a small method channel implemented in the Windows runner
// (`windows/runner/flutter_window.cpp`), so no third-party window plugin has to
// be compiled into the build. The runner also remembers the window rectangle
// itself and restores it on the next launch, so Dart only toggles fullscreen.

class WindowsWindowChannel {
  static const _channel = MethodChannel('io.github.beomyo/purer/window_win');

  const new();

  Future<void> setFullscreen(bool on) async {
    if (!isWindowsPlatform) return;
    try {
      await _channel.invokeMethod('setFullscreen', <String, Object?>{'on': on});
    } on PlatformException catch (error) {
      debugPrint('setFullscreen failed error=$error');
    } on MissingPluginException {
      // no runner channel (e.g. a build without the Windows runner): ignore
    }
  }
}

const windowsWindow = WindowsWindowChannel();
