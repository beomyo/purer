import 'dart:io';

import 'package:purer/services/windows/windows_support.dart';

// Total physical memory in MiB, or 0 when it cannot be read.
//
// The Android build sizes its decoded-bitmap budget (and the adaptive disk /
// decode defaults) from `/proc/meminfo`. Windows has no `/proc`, so the same
// number comes from `GlobalMemoryStatusEx` (see `windows_support.dart`).
// Android/Linux keep the original `/proc/meminfo` read, so the phone behaviour
// is unchanged.
int totalMemoryMb() {
  if (isWindowsPlatform) {
    final bytes = totalPhysicalMemoryBytes();
    if (bytes == null || bytes <= 0) return 0;
    return bytes ~/ (1024 * 1024);
  }
  try {
    final text = File('/proc/meminfo').readAsStringSync();
    final match = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true).firstMatch(text);
    if (match == null) return 0;
    return int.parse(match.group(1)!) ~/ 1024;
  } catch (_) {
    // /proc is not readable: caller falls back to its historical default
    return 0;
  }
}
