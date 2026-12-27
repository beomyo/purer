import 'package:purer/services/common/channel.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

// The Android build reads the system's animation scale and long-press timeout
// (and the accessibility "recommended timeout" hints) so the app matches the OS
// settings. Windows has none of these channels, so the desktop build falls back
// to Flutter's own defaults; the in-app "reduce motion" and timeout settings
// still work.
class AccessibilityService {
  static const _platform = PurerMethodChannel('io.github.beomyo/purer/accessibility');

  static Future<bool> areAnimationsRemoved() async {
    if (isDesktopPlatform) return false;
    try {
      final result = await _platform.invokeMethod('areAnimationsRemoved');
      if (result != null) return result as bool;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return false;
  }

  static Future<int> getLongPressTimeout() async {
    if (isDesktopPlatform) return kLongPressTimeout.inMilliseconds;
    try {
      final result = await _platform.invokeMethod('getLongPressTimeout');
      if (result != null) return result as int;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return kLongPressTimeout.inMilliseconds;
  }

  static bool? _hasRecommendedTimeouts;

  static Future<bool> hasRecommendedTimeouts() async {
    if (isDesktopPlatform) return false;
    if (_hasRecommendedTimeouts != null) return SynchronousFuture(_hasRecommendedTimeouts!);
    try {
      final result = await _platform.invokeMethod('hasRecommendedTimeouts');
      _hasRecommendedTimeouts = result as bool?;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return _hasRecommendedTimeouts ?? false;
  }

  static Future<int> getRecommendedTimeToRead(Duration originalTimeoutDuration) async {
    final originalTimeoutMillis = originalTimeoutDuration.inMilliseconds;
    if (isDesktopPlatform) return originalTimeoutMillis;
    try {
      final result = await _platform.invokeMethod('getRecommendedTimeoutMillis', <String, Object?>{
        'originalTimeoutMillis': originalTimeoutMillis,
        'content': ['icons', 'text'],
      });
      if (result != null) return result as int;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return originalTimeoutMillis;
  }

  static Future<int> getRecommendedTimeToTakeAction(Duration originalTimeoutDuration) async {
    final originalTimeoutMillis = originalTimeoutDuration.inMilliseconds;
    if (isDesktopPlatform) return originalTimeoutMillis;
    try {
      final result = await _platform.invokeMethod('getRecommendedTimeoutMillis', <String, Object?>{
        'originalTimeoutMillis': originalTimeoutMillis,
        'content': ['controls', 'icons', 'text'],
      });
      if (result != null) return result as int;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return originalTimeoutMillis;
  }

  static Future<bool> shouldUseBoldFont() async {
    if (isDesktopPlatform) return false;
    try {
      final result = await _platform.invokeMethod('shouldUseBoldFont');
      if (result != null) return result as bool;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return false;
  }
}
