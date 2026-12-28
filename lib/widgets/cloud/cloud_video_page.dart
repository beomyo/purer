import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:purer/model/entry/cache.dart';
import 'package:purer/model/entry/extensions/images.dart';
import 'package:purer/image_providers/thumbnail_provider.dart';
import 'package:purer/model/entry/entry.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_entry.dart';
import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_mime.dart';
import 'package:purer/services/media/cloud_stream_proxy.dart';
import 'package:purer/theme/format.dart';
import 'package:purer/theme/icons.dart';
import 'package:purer/utils/desktop_input.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/utils/platform_compat.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/widgets/cloud/cloud_transfer_dialog.dart';
import 'package:purer/widgets/cloud/cloud_video_browser_sheet.dart';
import 'package:purer/widgets/common/action_mixins/feedback.dart';
import 'package:purer/widgets/common/basic/scaffold.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:purer/widgets/common/basic/text/scrolling_text.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:purer/widgets/dialogs/purer_dialog.dart';
import 'package:purer/widgets/viewer/visual/video/video_view.dart';
import 'package:purer_model/purer_model.dart';
import 'package:purer_video/purer_video.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

// what the player's "more" menu can do with the current video
enum _VideoMenuAction { save, share, copyLink }

// Full screen video player for remote (WebDAV) entries, reusing the app's
// video stack. The mpv backend opens `entry.uri`, which is either an
// authenticated URL.
class CloudVideoPage extends StatefulWidget {
  static const routeName = '/cloud/video';
  static const List<double> _speeds = [0.5, 0.75, 1, 1.25, 1.5, 2];

  final PurerEntry entry;

  // stable URL used as the key for the playback position
  final String? storageUri;

  const new({super.key, required this.entry, this.storageUri});

  @override
  State<CloudVideoPage> createState() => _CloudVideoPageState();
}

class _CloudVideoPageState extends State<CloudVideoPage> with FeedbackMixin, WidgetsBindingObserver {
  PurerVideoController? _controller;
  StreamSubscription<PlaybackStatus>? _statusSub;
  StreamSubscription<int>? _positionSub;
  StreamSubscription<VideoEvent>? _eventSub;
  // without a watchdog a device that never produces a first frame (a hung
  // hardware decoder, a dead stream) leaves the loading spinner up forever
  Timer? _loadWatchdog;
  static const _loadWatchdogDuration = Duration(seconds: 20);
  // a page-local decode override, set when the configured mode could not start
  // playback (retried with software decoding)
  VideoHardwareAcceleration? _decodeOverride;
  bool _failed = false;
  // why playback failed, shown under the error line (a cryptic provider error
  // is better than "cannot play this video" alone)
  String? _failureDetail;
  final ValueNotifier<int> _position = ValueNotifier(0);
  final TransformationController _transformationController = TransformationController();
  PlaybackStatus _status = PlaybackStatus.idle;
  bool _showControls = true;
  bool _keepScreenOn = false;
  bool _transformed = false;
  bool _landscape = false;
  Timer? _hideTimer;
  Timer? _progressTimer;

  // long-press to speed up
  double? _speedBeforeLongPress;

  // swipe horizontally to scrub the position precisely
  static const double _scrubStartThreshold = 12;
  static const double _cancelZoneRatio = .15;
  static const double _scrubWindowMinSecs = 15, _scrubWindowMaxSecs = 120;
  static const _resumeHoldDuration = Duration(seconds: 5);
  int? _activePointer;
  int _pointerCount = 0;
  Offset? _scrubPointerStart;
  bool _scrubbing = false, _scrubCancelled = false, _playingOnScrubStart = false;
  int _scrubStartPosition = 0, _scrubTargetPosition = 0;
  // swallows the tap that follows a scrub, so it does not toggle the controls
  bool _suppressTap = false;

  bool get _longPressing => _speedBeforeLongPress != null;

  // the playing entry and its stable URL key change while the page is open
  // (see `_playEntry`), so they are state rather than `widget` fields
  late PurerEntry _entry;
  late String _storageUri;
  // headers the stream needs (a native 115/UC direct link is only valid with
  // the provider's Referer/User-Agent and cookie). WebDAV has none: its
  // credentials already travel in the URL the player parses.
  Map<String, String> _playbackHeaders = const {};

  // while a resume seek is in flight, do not save the (still near-start) position
  bool _resumePending = false;
  // guards against a second back press while the exit frame is being captured
  bool _leaving = false;
  // the "resume from where you left off?" prompt is open, so the page is
  // waiting for the user rather than loading: a spinner would be a lie
  bool _resumePromptOpen = false;
  // bumped by every open (a switch, a retry, leaving the page). A resolve that
  // completes after a newer open started must not build a player: it would
  // either replace the newer one without releasing it, or start a second audio
  // track on a page that is already gone.
  int _openGeneration = 0;

  // first-frame/play timings, logged once per player so a slow open can be
  // told apart from a slow network or a slow decoder
  bool _loggedReady = false, _loggedPlaying = false;

  // desktop keys / mouse (only while this page is the top route)
  DesktopKeyScope? _desktopScope;
  ModalRoute<dynamic>? _videoRoute;
  // volume before mute, so unmuting restores it instead of jumping to 100
  double? _volumeBeforeMute;
  // on-screen feedback of a desktop volume / speed step
  Timer? _desktopHudTimer;
  String? _desktopHud;
  static const double _desktopVolumeStep = 5;

  @override
  void initState() {
    super.initState();
    _entry = widget.entry;
    _storageUri = widget.storageUri ?? widget.entry.uri;
    WidgetsBinding.instance.addObserver(this);
    // `videoPlaybackActive` stays set until the page closes or the app leaves
    // the foreground, so a process that dies during playback is recognised on
    // the next launch (see `_CloudAppState._setup`)
    settings.videoPlaybackActive = true;
    _transformationController.addListener(_onTransformChanged);
    _installVideoDesktopKeys();
    // a native service needs its direct link before the player can open the
    // stream; WebDAV answers at once (its URL already carries the credentials)
    unawaited(_resolveThenCreate());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _videoRoute = ModalRoute.of(context);
  }

  // ---- desktop keys (only while the player is the top route) ----

  void _installVideoDesktopKeys() {
    if (!isDesktopPlatform) return;
    final scope = DesktopKeyScope(
      isCurrent: () => mounted && (_videoRoute?.isCurrent ?? true),
      actions: const {
        DesktopAction.videoPlayPause,
        DesktopAction.videoPlayPauseAlt,
        DesktopAction.videoSeekBack,
        DesktopAction.videoSeekForward,
        DesktopAction.videoVolumeUp,
        DesktopAction.videoVolumeDown,
        DesktopAction.videoMute,
        DesktopAction.videoSlower,
        DesktopAction.videoFaster,
        DesktopAction.videoFullScreen,
        DesktopAction.videoList,
        DesktopAction.videoRetry,
      },
      onAction: _onVideoDesktopAction,
    );
    scope.attach();
    _desktopScope = scope;
  }

