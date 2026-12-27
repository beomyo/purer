import 'dart:io' show Platform;

import 'package:purer/services/common/services.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';

final Device device = Device._private();

class Device {
  late final String _packageName, _packageVersion, _userAgent, _model, _osVersion;
  int _sdkInt = 0;
  late final bool _canAuthenticateUser, _canPinShortcut, _showPinShortcutFeedback;
  late final bool _canRenderSubdivisionFlagEmojis, _canRequestMediaManagementPermission, _canRequestNotificationPermission;
  late final bool _hasGeocoder, _isDynamicColorAvailable, _supportEdgeToEdgeUIMode, _supportPictureInPicture;
  late final bool _isPhysicalDevice, _isTelevision;

  String get packageName => _packageName;

  String get packageVersion => _packageVersion;

  String get userAgent => _userAgent;

  // what a log needs to identify the device a problem was reported on
  String get model => _model;

  String get osName => isWindowsPlatform ? 'Windows' : 'Android';

  String get androidVersion => _osVersion;

  // kept for log lines that used to print "Android <ver> (SDK <n>)"
  String get osVersion => _osVersion;

  int get sdkInt => _sdkInt;

  bool get canAuthenticateUser => _canAuthenticateUser;

  bool get canPinShortcut => _canPinShortcut;

  bool get canRenderSubdivisionFlagEmojis => _canRenderSubdivisionFlagEmojis;

  bool get canRequestMediaManagementPermission => _canRequestMediaManagementPermission;

  bool get canRequestNotificationPermission => _canRequestNotificationPermission;

  bool get hasGeocoder => _hasGeocoder;

  bool get isDynamicColorAvailable => _isDynamicColorAvailable;

  bool get isPhysicalDevice => _isPhysicalDevice;

  bool get isTelevision => _isTelevision;

  bool get showPinShortcutFeedback => _showPinShortcutFeedback;

  bool get supportEdgeToEdgeUIMode => _supportEdgeToEdgeUIMode;

  bool get supportPictureInPicture => _supportPictureInPicture;

  new _private();

  Future<void> init() async {
    // the platform queries below do not depend on each other: start them
    // together so the app does not wait for several round trips in a row
    final packageInfoFuture = PackageInfo.fromPlatform();
    final capabilitiesFuture = deviceService.getCapabilities();

    final packageInfo = await packageInfoFuture;
    _packageName = packageInfo.packageName;
    _packageVersion = packageInfo.version;
    _userAgent = '$_packageName/$_packageVersion';

    if (isWindowsPlatform) {
      await _initWindows();
    } else {
      await _initAndroid();
    }

    // the cloud app has no locked vault, so biometric authentication is never used
    _canAuthenticateUser = false;

    final capabilities = await capabilitiesFuture;
    _canPinShortcut = capabilities['canPinShortcut'] as bool? ?? false;
    _canRenderSubdivisionFlagEmojis = capabilities['canRenderSubdivisionFlagEmojis'] as bool? ?? false;
    _canRequestMediaManagementPermission = capabilities['canRequestMediaManagementPermission'] as bool? ?? false;
    _canRequestNotificationPermission = capabilities['canRequestNotificationPermission'] as bool? ?? false;
    _hasGeocoder = capabilities['hasGeocoder'] as bool? ?? false;
    _isDynamicColorAvailable = capabilities['isDynamicColorAvailable'] as bool? ?? false;
    _showPinShortcutFeedback = capabilities['showPinShortcutFeedback'] as bool? ?? false;
    _supportEdgeToEdgeUIMode = capabilities['supportEdgeToEdgeUIMode'] as bool? ?? false;
    _supportPictureInPicture = capabilities['supportPictureInPicture'] as bool? ?? false;
  }

  Future<void> _initAndroid() async {
    final androidInfo = await DeviceInfoPlugin().androidInfo;
    _model = '${androidInfo.manufacturer} ${androidInfo.model}'.trim();
    _osVersion = androidInfo.version.release;
    _sdkInt = androidInfo.version.sdkInt;
    _isPhysicalDevice = androidInfo.isPhysicalDevice;
    _isTelevision = androidInfo.systemFeatures.contains('android.software.leanback');
  }

  Future<void> _initWindows() async {
    try {
      final info = await DeviceInfoPlugin().windowsInfo;
      _model = info.productName.isNotEmpty ? info.productName : info.computerName;
      _osVersion = info.displayVersion.isNotEmpty ? info.displayVersion : '${info.majorVersion}.${info.minorVersion}.${info.buildNumber}';
      _sdkInt = info.buildNumber;
    } catch (_) {
      _model = Platform.localHostname;
      _osVersion = Platform.operatingSystemVersion;
      _sdkInt = 0;
    }
    _isPhysicalDevice = true;
    // the cloud app has no TV layout on desktop either
    _isTelevision = false;
  }
}
