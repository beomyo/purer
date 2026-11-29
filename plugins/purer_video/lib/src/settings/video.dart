import 'package:purer_model/purer_model.dart';
import 'package:purer_video/src/settings/defaults.dart';

mixin VideoSettings on SettingsAccess {
  VideoAutoPlayMode get videoAutoPlayMode => getEnumOrDefault(SettingKeys.videoAutoPlayModeKey, SettingsDefaults.videoAutoPlayMode, VideoAutoPlayMode.values);

  set videoAutoPlayMode(VideoAutoPlayMode newValue) => set(SettingKeys.videoAutoPlayModeKey, newValue.name);

  VideoBackgroundMode get videoBackgroundMode => getEnumOrDefault(SettingKeys.videoBackgroundModeKey, SettingsDefaults.videoBackgroundMode, VideoBackgroundMode.values);

  set videoBackgroundMode(VideoBackgroundMode newValue) => set(SettingKeys.videoBackgroundModeKey, newValue.name);

  VideoHardwareAcceleration get videoHardwareAcceleration => getEnumOrDefault(SettingKeys.videoHardwareAccelerationKey, SettingsDefaults.videoHardwareAcceleration, VideoHardwareAcceleration.values);

  set videoHardwareAcceleration(VideoHardwareAcceleration newValue) => set(SettingKeys.videoHardwareAccelerationKey, newValue.name);

  VideoLoopMode get videoLoopMode => getEnumOrDefault(SettingKeys.videoLoopModeKey, SettingsDefaults.videoLoopMode, VideoLoopMode.values);

  set videoLoopMode(VideoLoopMode newValue) => set(SettingKeys.videoLoopModeKey, newValue.name);

  double get videoLongPressSpeed => getDouble(SettingKeys.videoLongPressSpeedKey) ?? SettingsDefaults.videoLongPressSpeed;

  set videoLongPressSpeed(double newValue) => set(SettingKeys.videoLongPressSpeedKey, newValue);

  VideoResumptionMode get videoResumptionMode => getEnumOrDefault(SettingKeys.videoResumptionModeKey, SettingsDefaults.videoResumptionMode, VideoResumptionMode.values);

  set videoResumptionMode(VideoResumptionMode newValue) => set(SettingKeys.videoResumptionModeKey, newValue.name);

  // true while a video player is open. It is cleared when the page is closed or
  // the app leaves the foreground, so a value still set at startup means the
  // process died during playback (crash or a kill by the system).
  bool get videoPlaybackActive => getBool(SettingKeys.videoPlaybackActiveKey) ?? false;

  set videoPlaybackActive(bool newValue) => set(SettingKeys.videoPlaybackActiveKey, newValue);

  List<VideoThumbnailMethod> get videoThumbnailMethods => getEnumListOrDefault(SettingKeys.videoThumbnailMethodsKey, SettingsDefaults.videoThumbnailMethods, VideoThumbnailMethod.values);

  set videoThumbnailMethods(List<VideoThumbnailMethod> newValue) => set(SettingKeys.videoThumbnailMethodsKey, newValue.map((v) => v.name).toList());

  // controls

  List<EntryAction> get videoControlActions => getEnumListOrDefault(SettingKeys.videoControlActionsKey, SettingsDefaults.videoControlActions, EntryAction.values);

  set videoControlActions(List<EntryAction> newValue) => set(SettingKeys.videoControlActionsKey, newValue.map((v) => v.name).toList());

  bool get videoGestureDoubleTapTogglePlay => getBool(SettingKeys.videoGestureDoubleTapTogglePlayKey) ?? SettingsDefaults.videoGestureDoubleTapTogglePlay;

  set videoGestureDoubleTapTogglePlay(bool newValue) => set(SettingKeys.videoGestureDoubleTapTogglePlayKey, newValue);

  bool get videoGestureSideDoubleTapSeek => getBool(SettingKeys.videoGestureSideDoubleTapSeekKey) ?? SettingsDefaults.videoGestureSideDoubleTapSeek;

  set videoGestureSideDoubleTapSeek(bool newValue) => set(SettingKeys.videoGestureSideDoubleTapSeekKey, newValue);

  bool get videoGestureVerticalDragBrightnessVolume => getBool(SettingKeys.videoGestureVerticalDragBrightnessVolumeKey) ?? SettingsDefaults.videoGestureVerticalDragBrightnessVolume;

  set videoGestureVerticalDragBrightnessVolume(bool newValue) => set(SettingKeys.videoGestureVerticalDragBrightnessVolumeKey, newValue);
}
