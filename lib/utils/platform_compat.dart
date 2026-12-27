import 'package:flutter/services.dart';
import 'package:purer/services/windows/windows_support.dart';

// Small helpers that keep Android-only platform calls out of the desktop build.
//
// The Windows engine answers `flutter/platform` for the handful of methods it
// implements (clipboard, sound, lifecycle...) and throws `MissingPluginException`
// for the Android-only ones (`SystemChrome.setEnabledSystemUIMode`,
// `SystemChrome.setPreferredOrientations`, `HapticFeedback.vibrate`). Calling
// them behind these guards makes the same UI code work on both platforms without
// a try/catch at every call site.

// haptics have no meaning on a desktop with a mouse; skipping them also keeps a
// `MissingPluginException` out of the log
void hapticSelectionClick() {
  if (isDesktopPlatform) return;
  HapticFeedback.selectionClick();
}

void hapticMediumImpact() {
  if (isDesktopPlatform) return;
  HapticFeedback.mediumImpact();
}

// Android's orientation lock is a no-op on a resizable desktop window
Future<void> setPreferredOrientationsSafely(List<DeviceOrientation> orientations) async {
  if (isDesktopPlatform) return;
  await SystemChrome.setPreferredOrientations(orientations);
}

// Edge-to-edge system UI bars are Android-only; the desktop "full screen" is
// handled by the window service instead (borderless fullscreen)
Future<void> setEnabledSystemUIModeSafely(SystemUiMode mode) async {
  if (isDesktopPlatform) return;
  await SystemChrome.setEnabledSystemUIMode(mode);
}