  void _showDesktopHud(String text) {
    if (!mounted) return;
    setState(() => _desktopHud = text);
    _desktopHudTimer?.cancel();
    _desktopHudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _desktopHud = null);
    });
  }

  bool _onVideoDesktopAction(DesktopAction action, KeyEvent event) {
    // a focused text field owns the keyboard; a focused button (after a click
    // or Tab) must not swallow the player's keys (Space would re-trigger it)
    final focused = FocusManager.instance.primaryFocus;
    final focusContext = focused?.context;
    if (focusContext != null && focusContext.findAncestorWidgetOfExactType<EditableText>() != null) return false;
    final repeat = event is KeyRepeatEvent;
    final controller = _controller;
    final ready = controller != null && controller.isReady;
    switch (action) {
      case DesktopAction.back:
        // the key's inner steps: leave fullscreen first, then the page (the
        // root pops the route, which runs the normal exit-frame capture)
        if (settings.hideSystemStatusBar) {
          settings.hideSystemStatusBar = false;
          return true;
        }
        return false;
      case DesktopAction.videoPlayPause:
      case DesktopAction.videoPlayPauseAlt:
        if (repeat) return true;
        if (!ready) return true;
        if (controller.isPlaying) {
          unawaited(controller.pause());
          if (mounted) setState(() => _showControls = true);
        } else {
          unawaited(controller.play());
          _scheduleHideControls();
        }
        return true;
      case DesktopAction.videoSeekBack:
      case DesktopAction.videoSeekForward:
        if (controller == null) return false;
        final shift = HardwareKeyboard.instance.isShiftPressed;
        final delta = desktopSeekDeltaMs(fine: shift, large: false) * (action == DesktopAction.videoSeekBack ? -1 : 1);
        final duration = controller.duration;
        if (duration <= 0) return true;
        final target = (controller.currentPosition + delta).clamp(0, duration);
        unawaited(controller.seekTo(target));
        _showDesktopHud('${delta > 0 ? '+' : '-'}${formatFriendlyDuration(Duration(milliseconds: delta.abs()))} · ${formatFriendlyDuration(Duration(milliseconds: target))}');
        _scheduleHideControls();
        return true;
      case DesktopAction.videoVolumeUp:
      case DesktopAction.videoVolumeDown:
        if (controller == null) return false;
        final delta = (action == DesktopAction.videoVolumeUp ? 1 : -1) * _desktopVolumeStep;
        final muted = controller.isMuted;
        final base = muted ? (_volumeBeforeMute ?? 100) : controller.volume;
        final next = stepDesktopVolume(base, delta);
        _volumeBeforeMute = next;
        unawaited(controller.setVolume(next));
        _showDesktopHud('音量 ${next.round()}%');
        return true;
      case DesktopAction.videoMute:
        if (repeat) return true;
        if (controller == null) return false;
        final muted = controller.isMuted;
        if (muted) {
          final restore = _volumeBeforeMute ?? 100;
          _volumeBeforeMute = null;
          unawaited(controller.setVolume(restore > 0 ? restore : 100));
          _showDesktopHud('音量 ${(restore > 0 ? restore : 100).round()}%');
        } else {
          _volumeBeforeMute = controller.volume;
          unawaited(controller.mute(true));
          _showDesktopHud('已静音');
        }
        return true;
      case DesktopAction.videoSlower:
      case DesktopAction.videoFaster:
        if (controller == null) return false;
        if (!controller.canSetSpeedNotifier.value) return true;
        final next = stepDesktopSpeed(controller.speed, CloudVideoPage._speeds, up: action == DesktopAction.videoFaster);
        if ((next - controller.speed).abs() < 0.001) return true;
        unawaited(controller.setSpeed(next));
        _showDesktopHud(_formatSpeed(next));
        return true;
      case DesktopAction.videoFullScreen:
        if (repeat) return true;
        settings.hideSystemStatusBar = !settings.hideSystemStatusBar;
        return true;
      case DesktopAction.videoList:
        if (repeat) return true;
        unawaited(_showVideoBrowser());
        return true;
      case DesktopAction.videoRetry:
        if (repeat) return true;
        unawaited(_retry());
        return true;
      default:
        return false;
    }
  }

  // Desktop right click on the picture: the player actions and their keys.
  Future<void> _showVideoContextMenu(Offset globalPosition) async {
    if (!isDesktopPlatform) return;
    final controller = _controller;
    final l10n = context.l10n;
    final playing = controller?.isPlaying ?? false;
    final muted = controller?.isMuted ?? false;
    final action = await showMenu<String>(
      context: context,
      position: desktopMenuPosition(context, globalPosition),
      items: [
        if (controller != null) ...[
          desktopMenuItem(
            value: 'playPause',
            leading: Icon(playing ? AIcons.pause : AIcons.play),
            label: l10n.cloudDesktopPlayPause,
            shortcutAction: DesktopAction.videoPlayPause,
            enabled: controller.isReady,
          ),
          desktopMenuItem(value: 'mute', leading: Icon(muted ? AIcons.unmute : AIcons.mute), label: l10n.cloudDesktopMute, shortcutAction: DesktopAction.videoMute),
          const PopupMenuDivider(height: 8),
          desktopMenuItem(value: 'volumeUp', leading: const Icon(Icons.volume_up_outlined), label: l10n.cloudDesktopVolumeUp, shortcutAction: DesktopAction.videoVolumeUp),
          desktopMenuItem(value: 'volumeDown', leading: const Icon(Icons.volume_down_outlined), label: l10n.cloudDesktopVolumeDown, shortcutAction: DesktopAction.videoVolumeDown),
          desktopMenuItem(value: 'speedUp', leading: const Icon(Icons.fast_forward_outlined), label: l10n.cloudDesktopSpeedUp, shortcutAction: DesktopAction.videoFaster),
          desktopMenuItem(value: 'speedDown', leading: const Icon(Icons.fast_rewind_outlined), label: l10n.cloudDesktopSpeedDown, shortcutAction: DesktopAction.videoSlower),
          const PopupMenuDivider(height: 8),
          desktopMenuItem(value: 'list', leading: const Icon(Icons.video_library_outlined), label: l10n.cloudDesktopVideoList, shortcutAction: DesktopAction.videoList),
        ],
        desktopMenuItem(value: 'fullscreen', leading: const Icon(Icons.fullscreen), label: l10n.settingsFullScreen, shortcutAction: DesktopAction.videoFullScreen),
        desktopMenuItem(value: 'save', leading: const Icon(Icons.download_outlined), label: l10n.cloudSaveToPhone),
        desktopMenuItem(value: 'reveal', leading: const Icon(Icons.folder_open_outlined), label: l10n.cloudRevealInFolder),
        desktopMenuItem(value: 'copy', leading: const Icon(Icons.link), label: l10n.cloudCopyLink),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'playPause':
        if (controller == null || !controller.isReady) return;
        if (playing) {
          unawaited(controller.pause());
        } else {
          unawaited(controller.play());
        }
      case 'mute':
        if (controller == null) return;
        if (muted) {
          final restore = _volumeBeforeMute ?? 100;
          _volumeBeforeMute = null;
          unawaited(controller.setVolume(restore > 0 ? restore : 100));
        } else {
          _volumeBeforeMute = controller.volume;
          unawaited(controller.mute(true));
        }
      case 'volumeUp':
        if (controller == null) return;
        final base = controller.isMuted ? (_volumeBeforeMute ?? 100) : controller.volume;
        final next = stepDesktopVolume(base, _desktopVolumeStep);
        _volumeBeforeMute = next;
        unawaited(controller.setVolume(next));
      case 'volumeDown':
        if (controller == null) return;
        final base = controller.isMuted ? (_volumeBeforeMute ?? 100) : controller.volume;
        final next = stepDesktopVolume(base, -_desktopVolumeStep);
        _volumeBeforeMute = next;
        unawaited(controller.setVolume(next));
      case 'speedUp':
        if (controller == null) return;
        unawaited(controller.setSpeed(stepDesktopSpeed(controller.speed, CloudVideoPage._speeds, up: true)));
      case 'speedDown':
        if (controller == null) return;
        unawaited(controller.setSpeed(stepDesktopSpeed(controller.speed, CloudVideoPage._speeds, up: false)));
      case 'list':
        await _showVideoBrowser();
      case 'fullscreen':
        settings.hideSystemStatusBar = !settings.hideSystemStatusBar;
      case 'save':
        await _onMenuAction(_VideoMenuAction.save);
      case 'reveal':
        await _onMenuAction(_VideoMenuAction.share);
      case 'copy':
        await _onMenuAction(_VideoMenuAction.copyLink);
    }
  }

  // Desktop wheel over the player: volume up / down by one step.
  void _onDesktopPointerSignal(PointerSignalEvent event) {
    if (!isDesktopPlatform || event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy == 0) return;
    if (HardwareKeyboard.instance.isControlPressed) {
      // Ctrl + wheel zooms the video around the pointer
      GestureBinding.instance.pointerSignalResolver.register(event, (_) => _zoomVideoAt(dy < 0 ? 1.15 : 1 / 1.15, event.localPosition));
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final base = controller.isMuted ? (_volumeBeforeMute ?? 100) : controller.volume;
      final next = stepDesktopVolume(base, dy < 0 ? _desktopVolumeStep : -_desktopVolumeStep);
      _volumeBeforeMute = next;
      unawaited(controller.setVolume(next));
      _showDesktopHud('音量 ${next.round()}%');
    });
  }

  // Ctrl+wheel / +/- zoom of the video around the pointer (0.2x shrink fits a
  // big video into a small area, 5x is the pinch limit).
  void _zoomVideoAt(double factor, Offset focal) {
    final matrix = _transformationController.value;
    final current = matrix.getMaxScaleOnAxis();
    final next = (current * factor).clamp(.2, 5.0);
    if ((next - current).abs() < 0.001) return;
    final t = matrix.getTranslation();
    final sx = (focal.dx - t.x) / current;
    final sy = (focal.dy - t.y) / current;
    final tx = focal.dx - sx * next;
    final ty = focal.dy - sy * next;
    _transformationController.value = Matrix4.identity()
      ..translateByDouble(tx, ty, 0, 1)
      ..scaleByDouble(next, next, 1, 1);
    _scheduleHideControls();
  }

  Future<void> _resolveThenCreate() async {
    final generation = ++_openGeneration;
    try {
      // WebDAV resolves synchronously (the URL already carries the credentials),
      // a native service just binds a loopback URL: nothing here may wait on the
      // network, or the player is built late
      final resolved = await _resolvePlayback(_storageUri);
      if (!mounted || generation != _openGeneration) return;
      setState(() => _entry = resolved);
      await _createController();
    } catch (error) {
      // the provider refused a link (an expired session, a restricted file):
      // show the player's error state with its retry instead of leaving the
      // page on a spinner. The reason goes to the log page: the on-screen text
      // is one generic line and cannot say which step failed.
      purerLog.error(PurerLogCategory.video, '获取播放地址失败 ${PurerLog.redactUrl(_storageUri)} error=$error');
      if (!mounted) return;
      setState(() {
        _failed = true;
        _failureDetail = cloudErrorText(error);
        // the top bar fades out while playing; the error screen needs it (and
        // its back button) visible
        _showControls = true;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // a background kill (the user dismissing the task, the system reclaiming a
    // paused app) is not a playback crash, so the marker is dropped while the
    // app is not in front
    final active = state == AppLifecycleState.resumed;
    if (settings.videoPlaybackActive != active) settings.videoPlaybackActive = active;
  }

  @override
  void dispose() {
    // a resolve or a resume prompt still in flight must not build a player
    // after the page is gone
    _openGeneration++;
    _desktopScope?.detach();
    _desktopScope = null;
    _desktopHudTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    settings.videoPlaybackActive = false;
    _hideTimer?.cancel();
    _progressTimer?.cancel();
    _loadWatchdog?.cancel();
    _loadWatchdog = null;
    _eventSub?.cancel();
    _saveProgress(persist: true);
    purerLog.info(PurerLogCategory.video, '关闭视频 ${PurerLog.redactUrl(_entry.uri)}');
    _transformationController.removeListener(_onTransformChanged);
    _transformationController.dispose();
    _statusSub?.cancel();
    _positionSub?.cancel();
    _position.dispose();
    _setKeepScreenOn(false);
    // the player is disposed asynchronously, so a capture in flight can finish
    unawaited(_disposeController());
    // restore the default (unspecified) orientation
    unawaited(setPreferredOrientationsSafely(const []));
    super.dispose();
  }

  Future<void> _disposeController() async {
    final controller = _controller;
    _controller = null;
    await controller?.dispose();
  }

  // A double tap returns to the natural size. Without it a slightly shrunken
  // or zoomed video stays transformed, which disables scrubbing and long-press
  // speed and left no way back except pinching exactly.
  void _resetZoom() {
    _transformationController.value = Matrix4.identity();
    _scheduleHideControls();
  }

  // Pinch gestures rarely land exactly on 1.0x; a scale close to it snaps back
  // so the picture is not stuck at 0.97x (where panning/scrubbing stay off).
  void _snapZoom(ScaleEndDetails details) {
    final scale = _transformationController.value.getMaxScaleOnAxis();
    if ((scale - 1).abs() < .05) {
      _transformationController.value = Matrix4.identity();
    }
    _scheduleHideControls();
  }

  void _onTransformChanged() {
    // both directions count: the video can be enlarged or shrunk into a small
    // area, and while it is not at its natural size one finger pans it instead
    // of scrubbing
    final scale = _transformationController.value.getMaxScaleOnAxis();
    final transformed = (scale - 1).abs() > .01;
    if (transformed != _transformed) setState(() => _transformed = transformed);
  }

  // remember where we stopped, so the video can resume later
  void _saveProgress({bool persist = false}) {
    _recordProgress();
    // the position is written on a timer while playing; leaving the page is a
    // good moment to write it right away
    if (persist) settings.flushCloudVideoPositions();
  }

  void _recordProgress() {
    if (_resumePending) return;
    final controller = _controller;
    if (controller == null) return;
    final duration = controller.duration;
    final position = controller.currentPosition;
    if (duration <= 0 || position <= 0) return;
    // clear the resume point once the video is (almost) over
    settings.setCloudVideoProgress(_storageUri, position >= duration - 2000 ? 0 : position, duration);
  }

  void _toggleOrientation() {
    setState(() => _landscape = !_landscape);
    setPreferredOrientationsSafely(
      _landscape ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : const [DeviceOrientation.portraitUp],
    );
    _scheduleHideControls();
  }

  Future<void> _createController() async {
    // the resume position may have to be asked for, which suspends this call:
    // a newer open (a switch, leaving) makes this one obsolete
    final generation = _openGeneration;
    unawaited(_statusSub?.cancel());
    unawaited(_positionSub?.cancel());
    unawaited(_eventSub?.cancel());
    _loadWatchdog?.cancel();
    _loadWatchdog = null;
    _failed = false;
    // the player opens the media paused; hand it the resume position up front so
    // mpv seeks while loading (see `MpvVideoController._init`), then start it
    // once ready
    final resume = await _resumePosition();
    if (!mounted || generation != _openGeneration) return;
    _resumePending = resume > 0;
    final startedAt = DateTime.now();
    final url = PurerLog.redactUrl(_entry.uri);
    final decode = _decodeOverride ?? settings.videoHardwareAcceleration;
    // logged before the player is built, so a device that cannot create it at
    // all still leaves a trace
    purerLog.info(
      PurerLogCategory.video,
      '打开视频 $url resume=${resume}ms decode=${decode.name}${_playbackHeaders.isEmpty ? '' : ' headers=${_playbackHeaders.keys.join(',')}'}',
    );
    _loggedReady = false;
    _loggedPlaying = false;

    final PurerVideoController controller;
    try {
      // libmpv is not initialized during app startup: do it when the first
      // player is actually needed (the call is idempotent)
      videoControllerFactory.init();
      controller = videoControllerFactory.buildController(
        _entry,
        // cloud progress is keyed by URL and handled by this page; the
        // controller handler is disabled because cloud entries have no stable id
        playbackStateHandler: const _NoopPlaybackStateHandler(),
        settings: settings,
        startMillis: resume,
        hardwareAccelerationOverride: _decodeOverride,
        httpHeaders: _playbackHeaders.isEmpty ? null : _playbackHeaders,
      );
    } catch (error, stack) {
      purerLog.error(PurerLogCategory.video, '创建播放器失败: $error\n$stack');
      // no player was built: show the error (and keep the top bar's back button
      // reachable) instead of leaving a spinner up forever
      if (mounted) {
        setState(() {
          _failed = true;
          _showControls = true;
        });
      }
      return;
    }
    _controller = controller;
    _status = PlaybackStatus.idle;
    _statusSub = controller.statusStream.listen((status) {
      if (!mounted) return;
      setState(() => _status = status);
      _setKeepScreenOn(status == PlaybackStatus.playing);
      if (status == PlaybackStatus.playing) {
        if (!_loggedPlaying) {
          _loggedPlaying = true;
          purerLog.info(PurerLogCategory.video, '开始播放 ${DateTime.now().difference(startedAt).inMilliseconds}ms $url');
        }
        _scheduleHideControls();
      }
    });
    _positionSub = controller.positionStream.listen((position) {
      if (mounted) _position.value = position;
    });
    _eventSub = controller.eventStream.listen((event) {
      if (event is! PlaybackErrorEvent) return;
      purerLog.error(PurerLogCategory.video, '播放器错误${event.fatal ? '' : '（可恢复）'}: ${event.message} $url');
      // an error before the first frame is a load failure; afterwards mpv can
      // report recoverable per-track errors, which must not replace the video
      if (event.fatal && mounted && identical(_controller, controller) && !controller.isReady) {
        _loadWatchdog?.cancel();
        _loadWatchdog = null;
        setState(() {
          _failed = true;
          // The link is resolved by the proxy now, so the reason a stream
          // could not open (an expired login, a restricted file) is not in the
          // player's message: the proxy records the provider's own wording.
          _failureDetail = cloudStreamProxy.lastResolveError(_storageUri) ?? _failureDetail;
          // the controls hide during playback; the error screen must keep its
          // back button reachable
          _showControls = true;
        });
      }
    });
    _loadWatchdog = Timer(_loadWatchdogDuration, () => unawaited(_onLoadWatchdog(controller, startedAt)));
    unawaited(
      controller.untilReady.then((_) {
        if (!mounted || !identical(_controller, controller)) return;
        _loadWatchdog?.cancel();
        _loadWatchdog = null;
        if (!_loggedReady) {
          _loggedReady = true;
          purerLog.info(PurerLogCategory.video, '首帧就绪 ${DateTime.now().difference(startedAt).inMilliseconds}ms $url');
        }
        unawaited(_resumeAndPlay(controller, resume));
      }),
    );
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) => _saveProgress());
    _scheduleHideControls();
  }

  // a saved position this close to the end is not worth resuming from;
  // `_recordProgress` already drops one there, but the stored duration can be
  // stale (the file was replaced upstream), so the same bound is checked again
  static const _resumeEndGuard = Duration(milliseconds: 2000);

  // Where playback should start, honouring the configured resumption mode.
  // `ask` is a real prompt: "always" resumes silently, "never" starts at 0, and
  // "ask" lets the user decide for this video.
  Future<int> _resumePosition() async {
    final mode = settings.videoResumptionMode;
    if (mode == VideoResumptionMode.never) return 0;
    final saved = settings.cloudVideoPosition(_storageUri) ?? 0;
    if (saved <= 0) return 0;
    final duration = settings.cloudVideoDuration(_storageUri) ?? 0;
    if (duration > 0 && saved >= duration - _resumeEndGuard.inMilliseconds) return 0;
    if (mode == VideoResumptionMode.always) return saved;

    // `ask`: a prompt dismissed by tapping outside counts as "from start", so
    // the video still opens instead of the page waiting for an answer nobody is
    // going to give (and the position the user just declined is forgotten)
    if (!mounted) return 0;
    setState(() => _resumePromptOpen = true);
    bool? resume;
    try {
      resume = await showPurerDialog<bool>(
        context: context,
        builder: (context) => PurerDialog(
          title: context.l10n.cloudVideoResumeAskTitle,
          content: Text(context.l10n.cloudVideoResumeAskMessage(formatFriendlyDuration(Duration(milliseconds: saved)))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cloudVideoResumeFromStart)),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.cloudVideoResumeContinue)),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _resumePromptOpen = false);
    }
    if (resume == true) return saved;
    // start at 0 and drop the stored position (a position of 0 removes the
    // entry), or the next open would ask about the same place again
    settings.setCloudVideoProgress(_storageUri, 0, 0);
    return 0;
  }

  // No first frame after 20 s: dump what the player is doing, then retry once
  // with software decoding (the usual culprit on older devices is the vendor
  // decoder). If that also fails, show the error instead of spinning forever.
  Future<void> _onLoadWatchdog(PurerVideoController controller, DateTime startedAt) async {
    if (!mounted || !identical(_controller, controller) || controller.isReady) return;
    _loadWatchdog = null;
    final elapsed = DateTime.now().difference(startedAt).inSeconds;
    // the player may be stuck in its own initialization, in which case reading
    // a property never returns either
    final state = await controller.describePlaybackState().timeout(const Duration(seconds: 3), onTimeout: () => '（读取状态超时）');
    purerLog.warn(
      PurerLogCategory.video,
      '视频 ${elapsed}s 未出首帧 ${PurerLog.redactUrl(_entry.uri)} mime=${_entry.mimeType} decode=${settings.videoHardwareAcceleration.name} 当前=${_decodeOverride?.name ?? '默认'} ${state ?? '（无状态）'}',
    );
    if (!mounted || !identical(_controller, controller) || controller.isReady) return;
    if (_decodeOverride != VideoHardwareAcceleration.disabled) {
      purerLog.warn(PurerLogCategory.video, '改用软件解码重新打开');
      _decodeOverride = VideoHardwareAcceleration.disabled;
      showFeedback(context, FeedbackType.info, context.l10n.cloudVideoSoftwareFallback);
      unawaited(_retry());
      return;
    }
    purerLog.error(PurerLogCategory.video, '软件解码仍无法播放');
    setState(() {
      _failed = true;
      // the controls hide during playback; the error screen must keep its back
      // button reachable
      _showControls = true;
    });
  }

  // The resume position is handed to the player as `start` when the media is
  // opened, so mpv seeks while loading and the first frame is already at the
  // resume point (no post-ready seek, no wait for the duration). Attaching the
  // video surface still makes media_kit_video seek to the position it knows
  // (`android_video_controller/real.dart` `widListener`), which jumps back to
  // the start if that position is stale, so keep the position on target while
  // the surface attaches.
  //
  // The stream starts at once (it does not wait for playback to actually begin,
  // which could add seconds before the picture appears). The re-seek guard below
  // stops as soon as the player reports it is playing, so it only covers the
  // loading window instead of a fixed hold.
  Future<void> _resumeAndPlay(PurerVideoController controller, int resume) async {
    unawaited(controller.play());

    final watchUntil = resume > 0 ? DateTime.now().add(_resumeHoldDuration) : DateTime.now();
    var reseeks = 0;
    while (DateTime.now().isBefore(watchUntil)) {
      await Future.delayed(const Duration(milliseconds: 250));
      if (!mounted || !identical(_controller, controller)) return;
      // let the user take over (scrub, seek bar), and stop guarding once the
      // player is genuinely playing (the surface has attached)
      if (_scrubbing || _activePointer != null || controller.isPlaying) break;
      final position = controller.currentPosition;
      // the surface attach resets playback to the very start; only counteract that
      if (resume > 10000 && position < 5000) {
        // mpv cannot seek a network stream before it knows its duration
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (controller.duration <= 0 && DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 100));
          if (!mounted || !identical(_controller, controller)) return;
        }
        debugPrint('cloud video resume: position dropped to $position, re-seeking $resume');
        reseeks++;
        await controller.seekTo(resume);
      }
    }
    // saving stays suppressed until here, so a reset position cannot overwrite
    // the stored one
    _resumePending = false;
    if (reseeks > 0) {
      debugPrint('cloud video resume: re-seeks=$reseeks final=${controller.currentPosition}');
    }
  }

  // switch to another remote video without leaving the player
  Future<void> _playEntry(PurerEntry entry) async {
    final storageUri = entry.uri;
    if (storageUri == _storageUri) return;
    // picking another video while this one is still resolving abandons the
    // older switch: only the newest call may build a player
    final generation = ++_openGeneration;

    _saveProgress();
    // a different file: give it the configured decoding, not the fallback of
    // the previous one
    _decodeOverride = null;
    // Hand the old player off right away so the new one can start loading
    // without waiting for the exit frame capture or the old player's teardown.
    // It is paused before the hand-off: the capture below takes a moment, and
    // until it finishes the old track would still be audible under the new one.
    final old = _controller;
    final oldUri = _storageUri;
    _controller = null;
    _resumePending = false;
    _progressTimer?.cancel();
    _hideTimer?.cancel();
    _loadWatchdog?.cancel();
    _loadWatchdog = null;
    unawaited(_statusSub?.cancel());
    unawaited(_positionSub?.cancel());
    unawaited(_eventSub?.cancel());
    if (old != null) {
      // the release below can dispose the player while this is still in flight,
      // so a rejected pause must not become an unhandled error
      unawaited(old.pause().catchError((Object _) {}));
      unawaited(_captureExitThumbnail(old, oldUri));
    }

    settings.markCloudVisited(storageUri);
    try {
      final resolved = await _resolvePlayback(storageUri, entry: entry);
      if (!mounted || generation != _openGeneration) return;
      setState(() {
        _entry = resolved;
        _storageUri = storageUri;
        _showControls = true;
        _transformationController.value = _transformationController.value.clone()..setIdentity();
      });
      await _createController();
    } catch (error) {
      // a provider that refuses the link (an expired session, a restricted
      // file) used to escape here: the page then had no player, no error and no
      // bars (they are only drawn with a controller), so the only way out was
      // the system back gesture. Show the player's error state instead.
      purerLog.error(PurerLogCategory.video, '获取播放地址失败 ${PurerLog.redactUrl(storageUri)} error=$error');
      if (!mounted || generation != _openGeneration) return;
      setState(() {
        // keep the video that failed, not the previous one: the retry button
        // then asks for this video again instead of silently reopening the old
        // one
        _entry = entry;
        _storageUri = storageUri;
        _status = PlaybackStatus.idle;
        _failed = true;
        _failureDetail = cloudErrorText(error);
        _showControls = true;
      });
    }
  }

  // The video backend streams the file itself, so it needs a URL it can open.
  //
  // A WebDAV service embeds its credentials in the URL, which the player parses
  // itself. A native service's CDN link only answers with the exact headers the
  // link was issued for (a User-Agent the player cannot reliably override, the
  // provider's Referer and cookie), so the player is pointed at the app's own
  // loopback proxy instead: it resolves the link, forwards Range and adds the
  // headers. That also keeps seeking and the player's reconnects working when
  // the provider's link expires mid-playback.
  Future<PurerEntry> _resolvePlayback(String storageUri, {PurerEntry? entry}) async {
    final base = entry ?? _entry;
    final server = cloudRegistry.serverForUrl(storageUri);
    if (server != null && !server.isWebDav) {
      // Do NOT resolve the provider link here. Asking the provider is one or
      // more paced API calls (115 holds a 2/s budget), and waiting for them left
      // the page on a blank spinner for about a second before any player
      // existed. The proxy resolves the link itself the moment the player opens
      // the stream, so the player and its UI appear at once; a provider that
      // refuses the link still surfaces through the player's own error event.
      final localUrl = await cloudStreamProxy.urlFor(
        storageUri,
        // the provider's own link cache lives longer than the proxy's: dropping
        // it is what makes a re-resolve after a rejection actually ask again
        // instead of handing back the link the CDN just refused
        () {
          cloudRegistry.invalidatePlaybackLink(storageUri);
          return cloudRegistry.playbackSource(storageUri);
        },
      );
      _playbackHeaders = const {};
      // Resolve in the background while the player is still starting up. The
      // player builds its video output before it opens the stream (a native
      // surface, tens of milliseconds), which is time the provider's paced
      // API calls (115: about three requests at 2/s) can spend on the link
      // instead of adding to the first byte. Issued and not awaited: the proxy
      // shares an in-flight resolve, so the player's first request joins it.
      cloudStreamProxy.prefetch(storageUri);
      return base.copyWith(uri: localUrl);
    }
    // WebDAV: the URL embeds the credentials (the player parses them), so no
    // extra header is sent; that is exactly the pre-1.3 behaviour
    _playbackHeaders = const {};
    final playable = await cloudRegistry.playbackUrl(storageUri);
    return playable == storageUri ? base : base.copyWith(uri: playable);
  }

  String get _fileName => _entry.sourceTitle ?? _entry.bestTitle ?? 'video';

  Future<void> _onMenuAction(_VideoMenuAction action) async {
    switch (action) {
      case _VideoMenuAction.copyLink:
        // A WebDAV storage URL is usable outside the app (it carries no
        // credentials); a native service's `purer115://` only means something
        // inside the app, so its provider link is copied instead.
        var text = _storageUri;
        if (!text.startsWith('http://') && !text.startsWith('https://')) {
          try {
            text = (await cloudRegistry.playbackSource(_storageUri)).url;
          } catch (_) {
            // keep the storage URL when no link can be resolved
          }
        }
        await Clipboard.setData(ClipboardData(text: text));
        if (mounted) showFeedback(context, FeedbackType.info, context.l10n.cloudLinkCopied);
      case _VideoMenuAction.save:
        final source = await cloudRegistry.playbackSource(_storageUri);
        if (!mounted) return;
        final result = await runCloudTransfer(
          context,
          title: context.l10n.cloudSaveToPhone,
          run: (transferId, onProgress) => storageService.saveRemoteFile(
            url: source.url,
            headers: source.headers,
            name: _fileName,
            mimeType: _entry.mimeType,
            transferId: transferId,
            onProgress: onProgress,
          ),
          cancel: storageService.cancelSaveTransfer,
        );
        if (!mounted) return;
        if (result == null) {
          showFeedback(context, FeedbackType.info, context.l10n.cloudTransferCancelled);
          return;
        }
        showFeedback(
          context,
          result ? FeedbackType.info : FeedbackType.warn,
          result ? context.l10n.genericSuccessFeedback : context.l10n.genericFailureFeedback,
        );
      case _VideoMenuAction.share:
        final source = await cloudRegistry.playbackSource(_storageUri);
        if (!mounted) return;
        final ok = await runCloudTransfer(
          context,
          title: isDesktopPlatform ? context.l10n.cloudRevealInFolder : context.l10n.cloudShare,
          run: (transferId, onProgress) => shareService.shareRemoteFile(
            url: source.url,
            headers: source.headers,
            name: _fileName,
            mimeType: _entry.mimeType,
            transferId: transferId,
          ),
          cancel: shareService.cancelShare,
        );
        if (!mounted) return;
        if (ok == null) {
          showFeedback(context, FeedbackType.info, context.l10n.cloudTransferCancelled);
          return;
        }
        if (!ok) showFeedback(context, FeedbackType.warn, context.l10n.genericFailureFeedback);
    }
  }

  Future<void> _showVideoBrowser() async {
    final resource = await showModalBottomSheet<CloudResource>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => CloudVideoBrowserSheet(playingUri: _storageUri),
    );
    if (resource == null || !mounted) return;
    await _playEntry(cloudEntryFromResource(resource, mimeType: cloudMimeForResource(resource)));
  }

  Future<void> _retry() async {
    final old = _controller;
    // detach first: the page's own `dispose` (and a second retry) must not
    // release the same player twice, and the new one is built while this one is
    // still being torn down
    _controller = null;
    _resumePending = false;
    unawaited(_statusSub?.cancel());
    unawaited(_positionSub?.cancel());
    unawaited(_eventSub?.cancel());
    _loadWatchdog?.cancel();
    _loadWatchdog = null;
    // a retry starts from the original entry: a link resolved earlier may have
    // expired, and asking the provider again is what makes the retry work
    // (WebDAV answers at once with its own URL, so this is cheap for it too)
    setState(() => _failed = false);
    unawaited(_resolveThenCreate());
    await old?.dispose();
  }

  Future<void> _setKeepScreenOn(bool on) async {
    if (_keepScreenOn == on) return;
    _keepScreenOn = on;
    if (on) {
      await windowService.keepScreenOn(true);
    } else {
      await windowService.keepScreenOn(false);
    }
  }

  void _scheduleHideControls() {
    _hideTimer?.cancel();
    if (!(_controller?.isPlaying ?? false)) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  void _toggleControls() {
    if (_suppressTap) {
      _suppressTap = false;
      return;
    }
    setState(() => _showControls = !_showControls);
    if (_showControls) _scheduleHideControls();
  }

  // long press to speed up

  void _onLongPressStart(LongPressStartDetails details) {
    final controller = _controller;
    if (controller == null || _transformed) return;
    if (!controller.isPlaying || !controller.canSetSpeedNotifier.value) return;
    _speedBeforeLongPress = controller.speed;
    controller.setSpeed(settings.videoLongPressSpeed);
    if (mounted) setState(() {});
  }

  void _onLongPressEnd(LongPressEndDetails details) {
    final previous = _speedBeforeLongPress;
    _speedBeforeLongPress = null;
    final controller = _controller;
    if (controller != null && previous != null) {
      controller.setSpeed(previous);
    }
    if (mounted) setState(() {});
  }

  // swipe horizontally to scrub the position precisely

  // a full width swipe moves the position by a bounded window, so the position
  // can be adjusted finely instead of jumping by tens of seconds
  double _scrubWindowSeconds(int durationMillis) => (durationMillis / 1000 * .05).clamp(_scrubWindowMinSecs, _scrubWindowMaxSecs);

  int _scrubTargetFor(Offset delta, Size size, int durationMillis, int startPosition) {
    final deltaMillis = (delta.dx / size.width * _scrubWindowSeconds(durationMillis) * 1000).round();
    return (startPosition + deltaMillis).clamp(0, durationMillis);
  }

  void _onPointerDown(PointerDownEvent event) {
    _suppressTap = false;
    _pointerCount++;
    // a second finger means a pinch, not a scrub
    if (_pointerCount > 1) {
      _abortScrub();
      return;
    }
    if (_transformed) return;
    _activePointer = event.pointer;
    _scrubPointerStart = event.position;
    _scrubbing = false;
    _scrubCancelled = false;
  }

  // cancels an in progress scrub without seeking
  void _abortScrub() {
    _activePointer = null;
    _scrubPointerStart = null;
    final wasScrubbing = _scrubbing;
    _scrubbing = false;
    _scrubCancelled = false;
    if (wasScrubbing) {
      _suppressTap = true;
      final controller = _controller;
      if (_playingOnScrubStart && controller != null) {
        unawaited(controller.play());
      }
    }
    if (mounted) setState(() {});
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer || _pointerCount > 1) return;
    final start = _scrubPointerStart;
    if (start == null) return;
    // a long press takes precedence over scrubbing
    if (_longPressing) return;

    final controller = _controller;
    if (controller == null || !controller.isReady) return;
    final duration = controller.duration;
    if (duration <= 0) return;

    final size = MediaQuery.sizeOf(context);
    final delta = event.position - start;

    if (!_scrubbing) {
      // only start scrubbing on a mostly horizontal drag
      if (delta.dx.abs() < _scrubStartThreshold || delta.dx.abs() < delta.dy.abs()) return;
      _scrubbing = true;
      _playingOnScrubStart = controller.isPlaying;
      if (_playingOnScrubStart) controller.pause();
      _scrubStartPosition = controller.currentPosition;
      _scrubTargetPosition = _scrubStartPosition;
    }

    _scrubTargetPosition = _scrubTargetFor(delta, size, duration, _scrubStartPosition);
    _scrubCancelled = delta.dy.abs() > size.height * _cancelZoneRatio;
    // preview the target on the seek bar
    _position.value = _scrubTargetPosition;
    setState(() {});
  }

  void _onPointerUp(PointerUpEvent event) {
    _pointerCount = (_pointerCount - 1).clamp(0, 10);
    if (event.pointer != _activePointer) return;
    _finishScrub();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _pointerCount = (_pointerCount - 1).clamp(0, 10);
    if (event.pointer != _activePointer) return;
    _scrubCancelled = true;
    _finishScrub();
  }

  void _finishScrub() {
    _activePointer = null;
    _scrubPointerStart = null;
    final wasScrubbing = _scrubbing;
    final cancelled = _scrubCancelled;
    final target = _scrubTargetPosition;
    _scrubbing = false;
    _scrubCancelled = false;

    if (wasScrubbing) {
      // swallow the tap that follows, so it does not toggle the controls
      _suppressTap = true;
      final controller = _controller;
      if (controller != null) {
        if (!cancelled) {
          unawaited(controller.seekTo(target));
        }
        if (_playingOnScrubStart) {
          unawaited(controller.play());
        }
      }
    }
    if (mounted) setState(() {});
  }

  Widget _buildScrubHud(BuildContext context, PurerVideoController controller) {
    final duration = controller.duration;
    final target = _scrubTargetPosition;
    final delta = target - _scrubStartPosition;
    final deltaText = '${delta >= 0 ? '+' : '-'}${formatFriendlyDuration(Duration(milliseconds: delta.abs()))}';
    final color = _scrubCancelled ? Colors.redAccent : Colors.white;
    return Align(
      alignment: Alignment.center,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${formatFriendlyDuration(Duration(milliseconds: target))} / ${formatFriendlyDuration(Duration(milliseconds: duration))}',
                style: TextStyle(color: color, fontSize: 20, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                _scrubCancelled ? context.l10n.videoScrubReleaseToCancel : deltaText,
                style: TextStyle(color: _scrubCancelled ? Colors.redAccent : Colors.white70, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopHud(BuildContext context, String text) {
    return Align(
      alignment: const Alignment(0, -.75),
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            text,
            style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w500),
          ),
        ),
      ),
    );
  }

  Widget _buildSpeedHud(BuildContext context) {
    final speed = _controller?.speed ?? settings.videoLongPressSpeed;
    return Align(
      alignment: Alignment.center,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            '${speed.toStringAsFixed(2)}x',
            style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w500),
          ),
        ),
      ),
    );
  }

  // The already-decoded thumbnail of this video, if the grid left one behind.
  // `bestCachedThumbnail` would fall back to asking for one (a video frame
  // extraction), which is exactly the work the player is about to do itself.
  ThumbnailProvider? get _loadingPreview => _entry.cachedThumbnails.firstOrNull;

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final hasError = _failed || _status == PlaybackStatus.error;
    final ready = controller?.isReady ?? false;

    final scaffold = PurerScaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (controller != null)
            Positioned.fill(
              // raw pointer events are used for scrubbing so the gesture does
              // not have to win the arena against `InteractiveViewer`
              child: Listener(
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _onPointerUp,
                onPointerCancel: _onPointerCancel,
                onPointerSignal: _onDesktopPointerSignal,
                child: GestureDetector(
                  // tap toggles the controls, long press speeds up playback,
                  // while two fingers pinch to zoom
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleControls,
                  onSecondaryTapDown: isDesktopPlatform ? (details) => unawaited(_showVideoContextMenu(details.globalPosition)) : null,
                  onLongPressStart: _onLongPressStart,
                  onLongPressEnd: _onLongPressEnd,
                  onDoubleTap: _resetZoom,
                  child: InteractiveViewer(
                    transformationController: _transformationController,
                    // below 1 so a large screen can play the video in a small
                    // area, e.g. while doing something else beside it
                    minScale: .2,
                    maxScale: 5,
                    // on desktop the wheel is the volume, not a zoom: Ctrl+wheel
                    // zooms the picture instead (handled by the page)
                    scaleEnabled: !isDesktopPlatform,
                    panEnabled: _transformed,
                    onInteractionEnd: _snapZoom,
                    child: Center(
                      child: VideoView(entry: _entry, controller: controller),
                    ),
                  ),
                ),
              ),
            ),
          if (controller != null && _scrubbing) _buildScrubHud(context, controller),
          if (_longPressing && controller != null) _buildSpeedHud(context),
          // scrubbing pauses the player for the duration of the gesture: the
          // big play button is only for a deliberate pause
          if (controller != null && ready && !controller.isPlaying && _showControls && !_scrubbing && !_longPressing)
            Center(
              child: IconButton(
                iconSize: 72,
                color: Colors.white70,
                icon: const Icon(AIcons.play),
                onPressed: () {
                  controller.play();
                  _scheduleHideControls();
                },
              ),
            ),
          // The thumbnail the grid already decoded, blurred, behind the
          // spinner: a player that still has to resolve the link and decode a
          // first frame otherwise shows a plain black page, which reads as
          // "nothing happened". It is a cached bitmap, so it costs no network.
          if (!ready && !hasError && !_resumePromptOpen && _loadingPreview != null)
            Center(
              child: Opacity(
                opacity: .45,
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                  child: Image(image: _loadingPreview!, fit: BoxFit.contain, errorBuilder: (context, error, stack) => const SizedBox.shrink()),
                ),
              ),
            ),
          // waiting for the user (the resume prompt) is not loading: a spinner
          // there would sit behind the dialog implying progress that is not
          // happening
          if (!ready && !hasError && !_resumePromptOpen) const Center(child: CircularProgressIndicator()),
          if (hasError)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      context.l10n.webdavVideoError,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                    if (_failureDetail != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _failureDetail!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ],
                    const SizedBox(height: 16),
                    OutlinedButton(onPressed: _retry, child: Text(context.l10n.webdavRefresh)),
                  ],
                ),
              ),
            ),
          if (_desktopHud != null) _buildDesktopHud(context, _desktopHud!),
          // the top bar is drawn even without a player: the back button is the
          // only way out when opening a video failed, and the bars used to be
          // hidden in exactly that case
          _buildTopBar(context, controller),
          if (controller != null) _buildBottomBar(context, controller),
        ],
      ),
    );

    // the player must stay alive while the exit frame is captured, but the pop
    // must not wait for it: the page is dismissed at once and the player only
    // outlives it long enough to grab (and save) the last frame
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || _leaving) return;
        _leaveWithSnapshot(result);
      },
      child: scaffold,
    );
  }

  void _leaveWithSnapshot(Object? result) {
    _leaving = true;
    // a resolve or a resume prompt still in flight must not build a player for
    // a page that is going away
    _openGeneration++;
    _saveProgress(persist: true);
    // hand the player over before popping, so `dispose` leaves it alone and
    // the background capture below can still use it. Pausing first stops the
    // audio immediately: the capture is best effort and must not keep the sound
    // going after the page is gone.
    final controller = _controller;
    final storageUri = _storageUri;
    _controller = null;
    Navigator.of(context).pop(result);
    if (controller != null) {
      // the release below can dispose the player while this is still in flight,
      // so a rejected pause must not become an unhandled error
      unawaited(controller.pause().catchError((Object _) {}));
      unawaited(_captureExitThumbnail(controller, storageUri));
    }
  }

  // How long the exit capture may hold on to the player. A player released late
  // keeps its audio and its decoder alive, so the capture is best effort:
  // whatever has not arrived by then is dropped.
  static const _exitCaptureTimeout = Duration(seconds: 3);

  // Captures the exit frame, releases the player, then saves the frame (which
  // may upload to the shared cache) on its own. Nothing here blocks the user,
  // who has already left the page or moved to the next video.
  //
  // The capture is never a precondition for the release: the player is disposed
  // as soon as the bounded capture returns, or when the hard cap fires first,
  // whichever comes first. `dispose` runs exactly once on every path (the cap
  // firing while the capture is still running included), because every caller
  // awaits the same future.
  Future<void> _captureExitThumbnail(PurerVideoController controller, String storageUri) async {
    Uint8List? bytes;
    var duration = 0;
    Future<void>? disposal;
    Future<void> release() => disposal ??= controller.dispose().catchError((Object _) {});
    final cap = Timer(_exitCaptureTimeout, () => unawaited(release()));
    try {
      duration = controller.duration;
      // record the duration even when the user did not watch past the start
      if (duration > 0) settings.setCloudVideoDuration(storageUri, duration);
      // a video that already has a thumbnail (scraped, extracted while
      // browsing, or captured on an earlier exit) is left alone: capturing and
      // uploading again would overwrite the same mirror file and pay for the
      // frame twice
      final hasThumbnail = await cloudVideoThumbnailExists(storageUri);
      if (!hasThumbnail && controller.currentPosition > 0) {
        // bounded, so a stuck player cannot keep the controller alive forever
        bytes = await controller.captureFrame().timeout(const Duration(seconds: 2), onTimeout: () => null);
      }
    } catch (_) {
      // best effort: the grid keeps whatever it had
    } finally {
      cap.cancel();
      await release();
    }
    if (bytes == null || bytes.isEmpty) return;
    try {
      await saveCloudVideoThumbnail(storageUri, bytes, durationMillis: duration > 0 ? duration : null);
      // drop the tile's in-memory thumbnail so it picks the new frame up
      EntryCache.evict(storageUri);
    } catch (_) {
      // best effort: the grid keeps whatever it had
    }
  }

  // `controller` is null while a video is being opened (or failed to open):
  // the bar still renders, with only the back button, so leaving the page never
  // depends on a player existing.
  Widget _buildTopBar(BuildContext context, PurerVideoController? controller) {
    final title = _entry.sourceTitle ?? _entry.bestTitle ?? '';
    final duration = controller?.duration ?? 0;
    final subtitle = duration > 0 ? formatFriendlyDuration(Duration(milliseconds: duration)) : null;
    return Align(
      alignment: Alignment.topCenter,
      child: AnimatedOpacity(
        opacity: _showControls ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: IgnorePointer(
          ignoring: !_showControls,
          child: Container(
            width: double.infinity,
            // a notch or a rounded corner in landscape covers the system bars,
            // so the row keeps clear of the left/right insets too
            padding: EdgeInsets.only(
              top: MediaQuery.paddingOf(context).top + 4,
              bottom: 24,
              left: MediaQuery.paddingOf(context).left,
              right: MediaQuery.paddingOf(context).right,
            ),
            decoration: const BoxDecoration(
              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.black87, Colors.transparent]),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  color: Colors.white,
                  onPressed: () => Navigator.maybePop(context),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ScrollingText(
                        title,
                        // no point animating a title nobody can see
                        enabled: _showControls && settings.cloudVideoTitleScroll,
                        style: const TextStyle(color: Colors.white, fontSize: 16),
                      ),
                      if (subtitle != null) Text(subtitle, style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    ],
                  ),
                ),
                if (controller != null) ...[
                  IconButton(
                    tooltip: context.l10n.cloudVideoBrowserTitle,
                    icon: const Icon(Icons.video_library_outlined),
                    color: Colors.white,
                    onPressed: _showVideoBrowser,
                  ),
                  // the rotate button only exists on a phone/tablet; a desktop
                  // window is resized freely instead
                  if (!isDesktopPlatform)
                    IconButton(
                      tooltip: _landscape ? context.l10n.webdavOrientationPortrait : context.l10n.webdavOrientationLandscape,
                      icon: Icon(_landscape ? Icons.stay_current_portrait : Icons.stay_current_landscape),
                      color: Colors.white,
                      onPressed: _toggleOrientation,
                    ),
                  PopupMenuButton<_VideoMenuAction>(
                    tooltip: context.l10n.cloudMoreActions,
                    icon: const Icon(Icons.more_vert, color: Colors.white),
                    onSelected: (action) => unawaited(_onMenuAction(action)),
                    itemBuilder: (context) => [
                      PopupMenuItem(value: _VideoMenuAction.save, child: Text(context.l10n.cloudSaveToPhone)),
                      PopupMenuItem(
                        value: _VideoMenuAction.share,
                        child: Text(isDesktopPlatform ? context.l10n.cloudRevealInFolder : context.l10n.cloudShare),
                      ),
                      PopupMenuItem(value: _VideoMenuAction.copyLink, child: Text(context.l10n.cloudCopyLink)),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context, PurerVideoController controller) {
    final playing = controller.isPlaying;
    final muted = controller.isMuted;
    final speed = controller.speed;
    return Align(
      alignment: Alignment.bottomCenter,
      child: AnimatedOpacity(
        opacity: _showControls ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: IgnorePointer(
          ignoring: !_showControls,
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.only(
              top: 24,
              bottom: MediaQuery.paddingOf(context).bottom + 8,
              left: MediaQuery.paddingOf(context).left,
              right: MediaQuery.paddingOf(context).right,
            ),
            decoration: const BoxDecoration(
              gradient: LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Colors.black87, Colors.transparent]),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SeekBar(controller: controller, position: _position, onInteract: _scheduleHideControls),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton(
                      color: Colors.white,
                      icon: const Icon(AIcons.replay10),
                      onPressed: () => _seekBy(controller, -10),
                    ),
                    IconButton(
                      iconSize: 44,
                      color: Colors.white,
                      icon: Icon(playing ? AIcons.pause : AIcons.play),
                      onPressed: () {
                        if (playing) {
                          controller.pause();
                        } else {
                          controller.play();
                          _scheduleHideControls();
                        }
                      },
                    ),
                    IconButton(
                      color: Colors.white,
                      icon: const Icon(AIcons.skip10),
                      onPressed: () => _seekBy(controller, 10),
                    ),
                    IconButton(
                      color: Colors.white,
                      icon: Icon(muted ? AIcons.mute : AIcons.unmute),
                      onPressed: () {
                        controller.mute(!muted);
                        _scheduleHideControls();
                      },
                    ),
                    PopupMenuButton<double>(
                      tooltip: '',
                      itemBuilder: (context) => [
                        for (final s in CloudVideoPage._speeds)
                          PopupMenuItem(
                            value: s,
                            child: Row(
                              children: [
                                // the current rate is marked instead of only
                                // being shown on the button
                                SizedBox(
                                  width: 22,
                                  child: s == speed ? const Icon(Icons.check, size: 18) : null,
                                ),
                                Text(_formatSpeed(s)),
                              ],
                            ),
                          ),
                      ],
                      onSelected: (v) {
                        controller.setSpeed(v);
                        _scheduleHideControls();
                      },
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(_formatSpeed(speed), style: const TextStyle(color: Colors.white, fontSize: 14)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _seekBy(PurerVideoController controller, int seconds) {
    final duration = controller.duration;
    final target = (controller.currentPosition + seconds * 1000).clamp(0, duration);
    controller.seekTo(target);
    _scheduleHideControls();
  }

  static String _formatSpeed(double speed) => '${speed == speed.roundToDouble() ? speed.toStringAsFixed(1) : speed}x';
}

class _SeekBar extends StatefulWidget {
  final PurerVideoController controller;
  final ValueListenable<int> position;
  // keeps the controls (and this bar) on screen while the user drags
  final VoidCallback? onInteract;

  const new({required this.controller, required this.position, this.onInteract});

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  // tabular digits keep the slider from shifting as the seconds change
  static const _timeStyle = TextStyle(color: Colors.white70, fontSize: 12, fontFeatures: [FontFeature.tabularFigures()]);
  int? _dragPosition;

  Widget _time(String text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    // a fixed minimum keeps the two sides aligned; beyond it the label grows
    // instead of clipping (a video over an hour no longer loses its hour)
    child: ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 52),
      child: Text(text, textAlign: TextAlign.center, style: _timeStyle),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: widget.position,
      builder: (context, position, child) {
        final duration = widget.controller.duration;
        final current = (_dragPosition ?? position).clamp(0, duration <= 0 ? 1 : duration);
        return Row(
          children: [
            _time(formatFriendlyDuration(Duration(milliseconds: current))),
            Expanded(
              child: Slider(
                value: duration > 0 ? (current / duration).clamp(0.0, 1.0) : 0.0,
                onChanged: duration > 0
                    ? (v) {
                        widget.onInteract?.call();
                        setState(() => _dragPosition = (v * duration).round());
                      }
                    : null,
                onChangeStart: duration > 0 ? (_) => widget.onInteract?.call() : null,
                onChangeEnd: duration > 0
                    ? (v) {
                        widget.onInteract?.call();
                        widget.controller.seekTo((v * duration).round());
                        setState(() => _dragPosition = null);
                      }
                    : null,
              ),
            ),
            _time(formatFriendlyDuration(Duration(milliseconds: duration))),
          ],
        );
      },
    );
  }
}

// Cloud progress is stored by URL, so the controller must not also write to the
// local playback database (cloud entries have no stable id).
class _NoopPlaybackStateHandler implements PlaybackStateHandler {
  const new();

  @override
  Future<int?> getResumeTime({required int entryId, required BuildContext context}) async => null;

  @override
  Future<void> saveResumeTime({required int entryId, required int position, required double progress}) async {}
}
