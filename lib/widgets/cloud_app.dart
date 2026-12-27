import 'dart:async';

import 'package:purer/l10n/l10n.dart';
import 'package:purer/locale/supported_locales.dart';
import 'package:purer/model/device.dart';
import 'package:purer/model/settings/enums/theme_brightness.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/accessibility_service.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/media/cloud_progress_store.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/theme/system_ui.dart';
import 'package:purer/theme/themes.dart';
import 'package:purer/widgets/cloud/cloud_server_list_page.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:purer/widgets/common/providers/durations_provider.dart';
import 'package:purer/widgets/common/providers/media_query_data_provider.dart';
import 'package:purer/widgets/settings/language/locales.dart';
import 'package:purer_model/purer_model.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

const appTitle = 'Purer';

// Root of the cloud-only app: there is no local media library, so the app opens
// directly on the list of WebDAV services.
class CloudApp extends StatefulWidget {
  const new({super.key});

  @override
  State<CloudApp> createState() => _CloudAppState();
}

class _CloudAppState extends State<CloudApp> with WidgetsBindingObserver {
  late final Future<void> _appSetup;
  StreamSubscription<SettingsChangedEvent>? _settingsSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appSetup = _setup();
  }

  @override
  void dispose() {
    _settingsSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // the system can restore the bars when the app comes back from the
    // background (permission dialogs, video playback, ...): hide them again
    if (state == AppLifecycleState.resumed) {
      _applySystemUiMode();
    }
    // the position/progress data is written on a debounce: leaving the app is
    // the last reliable moment to get it onto the disk
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      settings.flushCloudFolderStats();
      settings.flushCloudVideoPositions();
      settings.flushCloudImageDimensions();
      settings.flushCloudFolderScrolls();
      unawaited(cloudProgressStore.flush());
    }
  }

  @override
  void didHaveMemoryPressure() {
    // the decoded bitmap cache is the largest allocation the app owns, and it
    // sits next to the video player's native buffers. Android is telling us the
    // process is about to be killed: hand the pictures back instead of losing
    // the playback (and the process) to the low memory killer.
    imageCache.clear();
    imageCache.clearLiveImages();
    // decoded sprite sheets are held outside `imageCache`; dropping them costs a
    // re-decode of the visible tiles, not a network request
    resetCloudThumbnailCaches();
    purerLog.warn(PurerLogCategory.app, '系统内存紧张，已释放图片缓存');
  }

  // A video player is a native component: when the process dies while one is
  // open, the hardware decoder is the most likely culprit (and a native crash
  // cannot be caught). The next launch then switches to software decoding once
  // instead of crashing again on the same video.
  void _recoverFromInterruptedPlayback() {
    if (!settings.videoPlaybackActive) return;
    settings.videoPlaybackActive = false;
    final previous = settings.videoHardwareAcceleration;
    if (previous == VideoHardwareAcceleration.disabled) {
      purerLog.warn(PurerLogCategory.video, '上次播放视频时应用异常退出（当前已是软件解码）');
      return;
    }
    settings.videoHardwareAcceleration = VideoHardwareAcceleration.disabled;
    purerLog.warn(PurerLogCategory.video, '上次播放视频时应用异常退出，已自动切换为软件解码（原设置：${previous.name}）');
  }

  void _applySystemUiMode() => unawaited(applyAppSystemUiMode(fullScreen: settings.hideSystemStatusBar));

  Future<void> _setup() async {
    // these platform queries are independent, so they run together instead of
    // delaying the first screen one round trip at a time
    final accessibility = (
      AccessibilityService.areAnimationsRemoved(),
      AccessibilityService.getLongPressTimeout(),
    ).wait;
    await Future.wait([device.init(), settings.init()]);
    // Bulk viewing progress, playback positions and learned dimensions live in
    // their own file (see `CloudProgressStore`). Reading it here, before the
    // first page exists, means no folder can be recorded into an empty map and
    // that a cold start no longer parses megabytes of preferences
    // synchronously for the first frame.
    await settings.loadCloudProgress();
    // rotate the previous launch's log and load its tail, so a crash or a kill
    // does not leave an empty log page behind
    unawaited(purerLog.initPersistence());
    _recoverFromInterruptedPlayback();
    _settingsSub = settings.updateStream.listen((event) {
      if (event.key == SettingKeys.hideSystemStatusBarKey) {
        _applySystemUiMode();
      }
    });
    _applySystemUiMode();
    final (animationsRemoved, longPressTimeout) = await accessibility;
    // writing an unchanged value would write SharedPreferences on every launch
    if (settings.areAnimationsRemoved != animationsRemoved) {
      settings.areAnimationsRemoved = animationsRemoved;
    }
    if (settings.longPressTimeout.inMilliseconds != longPressTimeout) {
      settings.longPressTimeoutMillis = longPressTimeout;
    }
    // expose the translated languages in Android's per-app language settings
    // (Android 13+)
    unawaited(deviceService.setLocaleConfig(supportedLocales));
    // bounded bitmap count; the decoded bitmap budget is applied by the cloud
    // image loader when it honors the quality setting
    imageCache.maximumSize = 1000;
    // libmpv is only needed for video playback and the mpv frame fallback and
    // is initialized on first use, so it does not delay the first screen
    purerLog.info(
      PurerLogCategory.app,
      '应用启动 ${device.packageVersion} ${device.model} Android ${device.androidVersion} (SDK ${device.sdkInt}) decode=${settings.videoHardwareAcceleration.name}',
    );
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<Settings>.value(value: settings),
        DurationsProvider(),
      ],
      child: FutureBuilder<void>(
        future: _appSetup,
        builder: (context, snapshot) {
          final initialized = !snapshot.hasError && snapshot.connectionState == ConnectionState.done;
          // the launch window shows only its background color (see
          // `values/styles.xml`); the first Flutter frame uses the same color
          // and the home page fades in over it, so the start has neither an
          // icon flash nor a hard cut
          final home = initialized
              ? const CloudServerListPage(key: ValueKey('home'))
              : snapshot.hasError
              ? Scaffold(
                  body: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(snapshot.error.toString()),
                    ),
                  ),
                )
              : const _LaunchBackground(key: ValueKey('launch'));
          return Selector<Settings, (PurerThemeBrightness, bool)>(
            selector: (context, s) => (s.themeBrightness, s.enableDynamicColor),
            builder: (context, s, child) {
              final (themeBrightness, enableDynamicColor) = s;
              return DynamicColorBuilder(
                builder: (lightScheme, darkScheme) {
                  const defaultAccent = Colors.indigoAccent; // upstream default accent
                  Color lightAccent = defaultAccent, darkAccent = defaultAccent;
                  if (enableDynamicColor) {
                    lightAccent = lightScheme?.primary ?? lightAccent;
                    darkAccent = darkScheme?.primary ?? darkAccent;
                  }
                  // the UI ships in Simplified Chinese only
                  const knownLocale = KnownLocale.zh;
                  final lightTheme = Themes.lightTheme(lightAccent, initialized, knownLocale);
                  final darkTheme = themeBrightness == PurerThemeBrightness.black ? Themes.blackTheme(darkAccent, initialized, knownLocale) : Themes.darkTheme(darkAccent, initialized, knownLocale);
                  return MaterialApp(
                    title: appTitle,
                    // the desktop shortcuts (Alt+Left / Esc) pop the top route
                    // through this key, from above the Navigator
                    navigatorKey: DesktopKeyScope.navigatorKey,
                    home: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      child: home,
                    ),
                    theme: lightTheme,
                    darkTheme: darkTheme,
                    themeMode: themeBrightness.appThemeMode,
                    locale: const Locale('zh'),
                    localizationsDelegates: const [
                      ...AppLocalizations.localizationsDelegates,
                      ...GlobalMaterialLocalizations.delegates,
                    ],
                    supportedLocales: supportedLocales,
                    scrollBehavior: const CloudScrollBehavior(),
                    // desktop keys (Esc, Alt+Left/Right/Up, F11, F5) work at
                    // every level: dialogs, viewer, player, folder browser
                    builder: (context, child) => DesktopShortcuts(
                      child: MediaQueryDataProvider(child: child!),
                    ),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }
}

class CloudScrollBehavior extends MaterialScrollBehavior {
  const new();

  @override
  Widget buildOverscrollIndicator(BuildContext context, Widget child, ScrollableDetails details) {
    final animate = context.select<Settings, bool>((v) => v.animate);
    return animate
        ? StretchingOverscrollIndicator(
            axisDirection: details.direction,
            child: child,
          )
        : child;
  }
}

// Matches the native launch window background (see `values/styles.xml` and
// `values-night/styles.xml`), so the first Flutter frame is indistinguishable
// from the system splash while the settings load.
class _LaunchBackground extends StatelessWidget {
  const new({super.key});

  static const _dayColor = Color(0xFFFFFFFF);
  static const _nightColor = Color(0xFF262626);

  @override
  Widget build(BuildContext context) {
    final dark = MediaQuery.platformBrightnessOf(context) == Brightness.dark;
    return ColoredBox(
      color: dark ? _nightColor : _dayColor,
      child: const SizedBox.expand(),
    );
  }
}
