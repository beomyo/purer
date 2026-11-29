import 'dart:ui';

import 'package:purer_model/purer_model.dart';
import 'package:purer_utils/purer_utils.dart';

class SettingsDefaults {
  // video
  static const videoAutoPlayMode = VideoAutoPlayMode.disabled;
  static const videoBackgroundMode = VideoBackgroundMode.disabled;
  // `enabled` maps to mpv's `auto-safe`, which only uses the copy flavour of
  // MediaCodec (`mediacodec-copy`). The forced `mediacodec` path keeps the
  // frames on a vendor surface and converts them in the video output, which
  // freezes/crashes the whole app on a number of Android devices, so it is an
  // explicit choice, not the default.
  static const videoHardwareAcceleration = VideoHardwareAcceleration.enabled;
  static const videoLoopMode = VideoLoopMode.shortOnly;
  static const videoLongPressSpeed = 3.0;
  static const videoResumptionMode = VideoResumptionMode.always;
  static const videoThumbnailMethods = <VideoThumbnailMethod>[.embedded, .preview];

  // controls
  static const videoControlActions = <EntryAction>[.videoTogglePlay];
  static const videoGestureDoubleTapTogglePlay = false;
  static const videoGestureSideDoubleTapSeek = true;
  static const videoGestureVerticalDragBrightnessVolume = false;

  // subtitles
  static const subtitleFontSize = 20.0;
  static const subtitleTextAlignment = TextAlign.center;
  static const subtitleTextPosition = SubtitlePosition.bottom;
  static const subtitleShowOutline = true;
  static const subtitleTextColor = Color(0xFFFFFFFF);
  static const subtitleBackgroundColor = ColorUtils.transparentBlack;
}
