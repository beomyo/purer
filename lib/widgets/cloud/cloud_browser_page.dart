import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:purer/image_providers/cloud_sprite_provider.dart';
import 'package:purer/model/entry/cache.dart';
import 'package:purer/model/entry/entry.dart';
import 'package:purer/model/entry/extensions/props.dart';
import 'package:purer/model/settings/modules/cloud.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_entry.dart';
import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/ref/mime_types.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/common/service_policy.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:purer/services/media/cloud_mime.dart';
import 'package:purer/theme/format.dart';
import 'package:purer/theme/icons.dart';
import 'package:purer/utils/cloud_url.dart';
import 'package:purer/utils/desktop_input.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/utils/file_utils.dart';
import 'package:purer/utils/platform_compat.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/widgets/common/action_mixins/feedback.dart';
import 'package:purer/widgets/common/basic/draggable_scrollbar/scrollbar.dart';
import 'package:purer/widgets/common/horizontal_mouse_wheel.dart';
import 'package:purer/widgets/common/basic/scaffold.dart';
import 'package:purer/widgets/common/basic/text/scrolling_text.dart';
import 'package:purer/widgets/common/behaviour/eager_scale_gesture_recognizer.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:purer/widgets/common/identity/empty.dart';
import 'package:purer/widgets/common/identity/scroll_thumb.dart';
import 'package:purer/widgets/common/thumbnail/image.dart';
import 'package:purer/widgets/cloud/cloud_folder_picker.dart';
import 'package:purer/widgets/cloud/cloud_options_sheet.dart';
import 'package:purer/widgets/cloud/cloud_transfer_dialog.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:purer/widgets/cloud/cloud_video_page.dart';
import 'package:purer/widgets/cloud/cloud_view_options.dart';
import 'package:purer/widgets/cloud/cloud_viewer_page.dart';
import 'package:purer/widgets/cloud/loupe_magnifier.dart';
import 'package:purer/widgets/dialogs/destructive_confirm.dart';
import 'package:purer_model/purer_model.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

enum _LoadState { loading, ready, error }

// remote thumbnails can fail transiently (timeout, rate limit): retry a few
// times with a growing delay, after the extraction cooldown has expired
const _cloudThumbnailRetryDelays = [Duration(milliseconds: 500), Duration(seconds: 2), Duration(seconds: 6), Duration(seconds: 20)];

// duration badge of a cloud video, or null when it is unknown or hidden
String? _cloudVideoDurationText(PurerEntry entry, {required bool visible}) {
  if (!entry.isVideo || !visible) return null;
  final durationMillis = settings.cloudVideoDuration(entry.uri);
  if (durationMillis == null || durationMillis <= 0) return null;
  return formatFriendlyDuration(Duration(milliseconds: durationMillis));
}

class CloudBrowserPage extends StatefulWidget {
  static const routeName = '/cloud/browse';
  static const double addressBarHeight = 42;

  final CloudServer server;
  final String? initialUrl;

  const new({super.key, required this.server, this.initialUrl});

  @override
  State<CloudBrowserPage> createState() => _CloudBrowserPageState();
}

class _CloudBrowserPageState extends State<CloudBrowserPage> with TickerProviderStateMixin, FeedbackMixin {
  static const int _maxFolderSnapshots = 30;
  static const int _maxFolderLists = 60;
  // bound the memory held by listing snapshots even when each folder is huge
  static const int _maxSnapshotEntries = 20000;
  // bound the aspect ratios learned during a long session
  static const int _maxCachedAspects = 20000;

  final ValueNotifier<_LoadState> _state = ValueNotifier(_LoadState.loading);
  final ValueNotifier<String> _error = ValueNotifier('');
  final ValueNotifier<List<CloudResource>> _folders = ValueNotifier([]);
  final ValueNotifier<List<PurerEntry>> _media = ValueNotifier([]);
  // recreated per folder so the saved offset applies to the first layout (see
  // `_bindScrollController`), and swapped through `_scrollGeneration`
  ScrollController _scrollController = ScrollController();
  String? _scrollBoundUrl;
  int _scrollGeneration = 0;
  final ScrollController _addressScrollController = ScrollController();
  final GlobalKey _currentCrumbKey = GlobalKey();
  final GlobalKey _addressViewportKey = GlobalKey();

  // visited folders, in navigation order. Going back moves `_trailIndex`
  // without dropping the deeper entries, so the address bar can still offer
  // them and returning to one is instant (the listing is cached).
  List<String> _trail = [];
  int _trailIndex = 0;
  late String _currentUrl;
  StreamSubscription? _settingsSub;

  // listing snapshots per folder, so navigating back and forth does not list
  // the same folder again; `_folderLists` only keeps the folders of a listing
  // and is enough to find the sibling to move to on over-scroll
  final Map<String, _FolderSnapshot> _folderSnapshots = {};
  final Map<String, List<CloudResource>> _folderLists = {};
  final Set<String> _primingParents = {};
  // sibling folders whose first screen is being fetched ahead of the switch,
  // so a caller can await the request already in flight instead of starting
  // a second one (or timing out while it is still running)
  final Map<String, Future<void>> _prefetchFutures = {};
  // the next-folder prefetch stops at this many bytes: a sibling folder may
  // hold thousands of full originals, and warming more than a screen spends
  // the user's traffic on pictures they may never open
  static const int _prefetchBudgetBytes = 8 << 20;
  // uris the current prefetch run has started, so a folder change (or leaving
  // the page) can drop them instead of letting them compete with what is on
  // screen; `_prefetchRun` invalidates the loop itself
  final Set<String> _prefetchUris = {};
  String? _prefetchUrl;
  int _prefetchRun = 0;
  // images decoded in this session, so the long-press magnifier never
  // enlarges a loading placeholder
  final Set<String> _loadedImageUris = {};
  // set by an image tile on pointer down (deepest listener runs first)
  String? _pointerImageUri;
  // a folder opened by the auto motion starts at the top, whatever offset the
  // user last stopped at in it
  bool _startAtTop = false;
  bool _advancingToNextFolder = false;
  // true while the address bar's delete action runs: a second tap must not
  // delete the folder that replaced the first one
  bool _deletingCurrentFolder = false;
  // a folder that was just swapped in has no layout yet (maxScrollExtent is 0),
  // which would look like 'already at the end': ignore end detection briefly
  DateTime _endGuardUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, DateTime> _siblingRetryAfter = {};
  int _snapshotEntryCount = 0;
  // The listing request whose result may be applied. A folder can be opened
  // again while an earlier listing is still in flight (a slow server, and the
  // user going back and forth); the old response must neither overwrite the
  // newer listing nor turn a successful page into an error.
  int _fetchToken = 0;

  // over-scroll progress towards the next sibling folder (mosaic only)
  final ValueNotifier<double> _nextFolderProgress = ValueNotifier(0);
  final ValueNotifier<CloudResource?> _nextFolder = ValueNotifier(null);
  Timer? _overscrollTimer;
  double _overscroll = 0;
  double _overscrollThreshold = 0;
  bool _overscrollLocked = false;
  int _pointerCount = 0;
  // over-scroll swallowed while the parent listing was still unknown: replayed
  // as soon as it arrives, so the pull that started the request is not lost
  // (the first pull used to be swallowed and had to be repeated)
  double _swallowedOverscroll = 0;
  bool _siblingReplayPending = false;
  Future<void>? _siblingPrime;

  // Mosaic auto-scroll & auto-page flip
  final ValueNotifier<bool> _autoScrollingNotifier = ValueNotifier(false);
  final ValueNotifier<bool> _autoFlippingNotifier = ValueNotifier(false);
  late final Ticker _autoScrollTicker;
  Duration _lastAutoScrollTick = Duration.zero;
  Timer? _mosaicFlipTimer;
  bool _userInteracting = false;
  // the route this page is shown by. `_shouldRunAutoMotion` runs on every tick
  // of the auto scroll, and walking the tree for the route each time would be
  // wasted work
  ModalRoute<dynamic>? _route;
  // re-checks whether the page is in front again while the auto motion is
  // paused; the app installs no `RouteObserver`, so there is nothing to hook
  // a `RouteAware` callback into
  Timer? _autoMotionResumeTimer;

  // Batch selection state
  bool _selectionMode = false;
  final Set<PurerEntry> _selectedEntries = {};
  // folders take part in selection too: a whole subtree can be deleted in one
  // action instead of opening the folder or using its long-press menu
  final Set<CloudResource> _selectedFolders = {};
  // background cache cleanup of deleted entries, chained so several batches
  // do not hit the cache server at the same time
  Future<void> _cacheCleanup = Future<void>.value();
  // bumped when the cached thumbnails of the current folder are dropped, so
  // the tiles are recreated and resolve their providers again
  int _thumbnailGeneration = 0;

  // Mosaic loupe magnifier
  bool _magnifying = false;
  final ValueNotifier<Offset> _magnifierPosition = ValueNotifier(Offset.zero);
  bool _justTerminatedAutoMotion = false;
  Timer? _magnifierTimer;
  Offset? _magnifierPointerDownPos;
  // a tap that only released the magnifier must not open the picture
  bool _suppressTap = false;
  ScrollHoldController? _magnifierHold;

  // immersive: hide the app bar while scrolling down
  bool _immersive = false;
  double _lastScrollPixels = 0;
  DateTime _lastScrollPersist = DateTime.fromMillisecondsSinceEpoch(0);

  // pinch to resize
  double _scaleStartColumns = 3;
  // live column count during a pinch, so the gesture does not write the stored
  // preference (and notify every listener) on every frame
  double? _liveColumns;

  // memoized sorting/layout: every rebuild (thumbnail aspect learning every
  // 200 ms, selection taps, immersive toggles) re-sorted the whole folder,
  // which is expensive for a folder with thousands of entries
  List<PurerEntry>? _sortedMediaSource;
  String _sortedMediaFilter = '';
  String _sortedMediaSort = '';
  List<PurerEntry> _sortedMediaCache = const [];
  // "only videos with a sprite sheet" and the sprite set it was computed from
  bool _sortedMediaSpriteOnly = false;
  Set<String> _sortedMediaSpriteUris = const {};
  List<CloudResource>? _sortedFolderSource;
  bool _sortedFolderDescending = false;
  List<CloudResource> _sortedFolderCache = const [];
  List<(List<int>, double)>? _mosaicRowsCache;
  String? _mosaicRowsKey;
  List<(List<int>, double)>? _mosaicColsCache;
  String? _mosaicColsKey;
  // ratios the cached rows/columns were laid out with, and the version they
  // were computed from. A newly learned ratio only re-lays out the tail, so
  // the rows already on screen keep their height
  List<double>? _mosaicRowsAspects;
  int _mosaicRowsAspectsVersion = 0;
  List<double>? _mosaicColsAspects;
  int _mosaicColsAspectsVersion = 0;
  int _aspectsVersion = 0;

  // memoized video-only test: a folder with thousands of videos used to be
  // scanned on every rebuild and scroll event
  List<PurerEntry>? _videoModeSource;
  String _videoModeFilter = '';
  bool _videoModeCache = false;
  // memoized name-sorted siblings for the over-scroll hint and auto motion:
  // sorting the parent listing on every scroll tick was wasted work
  List<CloudResource>? _siblingSortSource;
  bool _siblingSortDescending = false;
  List<CloudResource> _siblingSortCache = const [];

  // mosaic aspect ratios (uri -> width / height), filled in the background
  final Map<String, double> _aspects = {};
  // uris of the current folder's videos that have a sprite sheet, so a tile
  // prefers the animation and skips extracting a frame that would just be hidden
  Set<String> _spriteUris = {};
  // folder whose sprite availability is known. The "only sprite videos" filter
  // waits for it, so opening or switching a folder does not briefly hide every
  // video while the mirror listing is still on its way.
  String? _spriteIndexUrl;
  // sprite uris learned earlier in the session (from the mirror listing), so
  // going back to a cached folder shows its animations immediately instead of
  // waiting for another listing (or a pull-to-refresh)
  final Set<String> _knownSpriteUris = {};
  Timer? _aspectFlushTimer;
  Timer? _abandonTimer;

  String get _baseUrl => widget.server.url.endsWith('/') ? widget.server.url : '${widget.server.url}/';

  @override
  void initState() {
    super.initState();
    _currentUrl = _asFolderUrl(widget.initialUrl ?? _baseUrl);
    _trail = [..._ancestorsFor(_currentUrl), _currentUrl];
    _trailIndex = _trail.length - 1;
    _scrollController.addListener(_onScroll);
    _autoScrollTicker = createTicker(_onMosaicAutoScrollTick);
    _installDesktopKeys();
    _settingsSub = settings.updateStream.listen((event) {
      if (const [
        SettingKeys.cloudImageLayoutKey,
        SettingKeys.cloudVideoLayoutKey,
        SettingKeys.cloudFolderLayoutsKey,
        SettingKeys.cloudLayoutPerFolderKey,
        // the horizontal/vertical mosaic is a different widget tree, not just a
        // paint option: without this the setting only applied on a later rebuild
        SettingKeys.cloudMosaicScrollDirectionKey,
        // the decode quality is part of the tile keys, so a change rebuilds
        // them and re-resolves their providers at the new cap
        SettingKeys.cloudThumbnailQualityKey,
        // the list layout reads the loading state directly (only the tiles of
        // the other layouts select it)
        SettingKeys.cloudVideoThumbnailsKey,
        // sprite animation options change how the tiles animate
        SettingKeys.cloudSpriteAnimationEnabledKey,
        SettingKeys.cloudSpriteAnimationSpeedKey,
        SettingKeys.cloudSpriteAnimationOrderKey,
        SettingKeys.cloudSpriteStartPercentKey,
        SettingKeys.cloudSpriteManualKey,
        SettingKeys.cloudSpriteOnlyKey,
      ].contains(event.key)) {
        // No `isCurrent` guard: these options are changed from a modal sheet,
        // which makes the browser route non-current, so the change would only
        // apply at the next unrelated rebuild.
        if (mounted) setState(() {});
      } else if (event.key == SettingKeys.cloudSpritePlaybackZoneKey) {
        // the band the sheets may play in changed: tiles check it on their next
        // frame, they only need the new rect published
        WidgetsBinding.instance.addPostFrameCallback((_) => _updateSpritePlaybackBand());
        if (mounted) setState(() {});
      } else if (event.key == SettingKeys.cloudVideoPositionsKey) {
        // a duration probed while extracting a thumbnail arrived in the
        // background: refresh the badges (the video player writes this key too,
        // hence the visible-route guard)
        //
        // Only a duration sort can order differently now: dropping the sort for
        // every position update re-sorted the whole folder while a video was
        // playing (and the player writes this key while it runs)
        if (settings.cloudSort.startsWith('duration')) _sortedMediaSource = null;
        if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
          setState(() {});
        }
      }
    });
    _fetch();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // cached once: the auto motion asks for it on every tick
    _route = ModalRoute.of(context);
    // `ModalRoute.of` depends on the route's `_ModalScopeStatus`, which is
    // rebuilt when this route becomes (non-)current, so this is the moment a
    // sheet or the viewer closed. Resume a motion that paused itself right away
    // instead of waiting for the paused-state timer, which stays as the
    // fallback (it also covers the app coming back to the foreground, which
    // changes no inherited widget). Only when it is paused: restarting the
    // schedulers on every dependency change would keep postponing the flip.
    if (_autoMotionResumeTimer != null && _shouldRunAutoMotion()) {
      _cancelAutoMotionResumeTimer();
      _resumeAutoMotion();
    }
  }

  @override
  void dispose() {
    _desktopScope?.detach();
    // the page is going away: stop downloading/generating the thumbnails of
    // this folder
    final leaving = _media.value.map((e) => e.uri).toList();
    abandonCloudImages(leaving);
    // the next folder's prefetch is neither visible nor useful any more
    _endPrefetch();
    // no grace period on disposal: there is no accidental tap to protect
    _abandonTimer?.cancel();
    _abandonTimer = null;
    abandonCloudVideoThumbnails(leaving);
    // the band belongs to this page: without it every sprite would be allowed
    // to play again (or, worse, a stale band would pause them all)
    cloudSpritePlaybackBand.value = null;
    _settingsSub?.cancel();
    _aspectFlushTimer?.cancel();
    _overscrollTimer?.cancel();
    _cancelAutoMotionResumeTimer();
    _autoScrollTicker.dispose();
    _cancelMosaicPageFlipTimer();
    _magnifierTimer?.cancel();
    _magnifierHold?.cancel();
    _magnifierHold = null;
    _magnifierPosition.dispose();
    _autoScrollingNotifier.dispose();
    _autoFlippingNotifier.dispose();
    // persist the progress gathered while browsing before the page goes away
    settings.flushCloudFolderStats();
    _rememberScrollPosition();
    settings.flushCloudFolderScrolls();
    _scrollController.dispose();
    _addressScrollController.dispose();
    _state.dispose();
    _error.dispose();
    _folders.dispose();
    _media.dispose();
    _nextFolderProgress.dispose();
    _nextFolder.dispose();
    super.dispose();
  }

  void _onMosaicPointerDown(PointerDownEvent event) {
    _pointerCount++;
    _userInteracting = true;
    // a new gesture starts here: the previous magnifier's tap is over
    _suppressTap = false;
    // only a decoded image tile of the mosaic can start the magnifier: folder
    // rows, blank space, the chrome and video tiles must not enlarge it
    final imageUri = _pointerImageUri;
    _pointerImageUri = null;
    if (_selectionMode || !settings.cloudMosaicMagnifierEnabled) return;
    if (imageUri == null || !_loadedImageUris.contains(imageUri)) return;
    if (_resolvedLayout(_media.value) != 'mosaic') return;
    _magnifierPointerDownPos = event.localPosition;
    _magnifierTimer?.cancel();
    _magnifierTimer = Timer(Duration(milliseconds: settings.cloudMosaicMagnifierDelay), () {
      if (!mounted) return;
      hapticSelectionClick();
      if (_scrollController.hasClients) {
        _magnifierHold?.cancel();
        _magnifierHold = _scrollController.position.hold(() {});
      }
      _magnifierPosition.value = event.localPosition;
      // releasing the magnifier must not open the picture
      _suppressTap = true;
      setState(() {
        _magnifying = true;
      });
    });
  }

  void _onMosaicPointerMove(PointerMoveEvent event) {
    if (_magnifierPointerDownPos != null && !_magnifying) {
      final dist = (event.localPosition - _magnifierPointerDownPos!).distance;
      if (dist > 18.0) {
        _magnifierTimer?.cancel();
        _magnifierTimer = null;
        _magnifierPointerDownPos = null;
      }
    }
    if (_magnifying) {
      _magnifierPosition.value = event.localPosition;
    }
  }

  void _onMosaicPointerUp(PointerEvent event) {
    final wasMagnifying = _magnifying;
    _magnifierTimer?.cancel();
    _magnifierTimer = null;
    final isTap = _magnifierPointerDownPos != null && (event.localPosition - _magnifierPointerDownPos!).distance < 20.0;
    _magnifierPointerDownPos = null;

    if (wasMagnifying) {
      setState(() {
        _magnifying = false;
      });
    }
    _magnifierHold?.cancel();
    _magnifierHold = null;

    _pointerCount = math.max(0, _pointerCount - 1);
    if (_pointerCount == 0) {
      _overscrollLocked = false;
      _userInteracting = false;
    }

    if (isTap && _stopMosaicAutoMotionIfRunning()) {
      _justTerminatedAutoMotion = true;
      Future.delayed(const Duration(milliseconds: 200), () {
        if (mounted) _justTerminatedAutoMotion = false;
      });
    }
  }

  bool _stopMosaicAutoMotionIfRunning() {
    if (_autoScrollingNotifier.value || _autoFlippingNotifier.value) {
      _autoScrollingNotifier.value = false;
      if (_autoScrollTicker.isActive) {
        _autoScrollTicker.stop();
      }
      _autoFlippingNotifier.value = false;
      _cancelMosaicPageFlipTimer();
      _cancelAutoMotionResumeTimer();
      return true;
    }
    return false;
  }

  // Whether the auto motion may move the page at this moment. A bottom sheet is
  // a non-opaque `PopupRoute`, so the `Ticker` keeps ticking under it, and the
  // flip timer even survived the full-screen viewer. Both used to switch
  // folders *behind* whatever the user was looking at (and, through the view
  // options sheet, wrote the new folder's settings to the old folder).
  //
  // Cheap on purpose: it is called from every tick.
  bool _shouldRunAutoMotion() {
    if (!mounted) return false;
    // a plain field read
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return false;
    final route = _route;
    return route == null || route.isCurrent;
  }

  // Stops the motion without forgetting that the user asked for it, and
  // re-checks until the page is in front again. Only a 500 ms timer runs while
  // paused, and only until the motion is resumed.
  void _pauseAutoMotion() {
    if (_autoScrollTicker.isActive) _autoScrollTicker.stop();
    _cancelMosaicPageFlipTimer();
    if (!_autoScrollingNotifier.value && !_autoFlippingNotifier.value) {
      _cancelAutoMotionResumeTimer();
      return;
    }
    _autoMotionResumeTimer ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!_autoScrollingNotifier.value && !_autoFlippingNotifier.value) {
        // the user turned the motion off while it was paused
        _cancelAutoMotionResumeTimer();
        return;
      }
      if (!_shouldRunAutoMotion()) return;
      _cancelAutoMotionResumeTimer();
      _resumeAutoMotion();
    });
  }

  void _cancelAutoMotionResumeTimer() {
    _autoMotionResumeTimer?.cancel();
    _autoMotionResumeTimer = null;
  }

  // starts the auto scroll, unless the page is not the one in front: the mode
  // stays on, and `_resumeAutoMotion` picks it up when the page returns
  void _startAutoScrollTicker() {
    _lastAutoScrollTick = Duration.zero;
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    if (!_autoScrollTicker.isActive) {
      _autoScrollTicker.start();
    }
  }

  void _onMosaicAutoScrollTick(Duration elapsed) {
    if (!_autoScrollingNotifier.value || !_scrollController.hasClients) return;
    // a ticker keeps ticking under a sheet and in the background: pause instead
    // of scrolling a page nobody is looking at
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    if (_userInteracting) {
      _lastAutoScrollTick = elapsed;
      return;
    }
    if (_lastAutoScrollTick == Duration.zero) {
      _lastAutoScrollTick = elapsed;
      return;
    }
    final dt = (elapsed - _lastAutoScrollTick).inMicroseconds / 1000000.0;
    _lastAutoScrollTick = elapsed;
    if (dt <= 0 || dt > 0.1) return;
    final speed = settings.cloudMosaicAutoScrollSpeed * 60.0;
    final max = _scrollController.position.maxScrollExtent;
    final current = _scrollController.offset;
    if (current >= max - 0.5) {
      unawaited(_onMosaicReachedEnd());
      return;
    }
    // still far from the end: no prefetch needed yet
    if (max - current < _scrollController.position.viewportDimension * 1.5) {
      unawaited(_prefetchNextFolder());
    }
    final next = (current + speed * dt).clamp(0.0, max);
    _scrollController.jumpTo(next);
  }

  void _toggleMosaicAutoScroll() {
    if (_autoFlippingNotifier.value) {
      _autoFlippingNotifier.value = false;
      _cancelMosaicPageFlipTimer();
    }
    final next = !_autoScrollingNotifier.value;
    _autoScrollingNotifier.value = next;
    if (next) {
      _startAutoScrollTicker();
      final speedLabel = cloudFormatFactor(settings.cloudMosaicAutoScrollSpeed);
      showFeedback(context, FeedbackType.info, '${context.l10n.cloudViewerAutoScroll} ($speedLabel)');
    } else {
      if (_autoScrollTicker.isActive) {
        _autoScrollTicker.stop();
      }
      _cancelAutoMotionResumeTimer();
    }
  }

  void _toggleMosaicAutoPageFlip() {
    if (_autoScrollingNotifier.value) {
      _autoScrollingNotifier.value = false;
      if (_autoScrollTicker.isActive) {
        _autoScrollTicker.stop();
      }
    }
    final next = !_autoFlippingNotifier.value;
    _autoFlippingNotifier.value = next;
    if (next) {
      _scheduleNextMosaicPageFlip();
      final secStr = cloudFormatInterval(settings.cloudMosaicAutoPageFlipInterval);
      final distPercent = (settings.cloudMosaicAutoPageFlipDistance * 100).round();
      showFeedback(context, FeedbackType.info, '${context.l10n.cloudViewerAutoPageFlip} ($secStr / $distPercent%)');
    } else {
      _cancelMosaicPageFlipTimer();
      _cancelAutoMotionResumeTimer();
    }
  }

  void _scheduleNextMosaicPageFlip() {
    _cancelMosaicPageFlipTimer();
    if (!mounted || !_autoFlippingNotifier.value) return;
    // a timer fires whether or not the page is in front, so the check belongs
    // here as well as at the top of `_doMosaicPageFlip`
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    final intervalMs = (settings.cloudMosaicAutoPageFlipInterval * 1000).round();
    _mosaicFlipTimer = Timer(Duration(milliseconds: math.max(300, intervalMs)), _doMosaicPageFlip);
  }

  void _cancelMosaicPageFlipTimer() {
    _mosaicFlipTimer?.cancel();
    _mosaicFlipTimer = null;
  }

  void _doMosaicPageFlip() {
    if (!mounted || !_autoFlippingNotifier.value) return;
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    if (_userInteracting) {
      _mosaicFlipTimer = Timer(const Duration(milliseconds: 400), _doMosaicPageFlip);
      return;
    }
    if (!_scrollController.hasClients) {
      _scheduleNextMosaicPageFlip();
      return;
    }
    final max = _scrollController.position.maxScrollExtent;
    final current = _scrollController.offset;
    if (current >= max - 1.0) {
      unawaited(_onMosaicReachedEnd());
      return;
    }
    final isVertical = settings.cloudMosaicScrollDirection == 'vertical';
    final viewportDimension = isVertical ? MediaQuery.sizeOf(context).height : MediaQuery.sizeOf(context).width;
    final delta = viewportDimension * settings.cloudMosaicAutoPageFlipDistance;
    // the flip animation does not produce scroll ticks, so the next folder has
    // to be prefetched from here while the end is still a screen away
    if (max - current < viewportDimension * 1.5) {
      unawaited(_prefetchNextFolder());
    }
    final target = (current + delta).clamp(0.0, max);
    if ((target - current).abs() < 1.0) {
      unawaited(_onMosaicReachedEnd());
      return;
    }
    _scrollController
        .animateTo(
          target,
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeInOutCubic,
        )
        .then((_) {
          _scheduleNextMosaicPageFlip();
        })
        .catchError((_) {
          _scheduleNextMosaicPageFlip();
        });
  }

  // Retries the switch shortly instead of dropping the flip chain. The guard
  // window (700 ms) is longer than the minimum flip interval (300 ms), so the
  // first flip of a freshly shown folder always landed inside the guard and the
  // whole run stopped there - while the auto scroll, being a ticker, healed
  // itself. Only the flip timer needs this: the ticker calls back on its next
  // frame anyway.
  void _scheduleMosaicEndRetry() {
    if (!mounted || !_autoFlippingNotifier.value) return;
    _cancelMosaicPageFlipTimer();
    final remaining = _endGuardUntil.difference(DateTime.now()).inMilliseconds;
    final guardMs = remaining < 0 ? 0 : (remaining > 400 ? 400 : remaining);
    final intervalMs = (settings.cloudMosaicAutoPageFlipInterval * 1000).round();
    _mosaicFlipTimer = Timer(Duration(milliseconds: guardMs + math.max(300, intervalMs)), _doMosaicPageFlip);
  }

  Future<void> _onMosaicReachedEnd() async {
    if (_advancingToNextFolder) return;
    // never switch the folder behind a sheet, the viewer, or while the app is
    // in the background; the motion is paused instead and resumed later
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    if (DateTime.now().isBefore(_endGuardUntil)) {
      _scheduleMosaicEndRetry();
      return;
    }
    _advancingToNextFolder = true;
    try {
      final next = _nextFolderInParent();
      if (next == null) {
        _autoScrollingNotifier.value = false;
        _autoFlippingNotifier.value = false;
        _cancelMosaicPageFlipTimer();
        return;
      }
      // the scroll is already at the end: wait (briefly) for the prefetch
      // rather than switching to a folder whose listing is still unknown
      if (!_folderSnapshots.containsKey(_asFolderUrl(next.url))) {
        await _prefetchNextFolder().timeout(const Duration(seconds: 10), onTimeout: () {});
      }
      if (!mounted) return;
      _navigateTo(next.url, lateral: true, keepAutoMotion: true);
    } finally {
      _advancingToNextFolder = false;
    }
  }

  void _onScroll() {
    // near the end of a mosaic, fetch the parent listing so the over-scroll
    // gesture can name the next folder. Done here (not when the folder opens)
    // so it cannot delay browsing or the next folder's listing.
    if (_scrollController.hasClients) {
      final position = _scrollController.position;
      if (position.extentAfter < position.viewportDimension * 1.5) {
        _primeSiblings();
        // the auto motion is heading for the end: have the next folder ready
        if (_autoScrollingNotifier.value || _autoFlippingNotifier.value) {
          unawaited(_prefetchNextFolder());
        }
      }
      // save the position while scrolling (at most once a second), so it is
      // not lost if the app is killed instead of navigating away
      final now = DateTime.now();
      if (now.difference(_lastScrollPersist) >= const Duration(seconds: 1)) {
        _lastScrollPersist = now;
        settings.setCloudFolderScroll(_currentUrl, position.pixels);
      }
      _updateSpritePlaybackBand();
    }

    if (!settings.cloudImmersive) {
      if (_immersive) setState(() => _immersive = false);
      return;
    }
    // only the horizontal mosaic collapses its fixed bar: the vertical layouts
    // use a floating SliverAppBar, which hides itself and does not need the
    // extra whole-page rebuild on every direction change
    if (_resolvedLayout(_media.value) != 'mosaic' || settings.cloudMosaicScrollDirection != 'horizontal') {
      if (_immersive) setState(() => _immersive = false);
      return;
    }
    if (!_scrollController.hasClients) return;

    final pixels = _scrollController.position.pixels;
    final delta = pixels - _lastScrollPixels;
    _lastScrollPixels = pixels;
    // scrolling up reveals the app bar, scrolling down hides it
    final shouldBeImmersive = delta > 0 ? (_immersive || pixels > 24) : false;
    if (shouldBeImmersive != _immersive) {
      setState(() => _immersive = shouldBeImmersive);
    }
  }

  // Publishes the screen band in which sprite animations play. The band is
  // centred on the visible list and its thickness is the user's percentage;
  // at the start/end of the list it stretches to the list edge (up to the
  // centre), because the first/last rows can never move near the centre.
  // `null` means no restriction (100%).
  int? _spriteBandSignature;

  void _updateSpritePlaybackBand() {
    if (!mounted) return;
    final zone = settings.cloudSpritePlaybackZone;
    void publish(Rect? band) {
      if (cloudSpritePlaybackBand.value != band) cloudSpritePlaybackBand.value = band;
    }

    if (zone >= 100 || !settings.cloudSpriteAnimationEnabled) {
      publish(null);
      return;
    }
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final renderObject = position.context.storageContext.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.attached || !renderObject.hasSize) return;
    final viewport = renderObject.localToGlobal(Offset.zero) & renderObject.size;
    final horizontal = _resolvedLayout(_media.value) == 'mosaic' && settings.cloudMosaicScrollDirection == 'horizontal';
    final thickness = (horizontal ? viewport.width : viewport.height) * zone / 100;
    final center = horizontal ? viewport.center.dx : viewport.center.dy;
    var start = center - thickness / 2;
    var end = center + thickness / 2;
    if (position.pixels <= 0.5) {
      start = horizontal ? viewport.left : viewport.top;
    }
    if (position.extentAfter <= 0.5) {
      end = horizontal ? viewport.right : viewport.bottom;
    }
    publish(
      horizontal ? Rect.fromLTRB(start, viewport.top, end, viewport.bottom) : Rect.fromLTRB(viewport.left, start, viewport.right, end),
    );
  }

  String get _folderName {
    final crumbs = _breadcrumbs(_currentUrl);
    return crumbs.isNotEmpty ? crumbs.last.$1 : context.l10n.webdavRoot;
  }

  List<String> _ancestorsFor(String url) {
    final base = _baseUrl;
    if (url == base || !url.startsWith(base)) return [];
    final segments = url.substring(base.length).split('/').where((s) => s.isNotEmpty).toList();
    final ancestors = <String>[base];
    var acc = base;
    for (var i = 0; i < segments.length - 1; i++) {
      acc = '$acc${segments[i]}/';
      ancestors.add(acc);
    }
    return ancestors;
  }

  List<(String, String)> _breadcrumbs(String url) {
    final base = _baseUrl;
    final crumbs = <(String, String)>[];
    if (url.startsWith(base)) {
      final segments = url.substring(base.length).split('/').where((s) => s.isNotEmpty).toList();
      var acc = base;
      for (var i = 0; i < segments.length; i++) {
        acc = '$acc${segments[i]}/';
        crumbs.add((decodeCloudSegment(segments[i]), i == segments.length - 1 ? url : acc));
      }
    }
    return crumbs;
  }

  // deepest folder reached on this branch. The trail keeps the entries the user
  // went back from, so the address bar can offer them without re-listing.
  String get _deepestTrailUrl {
    var deepest = _currentUrl;
    for (var i = _trailIndex + 1; i < _trail.length; i++) {
      final url = _trail[i];
      if (url != _currentUrl && url.startsWith(_currentUrl) && url.length > deepest.length) {
        deepest = url;
      }
    }
    return deepest;
  }

  static String _trimFolderUrl(String url) => url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  // collection URLs from a server may or may not end with a slash; keep ours
  // canonical so cache keys and progress entries always match. This is
  // `CloudSettings.cloudFolderKey`, which the settings store uses for the same
  // purpose, so a snapshot key and a stored progress key cannot drift apart.
  //
  // Every `_folderSnapshots`/`_folderLists` write *and* read goes through it:
  // the prefetch used to store a raw WebDAV href (`x`) while the readers asked
  // for `x/`, which cost a listing and lost the warm cache, and a folder
  // deletion could miss its own snapshot (so `_snapshotEntryCount` only grew).
  static String _asFolderUrl(String url) => CloudSettings.cloudFolderKey(url);

  static bool _sameFolder(String a, String b) => _trimFolderUrl(a) == _trimFolderUrl(b);

  String? _parentOf(String url) {
    final current = _trimFolderUrl(url);
    final base = _trimFolderUrl(_baseUrl);
    if (current == base || !current.startsWith(base)) return null;
    final last = current.lastIndexOf('/');
    if (last < 0) return null;
    final parent = current.substring(0, last + 1);
    return parent.length > base.length ? parent : null;
  }

  // persisted per folder, so the position survives leaving the browser and
  // restarting the app
  void _rememberScrollPosition() {
    if (_scrollController.hasClients) {
      settings.setCloudFolderScroll(_currentUrl, _scrollController.offset);
    }
  }

  // Hands the folder's saved offset to a fresh scroll controller, and bumps the
  // generation so the next build recreates the scroll position at that offset.
  // Jumping after the first frame instead showed the folder at the top and then
  // snapped to the position, which the user found jarring.
  void _bindScrollController(String url) {
    if (_scrollBoundUrl == url) return;
    _scrollBoundUrl = url;
    final target = _startAtTop ? 0.0 : (settings.cloudFolderScroll(url) ?? 0);
    final previous = _scrollController;
    previous.removeListener(_onScroll);
    _scrollController = ScrollController(initialScrollOffset: target <= 0 ? 0 : target);
    _scrollController.addListener(_onScroll);
    _scrollGeneration++;
    _lastScrollPixels = target <= 0 ? 0 : target;
    // the frame that follows rebuilds the scroll view with the new key, which
    // detaches and disposes the previous position: the old controller can go
    // once that happened
    WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    // make sure the new key is taken into account even if the content itself
    // happens to be unchanged
    if (mounted) setState(() {});
  }

  // the saved offset is already applied when the position is created, so this
  // only covers the case where the layout settled somewhere else (e.g. a very
  // rough extent estimate on the first pass)
  void _verifyScrollOffset(String url) {
    final target = settings.cloudFolderScroll(url) ?? 0;
    if (target <= 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || url != _currentUrl || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      // the content is shorter than remembered: stay where the layout put us
      if (target > position.maxScrollExtent) return;
      if ((position.pixels - target).abs() > 0.5) {
        _scrollController.jumpTo(target);
        _lastScrollPixels = target;
      }
    });
  }

  // `lateral` marks a move to a sibling folder (the over-scroll gesture): it is
  // not a level deeper, so going back returns to the folder list instead of the
  // sibling that happened to be shown before.
  // `keepAutoMotion` is only set by the auto motion itself: the next folder is
  // then browsed with the same mode, from its top, instead of stopping.
  void _navigateTo(String rawUrl, {bool lateral = false, bool keepAutoMotion = false}) {
    final url = _asFolderUrl(rawUrl);
    if (_sameFolder(url, _currentUrl)) return;
    // a folder change ends a batch selection: otherwise entries selected in
    // the previous folder would stay selected and could be deleted from here
    _clearSelection();
    if (keepAutoMotion) {
      _startAtTop = true;
      _lastAutoScrollTick = Duration.zero;
    } else {
      _autoScrollingNotifier.value = false;
      if (_autoScrollTicker.isActive) _autoScrollTicker.stop();
      _cancelMosaicPageFlipTimer();
      _autoFlippingNotifier.value = false;
    }
    // stop the transfers and extractions of the folder being left: they would
    // otherwise compete with the listing of the folder being opened
    final leaving = _media.value.map((e) => e.uri).toList();
    abandonCloudImages(leaving);
    // ... and the prefetch of the folder we were heading to, unless that is the
    // folder being opened (its tiles share those downloads from now on)
    _endPrefetch(keepFolder: url);
    _abandonThumbnailsSoon(leaving);
    _rememberScrollPosition();
    _resetOverscroll();
    final existing = lateral ? -1 : _trail.indexWhere((v) => _sameFolder(v, url));
    if (existing >= 0) {
      // already visited: reuse the cached listing instead of fetching it again
      _trailIndex = existing;
    } else if (lateral) {
      // replace the current stop instead of stacking on it
      _trail = [..._trail.take(_trailIndex), url];
      _trailIndex = _trail.length - 1;
    } else {
      // a genuinely new path: drop the forward entries and fetch once
      _trail = [..._trail.take(_trailIndex + 1), url];
      _trailIndex = _trail.length - 1;
    }
    // the manual sprite frame belongs to the folder being left
    cloudSpriteManualStep.value = 0;
    // progress is recorded once the listing succeeds, never before the request
    setState(() {
      _currentUrl = url;
      _immersive = false;
      _desktopFocusedUri = null;
    });
    _showFolder(url);
  }

  // moves back through the trail without dropping its forward entries, so the
  // address bar can still show (and return to) the folder we came from
  void _goBack() {
    if (_trailIndex <= 0) return;
    // going up also ends a batch selection, see `_navigateTo`
    _clearSelection();
    _rememberScrollPosition();
    final leaving = _media.value.map((e) => e.uri).toList();
    abandonCloudImages(leaving);
    _endPrefetch(keepFolder: _trail[_trailIndex - 1]);
    _abandonThumbnailsSoon(leaving);
    _resetOverscroll();
    _trailIndex--;
    cloudSpriteManualStep.value = 0;
    setState(() {
      _currentUrl = _trail[_trailIndex];
      _immersive = false;
      _desktopFocusedUri = null;
    });
    _showFolder(_currentUrl);
  }

  void _showFolder(String url) {
    final snapshot = _folderSnapshots[_asFolderUrl(url)];
    if (snapshot == null) {
      _fetch();
      return;
    }
    _bindScrollController(url);
    _state.value = _LoadState.ready;
    _folders.value = snapshot.folders;
    _media.value = snapshot.media;
    // restore the sprite availability remembered earlier in the session, then
    // refresh it from the mirror listing: a cached listing never goes through
    // `_fetch`, which used to leave this folder's animations unplayable until
    // a pull-to-refresh cleared it
    final known = <String>{
      for (final entry in snapshot.media)
        if (_knownSpriteUris.contains(entry.uri)) entry.uri,
    };
    // a remembered set answers this folder already; otherwise the filter stays
    // inactive until `_applyFolderCache` reads the mirror listing
    _spriteIndexUrl = known.isEmpty ? null : url;
    if (known.length != _spriteUris.length || !known.containsAll(_spriteUris)) {
      setState(() => _spriteUris = known);
    } else {
      _spriteUris = known;
    }
    unawaited(_applyFolderCache(url, snapshot.media));
    // re-insert so a folder that is revisited often is not the first evicted
    _rememberSnapshot(url, snapshot);
    // a cached folder never goes through `_fetch`, which is where the backend
    // warm-up lived: without this, the very first video opened in a re-visited
    // folder paid MediaKit's start-up on the tap
    if (snapshot.media.any((e) => e.isVideo)) _warmUpVideoBackend();
    if (!_startAtTop) _verifyScrollOffset(url);
    _startAtTop = false;
    _revealCurrentCrumb();
    _recordListing(url, snapshot);
    _endGuardUntil = DateTime.now().add(const Duration(milliseconds: 700));
    _resumeAutoMotion();
  }

  // keep the current segment visible even when the bar still shows the deeper
  // folders we went back from
  void _revealCurrentCrumb() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final crumbContext = _currentCrumbKey.currentContext;
      final viewportContext = _addressViewportKey.currentContext;
      if (crumbContext == null || viewportContext == null || !_addressScrollController.hasClients) return;
      final crumbBox = crumbContext.findRenderObject() as RenderBox?;
      final viewportBox = viewportContext.findRenderObject() as RenderBox?;
      if (crumbBox == null || viewportBox == null || !crumbBox.hasSize || !viewportBox.hasSize) return;
      // centre the current segment without touching the vertical scroll view
      final offset = crumbBox.localToGlobal(Offset.zero, ancestor: viewportBox).dx;
      final target = _addressScrollController.offset + offset - (viewportBox.size.width - crumbBox.size.width) / 2;
      _addressScrollController.jumpTo(target.clamp(0.0, _addressScrollController.position.maxScrollExtent));
    });
  }

  // in mosaic the layout depends on knowing the folder contents; keep the
  // sibling list around so the over-scroll gesture can name the next folder
  // returns the in-flight request, so a caller that needs the sibling list
  // (the prefetch) can wait for it instead of polling
  Future<void>? _primeSiblings() {
    // cheapest checks first: this runs on every scroll tick near the bottom
    if (_state.value != _LoadState.ready) return null;
    final parent = _parentOf(_currentUrl);
    if (parent == null || _folderLists.containsKey(_asFolderUrl(parent))) return null;
    // only the mosaic layout uses the gesture, and only once its own listing
    // has arrived: do not compete with the request we are waiting for
    if (_resolvedLayout(_media.value) != 'mosaic') return null;
    if (!_primingParents.add(parent)) return null;
    final retryAfter = _siblingRetryAfter[parent];
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) {
      _primingParents.remove(parent);
      return null;
    }
    final future = _fetchSiblings(parent);
    // remembered so an over-scroll that was swallowed while this request was in
    // flight can be replayed when it lands
    _siblingPrime = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_siblingPrime, future)) _siblingPrime = null;
      }),
    );
    unawaited(future);
    return future;
  }

  // The viewer offers the next album/folder, which needs the parent listing.
  // `_primeSiblings` is mosaic-only (scroll hint), so a deep link or a grid
  // layout never primes it.
  void _primeSiblingsForViewer() {
    final parent = _parentOf(_currentUrl);
    if (parent == null || _folderLists.containsKey(_asFolderUrl(parent))) return;
    final retryAfter = _siblingRetryAfter[parent];
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) return;
    if (!_primingParents.add(parent)) return;
    unawaited(_fetchSiblings(parent));
  }

  void _rememberFolderList(String parent, List<CloudResource> folders) {
    final key = _asFolderUrl(parent);
    _folderLists.remove(key);
    _folderLists[key] = folders;
    while (_folderLists.length > _maxFolderLists) {
      _folderLists.remove(_folderLists.keys.first);
    }
  }

  void _rememberSnapshot(String url, _FolderSnapshot snapshot) {
    // normalised on the way in, like every read: see `_asFolderUrl`
    final key = _asFolderUrl(url);
    final previous = _folderSnapshots.remove(key);
    if (previous != null) {
      _snapshotEntryCount -= previous.folders.length + previous.media.length;
    }
    _folderSnapshots[key] = snapshot;
    _snapshotEntryCount += snapshot.folders.length + snapshot.media.length;
    while (_folderSnapshots.length > _maxFolderSnapshots || (_snapshotEntryCount > _maxSnapshotEntries && _folderSnapshots.length > 1)) {
      final firstKey = _folderSnapshots.keys.first;
      final removed = _folderSnapshots.remove(firstKey);
      if (removed != null) {
        _snapshotEntryCount -= removed.folders.length + removed.media.length;
        _forgetSnapshotKeys(removed);
      }
    }
    _rememberFolderList(key, snapshot.folders);
  }

  static void _forgetSnapshotKeys(_FolderSnapshot snapshot) {
    for (final entry in snapshot.media) {
      EntryCache.forget(entry.uri);
    }
  }

  Future<void> _fetchSiblings(String parent) async {
    try {
      final client = cloudRegistry.clientForServer(widget.server);
      if (client == null) return;
      final resources = await client.list(parent);
      if (!mounted) return;
      _rememberFolderList(parent, resources.where((r) => r.isCollection).toList());
      _siblingRetryAfter.remove(parent);
    } catch (_) {
      // best effort: without the parent listing over-scroll navigation is
      // simply unavailable for this folder. Do not retry on every scroll tick.
      _siblingRetryAfter[parent] = DateTime.now().add(const Duration(seconds: 30));
      if (_siblingRetryAfter.length > 200) _siblingRetryAfter.remove(_siblingRetryAfter.keys.first);
    } finally {
      _primingParents.remove(parent);
    }
  }

  CloudResource? _nextFolderInParent([String? url]) {
    final targetUrl = url ?? _currentUrl;
    final parent = _parentOf(targetUrl);
    if (parent == null) return null;
    final folders = _folderLists[_asFolderUrl(parent)];
    if (folders == null || folders.length < 2) return null;
    final sorted = _sortedSiblingsFor(folders, descending: settings.cloudSort == 'nameDesc');
    final index = sorted.indexWhere((f) => _sameFolder(f.url, targetUrl));
    if (index < 0) return null;
    // completed folders are skipped when the user chose to hide them
    final hideCompleted = settings.cloudHideCompletedFolders;
    for (var i = index + 1; i < sorted.length; i++) {
      final folder = sorted[i];
      if (hideCompleted && settings.cloudFolderProgressComplete(folder.url)) continue;
      return folder;
    }
    return null;
  }

  List<CloudResource> _sortedSiblingsFor(List<CloudResource> folders, {required bool descending}) {
    if (identical(_siblingSortSource, folders) && _siblingSortDescending == descending) return _siblingSortCache;
    _siblingSortSource = folders;
    _siblingSortDescending = descending;
    _siblingSortCache = sortCloudResourcesByName(folders, descending: descending);
    return _siblingSortCache;
  }

  Future<List<PurerEntry>> _loadFolderImages(String url) async {
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return [];
    try {
      final resources = await client.list(url);
      final media = <PurerEntry>[];
      var index = 0;
      for (final resource in resources.where((r) => !r.isCollection)) {
        final mime = _mimeForResource(resource);
        if (!MimeTypes.isImage(mime)) continue;
        media.add(cloudEntryFromResource(resource, mimeType: mime, id: -1 - index));
        index++;
      }
      return _sortEntries(media, settings.cloudSort);
    } catch (_) {
      return [];
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    // the playback band is already refreshed by the controller listener
    // (`_onScroll`); doing it here too ran the same layout work twice per tick
    if (notification is ScrollEndNotification) {
      _overscrollLocked = false;
    }
    if (notification is UserScrollNotification && notification.direction == ScrollDirection.idle) {
      _overscrollLocked = false;
    }
    final mosaicDir = (settings.cloudMosaicScrollDirection == 'horizontal') ? Axis.horizontal : Axis.vertical;
    if (notification is OverscrollNotification && notification.metrics.axis == mosaicDir) {
      if (_overscrollLocked) return false;
      if (_resolvedLayout(_media.value) != 'mosaic') return false;
      // a folder of subfolders (or of videos only) is not a picture stream:
      // there is nothing to swipe through, so the gesture must not switch to
      // the next folder
      if (!_media.value.any((e) => e.isImage)) return false;
      if (notification.metrics.extentAfter > 0 || notification.overscroll <= 0) return false;
      if (_nextFolderInParent() == null) {
        // The parent listing is not known yet. Fetch it *and* remember how far
        // the user pulled: the first pull used to be swallowed (the request
        // only started, the hint never showed), so the gesture had to be
        // repeated. `_retrySwallowedOverscroll` replays it when the listing
        // lands, as long as the finger is still down.
        _swallowedOverscroll += notification.overscroll;
        _retrySwallowedOverscroll();
        return false;
      }
      _accumulateOverscroll(notification.overscroll, axis: mosaicDir);
      return false;
    }
    if (notification is ScrollUpdateNotification && notification.metrics.extentAfter > 0) {
      // only touch the notifiers when a hint is actually showing
      if (_overscroll != 0 || _nextFolder.value != null) {
        _resetOverscroll();
      }
    }
    return false;
  }

  // Accumulates the over-scroll towards the next sibling and switches to it
  // once the pull passes a third of the screen.
  void _accumulateOverscroll(double overscroll, {required Axis axis}) {
    final next = _nextFolderInParent();
    if (next == null) return;
    _nextFolder.value = next;
    _overscrollThreshold = (axis == Axis.vertical ? MediaQuery.sizeOf(context).height : MediaQuery.sizeOf(context).width) / 3;
    _overscroll += overscroll;
    _nextFolderProgress.value = (_overscroll / _overscrollThreshold).clamp(0.0, 1.0);
    _overscrollTimer?.cancel();
    _overscrollTimer = Timer(const Duration(milliseconds: 700), _resetOverscroll);
    if (_overscroll >= _overscrollThreshold) {
      _resetOverscroll();
      // the switch is handled: the rest of this drag must not trigger it again
      _overscrollLocked = true;
      hapticMediumImpact();
      _navigateTo(next.url, lateral: true);
    }
  }

  // Replays the over-scroll that was swallowed while the parent listing was
  // still unknown. Only while the user is still over-scrolling at the end of
  // the list: a gesture that is already over is simply dropped (no hint for a
  // pull that ended, and no toast). One replay per pull, and the replay goes
  // through `_accumulateOverscroll`, which locks the drag once it switches.
  void _retrySwallowedOverscroll() {
    if (_siblingReplayPending) return;
    final priming = _primeSiblings() ?? _siblingPrime;
    if (priming == null) return;
    _siblingReplayPending = true;
    unawaited(
      priming.whenComplete(() {
        _siblingReplayPending = false;
        if (!mounted) return;
        final swallowed = _swallowedOverscroll;
        _swallowedOverscroll = 0;
        // the finger was lifted, or the hint was already used for this drag
        if (swallowed <= 0 || _pointerCount == 0 || _overscrollLocked) return;
        if (!_scrollController.hasClients) return;
        if (_scrollController.position.extentAfter > .5) return;
        final axis = settings.cloudMosaicScrollDirection == 'horizontal' ? Axis.horizontal : Axis.vertical;
        _accumulateOverscroll(swallowed, axis: axis);
      }),
    );
  }

  void _resetOverscroll() {
    _overscrollTimer?.cancel();
    _overscrollTimer = null;
    _overscroll = 0;
    _swallowedOverscroll = 0;
    _nextFolderProgress.value = 0;
    _nextFolder.value = null;
  }

  _FolderSnapshot _snapshotFrom(List<CloudResource> resources, {Map<String, PurerEntry> previous = const {}}) {
    final folders = resources.where((r) => r.isCollection).toList();
    final media = <PurerEntry>[];
    var index = 0;
    for (final resource in resources.where((r) => !r.isCollection)) {
      final mime = _mimeForResource(resource);
      if (!MimeTypes.isImage(mime) && !MimeTypes.isVideo(mime)) continue;
      media.add(previous[resource.url] ?? cloudEntryFromResource(resource, mimeType: mime, id: -1 - index));
      index++;
    }
    return _FolderSnapshot(folders, media);
  }

  // folders opened from a cached listing never go through `_fetch`, so their
  // progress bookkeeping happens here too
  void _recordListing(String url, _FolderSnapshot snapshot) {
    final imageCount = snapshot.media.where((e) => e.isImage).length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      settings.recordCloudFolder(url, imageCount: imageCount, folderCount: snapshot.folders.length);
      settings.markCloudFolderVisited(url);
    });
  }

  // auto motion keeps running after a lateral switch: restart its scheduler
  // on the new folder, which is shown from its top
  void _resumeAutoMotion() {
    if (!_autoScrollingNotifier.value && !_autoFlippingNotifier.value) return;
    // the page may still be behind a sheet or in the background: keep the mode
    // on, but do not move anything until it is back in front
    if (!_shouldRunAutoMotion()) {
      _pauseAutoMotion();
      return;
    }
    _cancelAutoMotionResumeTimer();
    _lastAutoScrollTick = Duration.zero;
    if (_autoScrollingNotifier.value && !_autoScrollTicker.isActive) {
      _autoScrollTicker.start();
    }
    if (_autoFlippingNotifier.value) {
      _scheduleNextMosaicPageFlip();
    }
  }

  // Lists the sibling the auto motion is heading to, plus the payload of its
  // first screen, before the scroll actually reaches the end. Without it the
  // switch waits for a listing and shows a screen of blurry placeholders.
  Future<void> _prefetchNextFolder() async {
    if (_state.value != _LoadState.ready) return;
    var next = _nextFolderInParent();
    if (next == null) {
      // the parent listing may still be on its way
      final priming = _primeSiblings();
      if (priming != null) await priming;
      if (!mounted) return;
      next = _nextFolderInParent();
    }
    if (next == null) return;
    final url = _asFolderUrl(next.url);
    if (_folderSnapshots.containsKey(url)) return;
    final inFlight = _prefetchFutures[url];
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final future = _prefetchFolder(url);
    _prefetchFutures[url] = future;
    try {
      await future;
    } finally {
      // the request handles its own errors, so the returned future is inert
      _prefetchFutures.remove(url)?.ignore();
    }
  }

  Future<void> _prefetchFolder(String url) async {
    try {
      final client = cloudRegistry.clientForServer(widget.server);
      if (client == null) return;
      final resources = await client.list(url);
      if (!mounted) return;
      final snapshot = _snapshotFrom(resources);
      // the listing is useful whatever happens (it is the folder's listing), so
      // it is kept; the warming below is not, if the user has moved on to a
      // folder whose next sibling is a different one by now
      _rememberSnapshot(url, snapshot);
      if (!_sameFolder(_nextFolderInParent()?.url ?? '', url)) return;
      unawaited(_prefetchFirstScreen(url, snapshot.media));
    } catch (_) {
      // best effort: the switch falls back to a normal listing
    }
  }

  // Ends the next-folder prefetch: the loop stops, and the transfers it started
  // are dropped so they stop competing with the folder actually on screen.
  // `keepFolder` is the folder being opened: if that is the prefetched one, its
  // tiles share those downloads now and aborting them would fail what the user
  // is looking at.
  void _endPrefetch({String? keepFolder}) {
    _prefetchRun++;
    final prefetchUrl = _prefetchUrl;
    final uris = _prefetchUris.toList();
    _prefetchUris.clear();
    _prefetchUrl = null;
    if (uris.isEmpty) return;
    if (keepFolder != null && prefetchUrl != null && _sameFolder(keepFolder, prefetchUrl)) return;
    abandonCloudImages(uris);
  }

  // a run is over once the page is gone, a newer run started, or the user left
  // the folder it was started from
  bool _prefetchAlive(int run, String origin) => mounted && run == _prefetchRun && _currentUrl == origin;

  // warms the disk cache for the first screen of the next folder, so its tiles
  // decode from local bytes instead of waiting on the server
  Future<void> _prefetchFirstScreen(String folderUrl, List<PurerEntry> media) async {
    // thumbnails are turned off: the next folder's tiles download nothing, so
    // warming the cache would spend traffic for pictures never shown
    if (!settings.cloudShowThumbnails) return;
    // only one sibling is ever the next one: this run replaces the previous,
    // whose transfers are dropped here
    _endPrefetch();
    final run = _prefetchRun;
    final origin = _currentUrl;
    _prefetchUrl = _asFolderUrl(folderUrl);
    final count = (settings.cloudColumns.round() * 2).clamp(3, 24);
    final images = media.where((e) => e.isImage);
    var requested = 0;
    for (final entry in images.take(count)) {
      // checked before *every* download, not just at the top of the loop: a
      // folder the user left must stop at once instead of after the file that
      // is already in flight
      if (!_prefetchAlive(run, origin)) return;
      if (!entry.isDecodingSupported) continue;
      if (_loadedImageUris.contains(entry.uri)) continue;
      // the budget is spent: the rest of the screen downloads on demand
      if (requested >= _prefetchBudgetBytes) break;
      final declared = entry.sizeBytes;
      // a file whose declared size would blow the budget ends the run: warming
      // the cache must never cost tens of megabytes for a folder the user may
      // not even reach
      if (declared != null && declared > 0 && requested + declared > _prefetchBudgetBytes) break;
      if (declared != null && declared > 0) requested += declared;
      _prefetchUris.add(entry.uri);
      try {
        final bytes = await servicePolicy.call(
          () async {
            // the queue can hold this call for a while: re-check, or a stale
            // prefetch would download a folder nobody is heading to any more
            if (!_prefetchAlive(run, origin)) return Uint8List(0);
            return cloudImageLoader.bytesFor(entry.uri);
          },
          // the lowest priority: a prefetch yields to every thumbnail the user
          // can actually see (it used to bypass the policy and queue up to 24
          // full originals ahead of them)
          priority: ServiceCallPriority.getMetadata,
          key: 'cloud-prefetch:${entry.uri}',
        );
        // the listing's size can be missing or wrong: count what really arrived
        if (bytes.length > (declared ?? 0)) requested += bytes.length - (declared ?? 0);
      } catch (_) {
        // a file that cannot be fetched is skipped, not retried here
      }
    }
  }

  // `keepContent` is used by pull-to-refresh: the current tiles stay visible
  // (and keep their entries, so video frames are not requested again) until the
  // fresh listing replaces them
  Future<void> _fetch({bool keepContent = false}) async {
    final url = _currentUrl;
    final token = ++_fetchToken;
    if (!keepContent) {
      _state.value = _LoadState.loading;
      _folders.value = [];
      _media.value = [];
      // sprite availability belongs to the folder being left
      _spriteUris = {};
      // ... and so does the knowledge that this folder's sprite index is known:
      // the filter must stay inactive until the new mirror listing answers
      _spriteIndexUrl = null;
    }
    try {
      final client = cloudRegistry.clientForServer(widget.server);
      if (client == null) {
        throw StateError('找不到该服务');
      }
      final resources = await client.list(url);
      if (!mounted || url != _currentUrl || token != _fetchToken) return;

      final previous = keepContent ? {for (final entry in _media.value) entry.uri: entry} : const <String, PurerEntry>{};
      final snapshot = _snapshotFrom(resources, previous: previous);
      final folders = snapshot.folders;
      final media = snapshot.media;

      _rememberSnapshot(url, snapshot);
      // bind before the values, so the frame that shows the content is already
      // laid out at the saved offset (a refresh keeps the current position)
      if (!keepContent) _bindScrollController(url);
      _folders.value = folders;
      _media.value = media;
      _state.value = _LoadState.ready;
      if (media.any((e) => e.isVideo)) _warmUpVideoBackend();
      // durations learned by a previous scrape (on this or another device):
      // the mirrored cache folder is listed once instead of probing each video
      unawaited(_applyFolderCache(url, media));

      if (!keepContent && !_startAtTop) {
        _verifyScrollOffset(url);
      }
      _startAtTop = false;
      _revealCurrentCrumb();
      _endGuardUntil = DateTime.now().add(const Duration(milliseconds: 700));
      _resumeAutoMotion();

      // the grid is on screen first: progress persistence and the "last
      // location" write must not sit between the listing response and the frame,
      // and must never run before the request (a slow store would delay it)
      final imageCount = media.where((e) => e.isImage).length;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        settings.recordCloudFolder(url, imageCount: imageCount, folderCount: folders.length);
        settings.markCloudFolderVisited(url);
        if (mounted && url == _currentUrl) {
          if (settings.cloudLastServerId != widget.server.id || settings.cloudLastUrl != url) {
            settings.setCloudLastLocation(widget.server.id, url);
          }
        }
      });
    } catch (error) {
      if (!mounted || url != _currentUrl || token != _fetchToken) return;
      if (keepContent) {
        // a pull-to-refresh keeps the tiles: report the failure in place
        _showMessage(cloudErrorText(error), type: FeedbackType.warn);
        return;
      }
      _error.value = cloudErrorText(error);
      _state.value = _LoadState.error;
    }
  }

  // the aspect ratio is learned from each thumbnail that loads (see
  // `_onTileImageInfo`). Probing every file with a separate Range request used
  // to flood rate limited servers and delay the next folder's listing.
  void _scheduleAspectFlush() {
    // grid and list layouts do not use aspect ratios when laying out, so
    // learning one only needs a rebuild when dimensions are displayed
    if (_resolvedLayout(_media.value) != 'mosaic' && !settings.cloudShowDimensions) return;
    // thumbnails arrive in bursts while scrolling: refresh once they settle
    // instead of rebuilding the whole page several times per second
    _aspectFlushTimer ??= Timer(const Duration(milliseconds: 350), () {
      _aspectFlushTimer = null;
      if (mounted) setState(() {});
    });
  }

  // records the real aspect ratio of a video, taken from its extracted frame,
  // so the mosaic layout does not have to fall back to 16/9
  void _onTileAspect(String uri, double aspect) {
    if (!mounted || !aspect.isFinite || aspect <= 0) return;
    final current = _aspects[uri];
    if (current != null && (current - aspect).abs() / current < 0.02) return;
    if (current == null && _aspects.length >= _maxCachedAspects) {
      // bound the memo of a long session: drop the oldest learned ratios (the
      // folders they belong to are no longer on screen)
      for (final key in _aspects.keys.take(_aspects.length - _maxCachedAspects + 2000).toList()) {
        _aspects.remove(key);
      }
    }
    _aspects[uri] = aspect;
    _aspectsVersion++;
    _scheduleAspectFlush();
  }

  // merges the durations read from the mirrored cache folder into the local
  // store, so the duration badges show without probing each video. The file
  // name carries the duration, hence a single listing is enough.
  Future<void> _applyFolderCache(String url, List<PurerEntry> media) async {
    if (!cloudMediaCache.isReady || media.isEmpty) return;
    // the mirror only holds video frames: an image-only folder would cost a
    // needless PROPFIND for nothing
    if (!media.any((e) => e.isVideo)) return;
    final listing = await cloudMediaCache.listing(url);
    if (!mounted || url != _currentUrl) return;
    final durations = <String, int>{};
    final spriteVideos = <String>[];
    final spriteOnly = <String>[];
    for (final entry in media) {
      if (!entry.isVideo) continue;
      final name = CloudMediaCache.nameFor(entry.uri);
      final sprite = listing.sprites[name];
      // a sprite sheet's file name also carries the duration
      final duration = listing.frames[name]?.durationMillis ?? sprite?.durationMillis;
      if (duration != null && duration > 0 && settings.cloudVideoDuration(entry.uri) == null) {
        durations[entry.uri] = duration;
      }
      if (sprite != null) {
        spriteVideos.add(entry.uri);
        if (listing.frames[name] == null) spriteOnly.add(entry.uri);
      }
    }
    if (durations.isNotEmpty) settings.mergeCloudVideoDurations(durations);
    // sprite animation enabled: prefetch the sheets so every video that has one
    // shows the animation (and only the videos without a sheet keep the frame).
    // Disabled: nothing is downloaded (a sheet could not be shown anyway).
    // remember which videos have a sheet so their tiles animate (and skip the
    // otherwise wasted frame extraction); rebuild so tiles pick this up
    final hasSprite = spriteVideos.toSet();
    final firstAnswer = _spriteIndexUrl != url;
    _spriteIndexUrl = url;
    _knownSpriteUris.addAll(hasSprite);
    if (_knownSpriteUris.length > 20000) {
      _knownSpriteUris.removeAll(_knownSpriteUris.take(10000).toList());
    }
    if (firstAnswer || hasSprite.length != _spriteUris.length || !hasSprite.containsAll(_spriteUris)) {
      setState(() => _spriteUris = hasSprite);
    } else {
      _spriteUris = hasSprite;
    }
    final toLoad = settings.cloudSpriteAnimationEnabled ? spriteVideos : const <String>[];
    if (toLoad.isNotEmpty) {
      // only the first screen is fetched ahead: downloading every sheet of a
      // video-heavy folder competed with the thumbnails the user is looking at.
      // The other tiles fetch their sheet when they are built (scrolled to).
      final ahead = (settings.cloudColumns.round() * 3).clamp(6, 32);
      unawaited(_animateSpritesInBackground(url, toLoad.take(ahead).toList()));
    }
    purerLog.debug(PurerLogCategory.cache, '应用缩略图缓存 ${PurerLog.redactUrl(url)} durations=${durations.length} sprite=${spriteVideos.length} spriteOnly=${spriteOnly.length}');
  }

  // Downloads the sprite sheets for the given videos in the background, several
  // at a time and without a dialog. Called for the videos that have a sheet (to
  // prefer them) or, when the option is off, just the sprite-only videos (which
  // would otherwise show an empty placeholder).
  Future<void> _animateSpritesInBackground(String folderUrl, List<String> uris) async {
    final service = mediaFetchService;
    if (service is! CloudAwareMediaFetchService) return;
    await service.animateSpriteThumbnailsForFolder(folderUrl, uris);
  }

  // Runs a batch action behind a cancellable progress dialog. The dialog's
  // notifiers are disposed when the action ends: a session of several batches
  // used to leave one pair of ValueNotifiers behind per run.
  Future<({T result, int done, bool cancelled})> _runTaskDialog<T>({
    required String title,
    required int total,
    required Future<T> Function(ValueNotifier<(int, int)> progress, ValueNotifier<bool> cancelled) task,
  }) async {
    final progress = ValueNotifier<(int, int)>((0, total));
    final cancelled = ValueNotifier(false);
    BuildContext? dialogContext;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) {
          dialogContext = context;
          return _TaskProgressDialog(title: title, progress: progress, cancelled: cancelled);
        },
      ),
    );
    // let the dialog build before the task runs: a very fast task could
    // otherwise finish before its context is set and leave the dialog open
    await WidgetsBinding.instance.endOfFrame;
    try {
      final result = await task(progress, cancelled);
      return (result: result, done: progress.value.$1, cancelled: cancelled.value);
    } finally {
      // pop first, then drop the notifiers: no listener is left to notify
      final ctx = dialogContext;
      if (ctx != null && ctx.mounted) Navigator.of(ctx).pop();
      progress.dispose();
      cancelled.dispose();
    }
  }

  // drops the cached thumbnails of the entries of the current folder (the
  // persisted payloads and the in-memory image keys), so they are fetched again
  Future<void> _rebuildThumbnails() async {
    final entries = _media.value;
    if (entries.isEmpty || !mounted) return;
    final outcome = await _runTaskDialog<int>(
      title: context.l10n.cloudRebuildThumbnails,
      total: entries.length,
      task: (progress, cancelled) async {
        var done = 0;
        for (final entry in entries) {
          if (cancelled.value) break;
          await evictCloudThumbnailLocal(entry);
          done++;
          progress.value = (done, entries.length);
        }
        // one listing per folder instead of one per video; it stays inside the
        // dialog because it can outlast the loop
        if (!cancelled.value) await evictCloudThumbnailsShared(entries);
        return done;
      },
    );
    final wasCancelled = outcome.cancelled;
    final done = outcome.result;
    if (!mounted) return;
    // aspect ratios were derived from the discarded images, and the tiles must
    // be recreated to resolve their providers again
    _aspects.clear();
    _aspectsVersion++;
    _thumbnailGeneration++;
    setState(() {});
    _showMessage(
      wasCancelled ? context.l10n.cloudTaskCancelled(done, entries.length) : context.l10n.cloudRebuildDone(done),
    );
  }

  // every result of an action goes through the app's own feedback widget, so
  // the browser shows the same colors, durations and accessibility timing as
  // the other pages (a plain `SnackBar` looked different from the rest)
  void _showMessage(String message, {FeedbackType type = FeedbackType.info}) {
    if (!mounted) return;
    showFeedback(context, type, message);
  }

  // One destructive confirmation for every action of this page (deleting
  // files or a folder, clearing the progress). The shared helper keeps the
  // wording, the error colour on the confirming button and `PurerDialog`'s
  // reduce-motion handling in one place; the bare `AlertDialog` built here used
  // to bypass all three. The call sites keep their semantics: the confirming
  // button is labelled with the action's own name (the `title`).
  Future<bool> _confirm({required String title, required String message}) => confirmDestructive(context, title: title, message: message);

  void _startSelectionMode([PurerEntry? initialEntry]) {
    setState(() {
      _selectionMode = true;
      _selectedEntries.clear();
      _selectedFolders.clear();
      if (initialEntry != null) {
        _selectedEntries.add(initialEntry);
      }
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _selectionMode = false;
      _selectedEntries.clear();
      _selectedFolders.clear();
    });
  }

  // called while navigating: the surrounding setState renders it
  void _clearSelection() {
    if (!_selectionMode && _selectedEntries.isEmpty && _selectedFolders.isEmpty) return;
    _selectionMode = false;
    _selectedEntries.clear();
    _selectedFolders.clear();
  }

  int get _selectionCount => _selectedEntries.length + _selectedFolders.length;

  void _toggleSelectEntry(PurerEntry entry) {
    setState(() {
      if (_selectedEntries.contains(entry)) {
        _selectedEntries.remove(entry);
      } else {
        _selectedEntries.add(entry);
      }
    });
  }

  void _toggleSelectFolder(CloudResource folder) {
    setState(() {
      if (_selectedFolders.contains(folder)) {
        _selectedFolders.remove(folder);
      } else {
        _selectedFolders.add(folder);
      }
    });
  }

  // entries actually shown with the current media filter: select-all must not
  // reach files hidden by the filter, which would otherwise be deleted unseen
  List<PurerEntry> get _visibleMedia => _sortedMediaFor(_media.value, settings.cloudMediaFilter, settings.cloudSort);

  // folders currently on screen: the same order and "hide completed" filter the
  // grid/list uses, so select-all never reaches a hidden row
  List<CloudResource> get _visibleFolders {
    final sorted = _sortedFoldersFor(_folders.value, descending: settings.cloudSort == 'nameDesc');
    if (!settings.cloudHideCompletedFolders) return sorted;
    return sorted.where((folder) => !settings.cloudFolderProgressComplete(folder.url)).toList();
  }

  void _toggleSelectAll() {
    final visible = _visibleMedia;
    final folders = _visibleFolders;
    if (visible.isEmpty && folders.isEmpty) return;
    setState(() {
      final all = (visible.isEmpty || visible.every(_selectedEntries.contains)) && (folders.isEmpty || folders.every(_selectedFolders.contains));
      if (all) {
        _selectedEntries.clear();
        _selectedFolders.clear();
      } else {
        _selectedEntries.addAll(visible);
        _selectedFolders.addAll(folders);
      }
    });
  }

  // long press selects an entry in the layouts where it is not taken by the
  // loupe magnifier (grid / list), like a regular gallery
  void _onEntryLongPress(PurerEntry entry) {
    if (_selectionMode) {
      _toggleSelectEntry(entry);
    } else {
      _startSelectionMode(entry);
    }
  }

  // copies one absolute URL per line, ready to paste into a browser or another
  // app. WebDAV URLs are the storage URLs (without embedded credentials); a
  // native service's stored URL opens nothing outside the app, so its real
  // provider links are resolved instead.
  Future<void> _copySelectedLinks() async {
    final urls = [
      ..._selectedEntries.map((entry) => entry.uri),
      ..._selectedFolders.map((folder) => folder.url),
    ];
    if (urls.isEmpty) return;
    final links = <String>[];
    for (final url in urls) {
      if (url.startsWith('http://') || url.startsWith('https://')) {
        links.add(url);
        continue;
      }
      try {
        links.add((await cloudRegistry.playbackSource(url)).url);
      } catch (_) {
        links.add(url);
      }
    }
    if (!mounted) return;
    await Clipboard.setData(ClipboardData(text: links.join('\n')));
    if (!mounted) return;
    _showMessage(context.l10n.cloudLinksCopied(links.length));
  }

  Future<void> _deleteSelectedEntries() async {
    final count = _selectionCount;
    if (count == 0 || !mounted) return;

    final confirmed = await _confirm(
      title: context.l10n.entryActionDelete,
      message: context.l10n.cloudDeleteSelectedConfirmation(count),
    );
    if (!confirmed || !mounted) return;

    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;

    final entriesToDelete = List.of(_selectedEntries);
    final foldersToDelete = List.of(_selectedFolders);
    final total = entriesToDelete.length + foldersToDelete.length;
    final outcome = await _runTaskDialog<(List<PurerEntry>, List<CloudResource>, int)>(
      title: context.l10n.entryActionDelete,
      total: total,
      task: (progress, cancelled) async {
        final deleted = <PurerEntry>[];
        final deletedFolders = <CloudResource>[];
        var failed = 0;
        for (final entry in entriesToDelete) {
          if (cancelled.value) break;
          try {
            await client.delete(entry.uri);
            deleted.add(entry);
          } catch (error) {
            failed++;
            purerLog.warn(PurerLogCategory.network, '删除失败 ${PurerLog.redactUrl(entry.uri)} error=$error');
          }
          progress.value = (progress.value.$1 + 1, total);
        }
        // WebDAV DELETE on a collection removes the folder and everything in it
        for (final folder in foldersToDelete) {
          if (cancelled.value) break;
          try {
            await client.delete(folder.url);
            deletedFolders.add(folder);
          } catch (error) {
            failed++;
            purerLog.warn(PurerLogCategory.network, '删除文件夹失败 ${PurerLog.redactUrl(folder.url)} error=$error');
          }
          progress.value = (progress.value.$1 + 1, total);
        }
        return (deleted, deletedFolders, failed);
      },
    );
    final (deleted, deletedFolders, failed) = outcome.result;
    final wasCancelled = outcome.cancelled;
    if (!mounted) return;
    _exitSelectionMode();
    _removeMultipleMedia(deleted);
    _removeMultipleFolders(deletedFolders);
    if (deleted.isNotEmpty || deletedFolders.isNotEmpty) {
      // the shared-cache cleanup needs one listing per folder and many DELETEs:
      // keep it off the delete loop (and off the dialog)
      _cacheCleanup = _cacheCleanup
          .then((_) async {
            if (deleted.isNotEmpty) await evictCloudThumbnails(deleted);
            for (final entry in deleted) {
              if (entry.isImage) settings.forgetCloudImage(entry.uri);
              if (entry.isVideo) settings.setCloudVideoProgress(entry.uri, 0, 0);
            }
            for (final folder in deletedFolders) {
              await cloudMediaCache.removeFolder(folder.url);
            }
          })
          .catchError((Object error) {
            purerLog.warn(PurerLogCategory.cache, '清理已删除文件的缓存失败 error=$error');
          });
    }
    _showMessage(
      wasCancelled ? context.l10n.cloudTaskCancelled(outcome.done, total) : context.l10n.cloudDeleteDone(deleted.length + deletedFolders.length, failed),
    );
  }

  // ---- move / rename ----

  static (String, String) _splitNameExtension(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return (name, '');
    return (name.substring(0, dot), name.substring(dot));
  }

  static String _entryUrlIn(String folderUrl, String name) {
    final folder = folderUrl.endsWith('/') ? folderUrl : '$folderUrl/';
    return '$folder${Uri.encodeComponent(name)}';
  }

  static String _folderUrlIn(String folderUrl, String name) => '${_entryUrlIn(folderUrl, name)}/';

  Future<String?> _promptNewName({required String title, required String initialName, String suffix = ''}) async {
    final controller = TextEditingController(text: initialName);
    controller.selection = TextSelection(baseOffset: 0, extentOffset: initialName.length);
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          void submit() {
            final value = controller.text.trim();
            if (value.isEmpty || value.contains('/') || value.contains('\\') || value == '.' || value == '..') {
              setDialogState(() => error = context.l10n.cloudRenameInvalid);
              return;
            }
            Navigator.pop(context, value);
          }

          return AlertDialog(
            title: Text(title),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                labelText: context.l10n.cloudRenameNameLabel,
                suffixText: suffix.isEmpty ? null : suffix,
                errorText: error,
              ),
              onSubmitted: (_) => submit(),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.webdavActionCancel)),
              TextButton(onPressed: submit, child: Text(context.l10n.webdavActionSave)),
            ],
          );
        },
      ),
    );
    // the dialog may still be animating out: disposing right away would leave
    // the TextField using a disposed controller
    unawaited(Future<void>.delayed(const Duration(milliseconds: 500), controller.dispose));
    return result;
  }

  // the picker may browse every service, but a WebDAV MOVE cannot cross one
  Future<(CloudServer, String)?> _pickMoveDestination({String? initialFolder}) async {
    final picked = await Navigator.push<(CloudServer, String)>(
      context,
      MaterialPageRoute(
        settings: const RouteSettings(name: CloudFolderPickerPage.routeName),
        builder: (context) => CloudFolderPickerPage(
          title: context.l10n.cloudMovePickFolder,
          initialServerId: widget.server.id,
          initialFolder: initialFolder,
        ),
      ),
    );
    if (picked == null || !mounted) return null;
    final (server, folder) = picked;
    if (server.id != widget.server.id) {
      _showMessage(context.l10n.cloudMoveSameServerOnly, type: FeedbackType.warn);
      return null;
    }
    return (server, folder.endsWith('/') ? folder : '$folder/');
  }

  // forgets a folder's cached listing and its parent's folder list, so a move
  // or rename is visible the next time that folder is opened
  void _invalidateFolderSnapshot(String url) {
    final key = _asFolderUrl(url);
    final removed = _folderSnapshots.remove(key);
    if (removed != null) {
      _snapshotEntryCount -= removed.folders.length + removed.media.length;
      _forgetSnapshotKeys(removed);
    }
    _folderLists.remove(key);
    _folderLists.remove(_asFolderUrl(CloudSettings.cloudParentUrl(key)));
  }

  Future<void> _refreshAfterMutation(Iterable<String> folders) async {
    for (final url in folders) {
      _invalidateFolderSnapshot(url);
    }
    if (!mounted) return;
    await _fetch(keepContent: true);
  }

  // a folder move changes the URLs below it: drop their cached listings and
  // remove them from the navigation trail, so going back never opens a path
  // that no longer exists
  void _purgeFolderSubtree(String folderUrl) {
    final prefix = _asFolderUrl(folderUrl);
    for (final key in _folderSnapshots.keys.where((k) => k.startsWith(prefix)).toList()) {
      final removed = _folderSnapshots.remove(key);
      if (removed == null) continue;
      _snapshotEntryCount -= removed.folders.length + removed.media.length;
      _forgetSnapshotKeys(removed);
      _folderLists.remove(key);
    }
    var removedBefore = 0;
    for (var i = 0; i < _trail.length; i++) {
      if (!_trail[i].startsWith(prefix)) continue;
      if (i < _trailIndex) removedBefore++;
    }
    _trail.removeWhere((url) => url.startsWith(prefix));
    if (_trail.isEmpty) return;
    _trailIndex = (_trailIndex - removedBefore).clamp(0, _trail.length - 1);
  }

  // drops the local payload of moved entries and carries their playback
  // progress to the new URLs, then moves the shared mirror so the thumbnail and
  // sprite side follows the video side
  Future<void> _syncMovedEntries(Map<String, String> moves, Map<String, PurerEntry> entries) async {
    for (final item in moves.entries) {
      final oldUri = item.key;
      final newUri = item.value;
      final entry = entries[oldUri];
      if (entry != null) await evictCloudThumbnailLocal(entry);
      if (entry?.isImage ?? false) settings.forgetCloudImage(oldUri);
      if (entry?.isVideo ?? false) {
        final position = settings.cloudVideoPosition(oldUri) ?? 0;
        final duration = settings.cloudVideoDuration(oldUri) ?? 0;
        if (duration > 0) settings.setCloudVideoDuration(newUri, duration);
        if (position > 0) settings.setCloudVideoProgress(newUri, position, duration);
        settings.setCloudVideoProgress(oldUri, 0, 0);
      }
      _aspects.remove(oldUri);
      _spriteUris.remove(oldUri);
      _knownSpriteUris.remove(oldUri);
    }
    try {
      await cloudMediaCache.moveEntries(moves);
    } catch (error) {
      purerLog.warn(PurerLogCategory.cache, '同步移动后的缩略图缓存失败 error=$error');
      // the source moved but the mirror did not: the next scrape re-creates the
      // frames, so this is a warning and not a failure of the rename itself
      if (mounted) _showMessage(context.l10n.cloudMirrorMoveFailed, type: FeedbackType.warn);
    }
  }

  Future<void> _syncFolderMove(String fromFolderUrl, String toFolderUrl) async {
    final fromBase = CloudSettings.cloudFolderKey(fromFolderUrl);
    // the local payloads of everything below the old path: the URLs all change,
    // so those frames, sheets and copies would otherwise sit on disk unused
    // until the budget evicted them
    final movedUris = {
      for (final entry in _media.value)
        if (entry.uri.startsWith(fromBase)) entry.uri,
    };
    await evictCloudThumbnailLocalForUris(movedUris);
    // the old URLs are gone whether or not the mirror followed
    _spriteUris.removeWhere((uri) => uri.startsWith(fromBase));
    _knownSpriteUris.removeWhere((uri) => uri.startsWith(fromBase));
    try {
      await cloudMediaCache.moveFolder(fromFolderUrl, toFolderUrl);
    } catch (error) {
      purerLog.warn(PurerLogCategory.cache, '同步移动后的缩略图缓存失败 error=$error');
      if (mounted) _showMessage(context.l10n.cloudMirrorMoveFailed, type: FeedbackType.warn);
    }
  }

  Future<void> _moveSelectedEntries() async {
    final selected = List.of(_selectedEntries);
    if (selected.isEmpty) return;
    final picked = await _pickMoveDestination(initialFolder: _currentUrl);
    if (picked == null || !mounted) return;
    final targetFolder = picked.$2;
    if (_sameFolder(targetFolder, _currentUrl)) {
      _showMessage(context.l10n.cloudMoveSameFolder, type: FeedbackType.warn);
      return;
    }
    final entriesByOldUri = {for (final entry in selected) entry.uri: entry};
    final moves = <String, String>{
      for (final entry in selected) entry.uri: _entryUrlIn(targetFolder, CloudMediaCache.nameFor(entry.uri)),
    }..removeWhere((oldUri, newUri) => oldUri == newUri);
    if (moves.isEmpty) return;

    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;

    final total = moves.length;
    final outcome = await _runTaskDialog<(Map<String, String>, int)>(
      title: context.l10n.entryActionMove,
      total: total,
      task: (progress, cancelled) async {
        final moved = <String, String>{};
        var failed = 0;
        for (final item in moves.entries) {
          if (cancelled.value) break;
          try {
            await client.move(item.key, item.value);
            moved[item.key] = item.value;
          } catch (error) {
            failed++;
            purerLog.warn(PurerLogCategory.network, '移动失败 ${PurerLog.redactUrl(item.key)} error=$error');
          }
          progress.value = (progress.value.$1 + 1, total);
        }
        return (moved, failed);
      },
    );
    final (moved, failed) = outcome.result;
    final wasCancelled = outcome.cancelled;
    if (!mounted) return;
    _exitSelectionMode();
    if (moved.isNotEmpty) await _syncMovedEntries(moved, entriesByOldUri);
    await _refreshAfterMutation([_currentUrl, targetFolder]);
    if (!mounted) return;
    _showMessage(
      wasCancelled ? context.l10n.cloudTaskCancelled(outcome.done, total) : context.l10n.cloudMoveDone(moved.length, failed),
    );
  }

  Future<void> _renameSelectedEntry() async {
    if (_selectedEntries.length != 1) return;
    final entry = _selectedEntries.first;
    final oldUri = entry.uri;
    final oldName = CloudMediaCache.nameFor(oldUri);
    final (base, extension) = _splitNameExtension(oldName);
    final newBase = await _promptNewName(
      title: context.l10n.entryActionRename,
      initialName: base,
      suffix: extension,
    );
    if (newBase == null || !mounted) return;
    final newName = '$newBase$extension';
    if (newName == oldName) {
      _exitSelectionMode();
      return;
    }
    final parent = CloudSettings.cloudParentUrl(oldUri);
    final newUri = _entryUrlIn(parent, newName);
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;
    try {
      await client.move(oldUri, newUri);
    } catch (error) {
      if (!mounted) return;
      _showMessage('${context.l10n.cloudRenameFailed}: ${cloudErrorText(error)}', type: FeedbackType.warn);
      return;
    }
    if (!mounted) return;
    _exitSelectionMode();
    await _syncMovedEntries({oldUri: newUri}, {oldUri: entry});
    await _refreshAfterMutation([parent]);
    if (mounted) _showMessage(context.l10n.cloudRenameDone);
  }

  Future<void> _moveFolder(CloudResource folder) async {
    final parent = CloudSettings.cloudParentUrl(folder.url);
    final picked = await _pickMoveDestination(initialFolder: parent);
    if (picked == null || !mounted) return;
    final targetParent = picked.$2;
    final targetUrl = _folderUrlIn(targetParent, folder.name);
    final source = CloudSettings.cloudFolderKey(folder.url);
    if (_sameFolder(targetUrl, folder.url)) return;
    if (targetUrl.startsWith(source)) {
      _showMessage(context.l10n.cloudMoveIntoItself, type: FeedbackType.warn);
      return;
    }
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;
    if (cloudMediaCache.coversCacheFolder(folder.url)) {
      // the shared cache lives inside this folder: moving it would point the
      // setting at a path that no longer exists
      _showMessage(context.l10n.cloudMoveCacheFolder, type: FeedbackType.warn);
      return;
    }
    try {
      await client.move(folder.url, targetUrl);
    } catch (error) {
      if (!mounted) return;
      _showMessage('${context.l10n.cloudMoveFailed}: ${cloudErrorText(error)}', type: FeedbackType.warn);
      return;
    }
    settings.moveCloudFolder(folder.url, targetUrl);
    _moveCacheFolderSetting(folder.url, targetUrl);
    await _syncFolderMove(folder.url, targetUrl);
    _purgeFolderSubtree(folder.url);
    await _refreshAfterMutation([folder.url, parent, targetParent]);
    if (mounted) _showMessage(context.l10n.cloudMoveDone(1, 0));
  }

  Future<void> _renameFolder(CloudResource folder) async {
    final newName = await _promptNewName(title: context.l10n.entryActionRename, initialName: folder.name);
    if (newName == null || !mounted || newName == folder.name) return;
    final parent = CloudSettings.cloudParentUrl(folder.url);
    final targetUrl = _folderUrlIn(parent, newName);
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;
    if (cloudMediaCache.coversCacheFolder(folder.url)) {
      _showMessage(context.l10n.cloudMoveCacheFolder, type: FeedbackType.warn);
      return;
    }
    try {
      await client.move(folder.url, targetUrl);
    } catch (error) {
      if (!mounted) return;
      _showMessage('${context.l10n.cloudRenameFailed}: ${cloudErrorText(error)}', type: FeedbackType.warn);
      return;
    }
    // progress, per-folder layout/rate and scroll offsets are keyed by URL: a
    // rename that did not carry them reset the folder to its defaults
    settings.moveCloudFolder(folder.url, targetUrl);
    _moveCacheFolderSetting(folder.url, targetUrl);
    await _syncFolderMove(folder.url, targetUrl);
    _purgeFolderSubtree(folder.url);
    await _refreshAfterMutation([folder.url, parent]);
    if (mounted) _showMessage(context.l10n.cloudRenameDone);
  }

  // The shared cache folder is a setting of its own: when the folder move or
  // rename took it (or a parent of it) along, the setting has to follow, or
  // every later upload goes to a path that no longer exists.
  void _moveCacheFolderSetting(String fromUrl, String toUrl) {
    final current = settings.cloudThumbnailCacheFolderUrl;
    if (current == null || current.isEmpty) return;
    // the cache folder itself is refused by the caller; only the parents of it
    // get here, and the setting has to follow them
    final moved = CloudMediaCache.movedCacheFolder(current, fromUrl, toUrl);
    if (moved == null || moved == current) return;
    settings.cloudThumbnailCacheFolderUrl = moved;
    cloudMediaCache.reset();
    purerLog.info(PurerLogCategory.cache, '共用缓存文件夹跟随移动 ${PurerLog.redactUrl(current)} -> ${PurerLog.redactUrl(moved)}');
  }

  // Desktop context menu (right click) for one media entry: the same actions
  // the selection bar offers, without having to enter the selection mode first.
  Future<void> _showEntryContextMenu(PurerEntry entry, Offset globalPosition) async {
    if (!isDesktopPlatform) return;
    final l10n = context.l10n;
    final image = entry.isImage;
    final action = await showMenu<String>(
      context: context,
      position: desktopMenuPosition(context, globalPosition),
      items: [
        if (!_selectionMode) desktopMenuItem(value: 'open', leading: Icon(image ? Icons.image_outlined : Icons.play_circle_outline), label: l10n.cloudDesktopOpen, shortcutAction: DesktopAction.open),
        desktopMenuItem(value: 'select', leading: const Icon(Icons.check_box_outlined), label: l10n.cloudBatchSelect),
        const PopupMenuDivider(height: 8),
        desktopMenuItem(value: 'save', leading: const Icon(Icons.download_outlined), label: l10n.cloudSaveToPhone),
        desktopMenuItem(value: 'copy', leading: const Icon(Icons.link), label: l10n.cloudCopyLink),
        desktopMenuItem(value: 'rename', leading: const Icon(Icons.drive_file_rename_outline), label: l10n.entryActionRename, shortcutAction: DesktopAction.rename),
        desktopMenuItem(value: 'move', leading: const Icon(Icons.drive_file_move_outline), label: l10n.entryActionMove),
        desktopMenuItem(value: 'delete', leading: const Icon(Icons.delete_outline), label: l10n.entryActionDelete, shortcutAction: DesktopAction.delete),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        await _openEntry(_visibleMedia, entry);
      case 'select':
        _startSelectionMode(entry);
      case 'save':
        await _saveEntryToDevice(entry);
      case 'copy':
        await _copyEntryLink(entry);
      case 'rename':
        if (_selectionMode) _exitSelectionMode();
        _startSelectionMode(entry);
        await _renameSelectedEntry();
      case 'move':
        if (_selectionMode) _exitSelectionMode();
        _startSelectionMode(entry);
        await _moveSelectedEntries();
      case 'delete':
        if (_selectionMode) _exitSelectionMode();
        _startSelectionMode(entry);
        await _deleteSelectedEntries();
    }
  }

  // Right click on a folder row: the folder actions that a long press shows on
  // a touch screen.
  Future<void> _showFolderContextMenu(CloudResource folder, Offset globalPosition) async {
    if (!isDesktopPlatform) return;
    final l10n = context.l10n;
    final action = await showMenu<String>(
      context: context,
      position: desktopMenuPosition(context, globalPosition),
      items: [
        desktopMenuItem(value: 'open', leading: const Icon(AIcons.folder), label: l10n.cloudDesktopOpen, shortcutAction: DesktopAction.open),
        desktopMenuItem(value: 'select', leading: const Icon(Icons.check_box_outlined), label: l10n.cloudBatchSelect),
        const PopupMenuDivider(height: 8),
        desktopMenuItem(value: 'move', leading: const Icon(Icons.drive_file_move_outline), label: l10n.entryActionMove),
        desktopMenuItem(value: 'rename', leading: const Icon(Icons.drive_file_rename_outline), label: l10n.entryActionRename),
        desktopMenuItem(value: 'delete', leading: const Icon(Icons.delete_outline), label: l10n.entryActionDelete),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        _openFolder(folder);
      case 'select':
        _startSelectionMode();
        _toggleSelectFolder(folder);
      case 'move':
        await _moveFolder(folder);
      case 'rename':
        await _renameFolder(folder);
      case 'delete':
        await _deleteFolder(folder);
    }
  }

  Future<void> _saveEntryToDevice(PurerEntry entry) async {
    final source = await cloudRegistry.playbackSource(entry.uri);
    if (!mounted) return;
    final result = await runCloudTransfer(
      context,
      title: context.l10n.cloudSaveToPhone,
      run: (transferId, onProgress) => storageService.saveRemoteFile(
        url: source.url,
        headers: source.headers,
        name: CloudMediaCache.nameFor(entry.uri),
        mimeType: entry.mimeType,
        transferId: transferId,
        onProgress: onProgress,
      ),
      cancel: storageService.cancelSaveTransfer,
    );
    if (!mounted) return;
    if (result == null) {
      _showMessage(context.l10n.cloudTransferCancelled);
      return;
    }
    _showMessage(result ? context.l10n.genericSuccessFeedback : context.l10n.genericFailureFeedback, type: result ? FeedbackType.info : FeedbackType.warn);
  }

  Future<void> _copyEntryLink(PurerEntry entry) async {
    var text = entry.uri;
    if (!text.startsWith('http://') && !text.startsWith('https://')) {
      try {
        text = (await cloudRegistry.playbackSource(entry.uri)).url;
      } catch (_) {
        // keep the storage URL when no link can be resolved
      }
    }
    if (!mounted) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _showMessage(context.l10n.cloudLinkCopied);
  }

  // Desktop key handler for this page. Only the topmost current page receives
  // keys (see DesktopKeyScope), so the viewer's own handler wins while it is
  // open. The bindings are user-configurable: the router matches the action's
  // current key and calls this with the action id.
  DesktopKeyScope? _desktopScope;

  void _installDesktopKeys() {
    if (!isDesktopPlatform) return;
    final scope = DesktopKeyScope(
      isCurrent: () => mounted && (_route?.isCurrent ?? true),
      actions: const {
        DesktopAction.focusUp,
        DesktopAction.focusDown,
        DesktopAction.focusLeft,
        DesktopAction.focusRight,
        DesktopAction.open,
        DesktopAction.selectToggle,
        DesktopAction.selectAll,
        DesktopAction.rename,
        DesktopAction.delete,
      },
      onAction: _onDesktopAction,
    );
    scope.attach();
    _desktopScope = scope;
  }

  bool _onDesktopAction(DesktopAction action, KeyEvent event) {
    // a focused text field owns the keyboard; a focused button (after a click
    // or Tab) must not swallow the folder's arrow/Enter keys
    final focused = FocusManager.instance.primaryFocus;
    final focusContext = focused?.context;
    if (focusContext != null && focusContext.findAncestorWidgetOfExactType<EditableText>() != null) return false;
    final repeat = event is KeyRepeatEvent;
    switch (action) {
      case DesktopAction.focusUp:
        if (!repeat) _moveFocusByKey(LogicalKeyboardKey.arrowUp);
        return true;
      case DesktopAction.focusDown:
        if (!repeat) _moveFocusByKey(LogicalKeyboardKey.arrowDown);
        return true;
      case DesktopAction.focusLeft:
        if (!repeat) _moveFocusByKey(LogicalKeyboardKey.arrowLeft);
        return true;
      case DesktopAction.focusRight:
        if (!repeat) _moveFocusByKey(LogicalKeyboardKey.arrowRight);
        return true;
      case DesktopAction.open:
        if (!repeat) _activateFocused();
        return true;
      case DesktopAction.selectToggle:
        // Space toggles the selection of the focused entry in selection mode;
        // otherwise it does what Enter does
        if (repeat) return true;
        final focused = _focusedItem();
        if (_selectionMode) {
          if (focused?.entry != null) _toggleSelectEntry(focused!.entry!);
          if (focused?.folder != null) _toggleSelectFolder(focused!.folder!);
        } else {
          _activateFocused();
        }
        return true;
      case DesktopAction.selectAll:
        if (!_selectionMode) _startSelectionMode();
        final visible = _visibleMedia;
        final folders = _visibleFolders;
        final all = (visible.isEmpty || visible.every(_selectedEntries.contains)) && (folders.isEmpty || folders.every(_selectedFolders.contains));
        if (!all) _toggleSelectAll();
        return true;
      case DesktopAction.rename:
        if (repeat) return true;
        final focused = _focusedItem();
        final entry = focused?.entry;
        if (entry != null) {
          if (!_selectionMode) _startSelectionMode(entry);
          unawaited(_renameSelectedEntry());
          return true;
        }
        final folder = focused?.folder;
        if (folder != null) {
          unawaited(_renameFolder(folder));
          return true;
        }
        return true;
      case DesktopAction.delete:
        if (repeat) return true;
        if (_selectionMode && _selectionCount > 0) {
          unawaited(_deleteSelectedEntries());
          return true;
        }
        final focused = _focusedItem();
        if (focused?.entry != null) {
          _startSelectionMode(focused!.entry);
          unawaited(_deleteSelectedEntries());
        }
        return true;
      case DesktopAction.refresh:
        if (_state.value == _LoadState.loading) return true;
        unawaited(_fetch(keepContent: true));
        return true;
      case DesktopAction.back:
        // selection mode leaves first, then the folder trail, then the route
        if (_selectionMode) {
          _exitSelectionMode();
          return true;
        }
        if (_trailIndex > 0) {
          _goBack();
          return true;
        }
        return false;
      case DesktopAction.forward:
        if (_trailIndex >= _trail.length - 1) return false;
        _navigateTo(_trail[_trailIndex + 1]);
        return true;
      case DesktopAction.parent:
        final parent = _parentOf(_currentUrl);
        if (parent == null) return false;
        _navigateTo(parent);
        return true;
      default:
        return false;
    }
  }

  // ---- keyboard focus model for the folder contents ----
  //
  // The tiles are plain InkWell/list rows, so on a desktop the keyboard needs a
  // cursor of its own: one item is "focused" (drawn with a ring / row colour),
  // the arrow keys move it through the visible entries by on-screen geometry
  // and Enter opens it. Kept by URL, so a rebuild does not lose it.

  String? _desktopFocusedUri;
  final Map<String, GlobalKey> _tileKeys = {};

  GlobalKey _keyForUri(String uri) => _tileKeys.putIfAbsent(uri, GlobalKey.new);

  // The entries the cursor walks, in reading order: the visible folders first
  // (their rows come first), then the visible media.
  List<_DesktopItem> _desktopItems() {
    return <_DesktopItem>[
      for (final folder in _visibleFolders) _DesktopItem(key: 'folder:${folder.url}', folder: folder),
      for (final entry in _visibleMedia) _DesktopItem(key: 'entry:${entry.uri}', entry: entry),
    ];
  }

  _DesktopItem? _focusedItem() {
    final cursor = _desktopFocusedUri;
    if (cursor == null) return null;
    for (final item in _desktopItems()) {
      if (item.key == cursor) return item;
    }
    return null;
  }

  void _setDesktopFocus(String key) {
    if (_desktopFocusedUri == key) return;
    setState(() => _desktopFocusedUri = key);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _tileKeys[key]?.currentContext;
      if (context != null) {
        unawaited(Scrollable.ensureVisible(context, alignment: .5, duration: const Duration(milliseconds: 120)));
      }
    });
  }

  void _moveFocusByKey(LogicalKeyboardKey key) {
    final items = _desktopItems();
    if (items.isEmpty) return;
    final index = items.indexWhere((item) => item.key == _desktopFocusedUri);
    if (index < 0) {
      _setDesktopFocus(items.first.key);
      return;
    }
    var next = index;
    switch (key) {
      case LogicalKeyboardKey.arrowRight:
        next = math.min(items.length - 1, index + 1);
      case LogicalKeyboardKey.arrowLeft:
        next = math.max(0, index - 1);
      case LogicalKeyboardKey.arrowDown:
        next = _moveVertical(items, index, 1);
      case LogicalKeyboardKey.arrowUp:
        next = _moveVertical(items, index, -1);
    }
    if (next != index) _setDesktopFocus(items[next].key);
  }

  // Moves by one visual row/column: compares the on-screen centers of the
  // tiles, so the cursor walks the mosaic by geometry instead of by list order.
  int _moveVertical(List<_DesktopItem> items, int index, int direction) {
    final current = _tileKeys[items[index].key]?.currentContext?.findRenderObject() as RenderBox?;
    if (current == null || !current.hasSize || !current.attached) return index;
    final origin = current.localToGlobal(Offset.zero);
    final center = origin + current.size.center(Offset.zero);
    int? best;
    var bestScore = double.infinity;
    for (var i = 0; i < items.length; i++) {
      if (i == index) continue;
      final box = _tileKeys[items[i].key]?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || !box.attached) continue;
      final o = box.localToGlobal(Offset.zero);
      final c = o + box.size.center(Offset.zero);
      final dy = (c.dy - center.dy) * direction;
      if (dy <= 1) continue; // must be in the requested direction
      final dx = (c.dx - center.dx).abs();
      // prefer the nearest row; within it the closest column
      final score = dy * 4 + dx;
      if (score < bestScore) {
        bestScore = score;
        best = i;
      }
    }
    return best ?? index;
  }

  void _activateFocused() {
    final focused = _focusedItem();
    if (focused == null) return;
    final entry = focused.entry;
    if (entry != null) {
      unawaited(_openEntry(_visibleMedia, entry));
      return;
    }
    final folder = focused.folder;
    if (folder != null) _openFolder(folder);
  }

  // long press on a folder row: pick one of the folder operations
  Future<void> _showFolderActions(CloudResource folder) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                folder.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline),
              title: Text(context.l10n.entryActionMove),
              onTap: () => Navigator.pop(context, 'move'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline),
              title: Text(context.l10n.entryActionRename),
              onTap: () => Navigator.pop(context, 'rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(context.l10n.entryActionDelete),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'move':
        await _moveFolder(folder);
      case 'rename':
        await _renameFolder(folder);
      case 'delete':
        await _deleteFolder(folder);
    }
  }

  // Re-extracts the thumbnail of the selected videos, for the frames that are
  // not representative (black leader, solid color, wrong position). The cached
  // frame is dropped first, locally and in the shared WebDAV cache.
  Future<void> _regenerateSelectedThumbnails() async {
    final entries = _selectedEntries.where((e) => e.isVideo).toList();
    if (entries.isEmpty) {
      _showMessage(context.l10n.cloudRegenerateNone, type: FeedbackType.warn);
      return;
    }
    final service = mediaFetchService;
    if (service is! CloudAwareMediaFetchService) return;

    final total = entries.length;
    final outcome = await _runTaskDialog<(int, int)>(
      title: context.l10n.cloudBatchRegenerate,
      total: total,
      task: (progress, cancelled) async {
        // drop the cached frames up front: local keys per entry, then one
        // mirror listing per folder for the shared copies (a per-video
        // removal cost a PROPFIND each)
        for (final entry in entries) {
          await evictCloudThumbnailLocal(entry);
        }
        await evictCloudThumbnailsShared(entries);

        var success = 0, failed = 0;
        for (final entry in entries) {
          if (cancelled.value) break;
          final result = await service.regenerateVideoThumbnail(entry.uri, mimeType: entry.mimeType);
          if (result.ok) {
            success++;
          } else {
            failed++;
          }
          final current = progress.value.$1 + 1;
          progress.value = (current, total);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        return (success, failed);
      },
    );
    final (success, failed) = outcome.result;
    final wasCancelled = outcome.cancelled;
    purerLog.info(PurerLogCategory.thumbnail, '批量重新生成缩略图 success=$success failed=$failed cancelled=$wasCancelled');

    if (!mounted) return;
    // the discarded aspect ratios came from the old frames, and the tiles must
    // be recreated to resolve the regenerated frames
    _aspects.clear();
    _aspectsVersion++;
    _thumbnailGeneration++;
    _exitSelectionMode();
    setState(() {});
    _showMessage(
      wasCancelled ? context.l10n.cloudTaskCancelled(outcome.done, total) : context.l10n.cloudRegenerateDone(success, failed),
    );
  }

  // Triggered from the view settings: download the sprite sheets of every video
  // in the current folder that has one (usually already automatic). Runs in the
  // background; the tiles animate as the sheets arrive.
  Future<void> _loadSpritesNow() async {
    final service = mediaFetchService;
    if (service is! CloudAwareMediaFetchService) return;
    final videos = _media.value.where((e) => e.isVideo).toList();
    if (videos.isEmpty) {
      _showMessage(context.l10n.cloudSpriteNone, type: FeedbackType.warn);
      return;
    }
    final outcome = await _runTaskDialog(
      title: context.l10n.cloudSpriteLoadNow,
      total: videos.length,
      task: (progress, cancelled) => service.animateSpriteThumbnailsForFolder(
        _currentUrl,
        videos.map((e) => e.uri).toList(),
        onProgress: (done, total) => progress.value = (done, total),
        isCancelled: () => cancelled.value,
      ),
    );
    final summary = outcome.result;
    final wasCancelled = outcome.cancelled;
    purerLog.info(PurerLogCategory.thumbnail, '雪碧图加载 generated=${summary.generated} skipped=${summary.skipped} failed=${summary.failed}');
    if (!mounted) return;
    _showMessage(
      wasCancelled ? context.l10n.cloudTaskCancelled(outcome.done, videos.length) : (summary.generated == 0 ? context.l10n.cloudSpriteNotFound : context.l10n.cloudSpriteDone(summary.generated, summary.skipped, summary.failed)),
    );
  }

  void _removeMultipleMedia(Iterable<PurerEntry> entries) {
    if (!mounted) return;
    final uris = entries.map((e) => e.uri).toSet();
    final url = _currentUrl;
    final folders = _folders.value;
    final media = _media.value.where((e) => !uris.contains(e.uri)).toList();
    _media.value = media;
    _rememberSnapshot(url, _FolderSnapshot(folders, media));
    for (final u in uris) {
      _aspects.remove(u);
    }
    settings.recordCloudFolder(
      url,
      imageCount: media.where((e) => e.isImage).length,
      folderCount: folders.length,
    );
    setState(() {});
  }

  // long press on a folder row: delete it and everything it contains
  Future<void> _deleteFolder(CloudResource folder) async {
    if (!await _confirm(title: context.l10n.entryActionDelete, message: context.l10n.cloudDeleteFolderConfirmation(folder.name)) || !mounted) return;
    try {
      final client = cloudRegistry.clientForServer(widget.server);
      if (client == null) throw StateError('找不到该服务');
      await client.delete(folder.url);
      // the list is updated first: dropping the mirrored cache can wait for the
      // cache server's timeout, and the folder is already gone from the source
      _removeFolder(folder);
      _cacheCleanup = _cacheCleanup.then((_) => cloudMediaCache.removeFolder(folder.url)).catchError((Object error) {
        purerLog.warn(PurerLogCategory.cache, '清理已删除文件夹的缓存失败 error=$error');
      });
    } catch (error) {
      if (!mounted) return;
      _showMessage('${context.l10n.cloudDeleteFailed}: ${cloudErrorText(error)}', type: FeedbackType.warn);
    }
  }

  // The address bar's delete button: removes the folder it names, together
  // with everything below it, and opens the next folder of the parent in the
  // same breath, so a run of unwanted folders can be worked through without
  // going up and down between each of them.
  Future<void> _deleteCurrentFolder() async {
    if (_deletingCurrentFolder) return;
    final folderUrl = _currentUrl;
    final parent = _parentOf(folderUrl);
    if (parent == null || !mounted) return;
    final name = _folderName;
    final confirmed = await _confirm(
      title: context.l10n.entryActionDelete,
      message: context.l10n.cloudDeleteCurrentFolderConfirmation(name),
    );
    if (!confirmed || !mounted) return;
    _deletingCurrentFolder = true;
    try {
      await _runDeleteCurrentFolder(folderUrl, parent, name);
    } finally {
      _deletingCurrentFolder = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _runDeleteCurrentFolder(String folderUrl, String parent, String name) async {
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return;
    // The shared thumbnail cache may live in this very folder (or below it):
    // its setting would then point at a path that no longer exists, so it is
    // dropped with the folder. A folder *inside* the cache mirror is ordinary
    // data of the cache and can be deleted like any other.
    final cacheFolder = settings.cloudThumbnailCacheFolderUrl;
    final cacheKey = cacheFolder == null || cacheFolder.isEmpty ? null : CloudSettings.cloudFolderKey(cacheFolder);
    final folderKey = CloudSettings.cloudFolderKey(folderUrl);
    final removesCacheFolder = cacheKey != null && (cacheKey == folderKey || cacheKey.startsWith(folderKey));

    // The next folder is chosen before anything is removed: it is the sibling
    // after this one in the parent's listing. That listing is also what the
    // prefetch of the next folder needs, and a failure to read it must not stop
    // the deletion.
    final next = _nextSiblingIn(await _siblingFoldersFor(parent), folderUrl);
    if (!mounted) return;
    // the files the page knows about, before the folder is gone
    final uris = _media.value.map((e) => e.uri).toList();
    // The next folder is listed while the deletion request runs, so opening it
    // afterwards does not wait for its own listing: the point of the action is
    // to work through a run of folders without a pause between each.
    final prefetch = next == null ? null : _startPrefetchOf(next.url);

    final dialogContext = await _showDeletingDialog(name);
    var failed = false;
    Object? failure;
    try {
      await client.delete(folderUrl);
    } catch (error) {
      failed = true;
      failure = error;
    } finally {
      // closed here, before the early return below: popping from a `finally`
      // that runs after a `return` in `catch` would leave the dialog open
      if (dialogContext != null && dialogContext.mounted) Navigator.of(dialogContext).pop();
    }
    if (!mounted) return;
    if (failed) {
      _showMessage('${context.l10n.cloudDeleteFailed}: ${cloudErrorText(failure!)}', type: FeedbackType.warn);
      return;
    }

    // The folder is gone from the source. Everything the page and the
    // settings remember about it (and about the files below it) follows here,
    // while the remote frames and sprite sheets are cleaned in the background:
    // `removeFolder` deletes the whole mirrored subtree (thumbnail and sprite
    // sheets of every video it held) with one recursive DELETE, and the local
    // copies are dropped for the files this session knew. Waiting for the
    // cache server would hold the switch to the next folder for its timeout.
    _forgetLocalFolder(folderUrl, uris);
    // The parent's cached listing still holds the deleted folder: drop it
    // there too, so going back shows the parent without it (and without a
    // listing), and the sibling list the over-scroll gesture uses does not
    // offer a folder that is gone.
    final parentKey = _asFolderUrl(parent);
    final parentSnapshot = _folderSnapshots[parentKey];
    final parentFolders = _folderLists[parentKey] ?? parentSnapshot?.folders;
    if (parentFolders != null) {
      final remaining = parentFolders.where((folder) => !_sameFolder(folder.url, folderUrl)).toList();
      if (parentSnapshot != null) {
        _rememberSnapshot(parent, _FolderSnapshot(remaining, parentSnapshot.media));
        // the parent's own progress ("opened/total") follows its folder count;
        // without a snapshot of it the count is all that is known, and the
        // stored totals are left alone rather than reset by a zero
        settings.recordCloudFolder(
          parent,
          imageCount: parentSnapshot.media.where((e) => e.isImage).length,
          folderCount: remaining.length,
        );
      } else {
        _rememberFolderList(parent, remaining);
      }
    }
    _cacheCleanup = _cacheCleanup
        .then((_) async {
          await cloudMediaCache.removeFolder(folderUrl);
          if (uris.isNotEmpty) await evictCloudThumbnailLocalForUris(uris);
        })
        .catchError((Object error) {
          purerLog.warn(PurerLogCategory.cache, '清理已删除文件夹的缓存失败 error=$error');
        });

    // The navigation stores this folder's scroll offset on its way out, so
    // the settings entries of the subtree go after it: progress, the
    // "opened" marks, the per-folder layout/rate and the per-file entries.
    //
    // Waiting for the prefetch is usually free (it started together with the
    // DELETE); the cap only keeps a slow server from holding the switch, in
    // which case the folder opens with its own listing instead.
    if (prefetch != null) await prefetch.timeout(const Duration(seconds: 8), onTimeout: () {});
    if (!mounted) return;
    final target = next?.url ?? parent;
    // a lateral move is not a level deeper, so going back returns to the
    // parent's folder list rather than to the deleted folder's position
    _navigateTo(target, lateral: next != null && _parentOf(target) == parent);
    // the navigation already replaced this folder's stop in the trail (or
    // moved to the parent, leaving it behind): purge drops whatever is left
    // of the subtree, its cached listings included
    _purgeFolderSubtree(folderUrl);
    settings.forgetCloudSubtree(folderUrl);
    if (removesCacheFolder) {
      // the mirror root was inside the deleted folder: nothing is mirrored
      // any more, so the setting has to be chosen again
      settings.cloudThumbnailCacheFolderUrl = null;
      cloudMediaCache.reset();
      purerLog.info(PurerLogCategory.cache, '共用缓存文件夹随文件夹一起删除 ${PurerLog.redactUrl(folderUrl)}');
    }
    _showMessage(context.l10n.cloudDeleteDone(1, 0));
  }

  // Lists the folders of a parent, reusing the memoized sibling list and the
  // request `_primeSiblings` may already have in flight, so the next folder is
  // known without a second listing. A failure answers an empty list: the
  // deletion itself does not depend on it.
  Future<List<CloudResource>> _siblingFoldersFor(String parent) async {
    final known = _folderLists[_asFolderUrl(parent)];
    if (known != null) return known;
    final priming = _siblingPrime;
    if (priming != null) {
      await priming;
      if (!mounted) return const [];
      final primed = _folderLists[_asFolderUrl(parent)];
      if (primed != null) return primed;
    }
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return const [];
    try {
      final resources = await client.list(parent);
      if (!mounted) return const [];
      final folders = resources.where((r) => r.isCollection).toList();
      _rememberFolderList(parent, folders);
      return folders;
    } catch (error) {
      purerLog.warn(PurerLogCategory.network, '读取上级文件夹失败 ${PurerLog.redactUrl(parent)} error=$error');
      return const [];
    }
  }

  // Lists a folder in the background and remembers the listing, unless that
  // folder is already known or being listed. Its first screen is not warmed:
  // `_prefetchFolder` only does that when the folder is the next sibling of the
  // folder on screen, which is not the case before the switch. The request is
  // returned so the caller can wait for the listing it is about to open.
  Future<void>? _startPrefetchOf(String url) {
    final key = _asFolderUrl(url);
    if (_folderSnapshots.containsKey(key)) return null;
    final inFlight = _prefetchFutures[key];
    if (inFlight != null) return inFlight;
    final client = cloudRegistry.clientForServer(widget.server);
    if (client == null) return null;
    late final Future<void> future;
    future = () async {
      try {
        final resources = await client.list(key);
        if (!mounted) return;
        _rememberSnapshot(key, _snapshotFrom(resources));
      } catch (error) {
        // best effort: the folder opens with its own listing instead
        purerLog.warn(PurerLogCategory.network, '预取文件夹失败 ${PurerLog.redactUrl(key)} error=$error');
      }
    }();
    _prefetchFutures[key] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_prefetchFutures[key], future)) _prefetchFutures.remove(key);
      }),
    );
    return future;
  }

  // The sibling that takes the deleted folder's place: the next one in the
  // order the folder rows are shown in, or null when it was the last one.
  CloudResource? _nextSiblingIn(List<CloudResource> siblings, String folderUrl) {
    if (siblings.length < 2) return null;
    final sorted = _sortedSiblingsFor(siblings, descending: settings.cloudSort == 'nameDesc');
    final index = sorted.indexWhere((folder) => _sameFolder(folder.url, folderUrl));
    if (index < 0) return null;
    final hideCompleted = settings.cloudHideCompletedFolders;
    for (var i = index + 1; i < sorted.length; i++) {
      final folder = sorted[i];
      if (hideCompleted && settings.cloudFolderProgressComplete(folder.url)) continue;
      return folder;
    }
    return null;
  }

  // Shows a modal "deleting" dialog and returns its context once it is on
  // screen, so the caller can close it. There is no cancel button: a DELETE
  // that was already sent cannot be taken back, and the dialog exists only to
  // keep the page from looking frozen.
  Future<BuildContext?> _showDeletingDialog(String name) async {
    BuildContext? dialogContext;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) {
          dialogContext = context;
          return PopScope(
            canPop: false,
            child: AlertDialog(
              content: Row(
                children: [
                  const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  const SizedBox(width: 16),
                  Expanded(child: Text(context.l10n.cloudDeleteCurrentFolderBusy(name))),
                ],
              ),
            ),
          );
        },
      ),
    );
    // the route builds on the next frame: without this the caller would get a
    // null context and could never close it
    await WidgetsBinding.instance.endOfFrame;
    return dialogContext;
  }

  // Drops what the page remembers about a deleted folder and everything below
  // it: the sibling lists keyed under it and the in-memory sprite and aspect
  // knowledge of the files it held. `_purgeFolderSubtree` only walks the
  // snapshots, which misses a folder that was never opened in this session.
  void _forgetLocalFolder(String folderUrl, List<String> uris) {
    final prefix = _asFolderUrl(folderUrl);
    _folderLists.removeWhere((key, _) => key.startsWith(prefix));
    _siblingSortSource = null;
    _spriteUris.removeWhere((uri) => uri.startsWith(prefix));
    _knownSpriteUris.removeWhere((uri) => uri.startsWith(prefix));
    for (final uri in uris) {
      _aspects.remove(uri);
      _loadedImageUris.remove(uri);
    }
    // a prefetch of the folder being deleted is pointless now
    final prefetchUrl = _prefetchUrl;
    if (prefetchUrl != null && _asFolderUrl(prefetchUrl).startsWith(prefix)) _endPrefetch();
  }

  // same local/settings cleanup as `_removeFolder`, for a bulk deletion
  void _removeMultipleFolders(Iterable<CloudResource> folders) {
    if (!mounted) return;
    final list = folders.toList();
    if (list.isEmpty) return;
    final urls = list.map((folder) => folder.url).toSet();
    final url = _currentUrl;
    final remaining = _folders.value.where((folder) => !urls.contains(folder.url)).toList();
    final media = _media.value;
    _folders.value = remaining;
    _rememberSnapshot(url, _FolderSnapshot(remaining, media));
    settings.recordCloudFolder(
      url,
      imageCount: media.where((e) => e.isImage).length,
      folderCount: remaining.length,
    );
    for (final folder in list) {
      settings.forgetCloudFolder(folder.url);
      final key = _asFolderUrl(folder.url);
      final removedSnapshot = _folderSnapshots.remove(key);
      if (removedSnapshot != null) {
        _snapshotEntryCount -= removedSnapshot.folders.length + removedSnapshot.media.length;
        _forgetSnapshotKeys(removedSnapshot);
      }
      _folderLists.remove(key);
    }
    setState(() {});
  }

  void _removeFolder(CloudResource folder) {
    if (!mounted) return;
    final url = _currentUrl;
    final folders = _folders.value.where((f) => f.url != folder.url).toList();
    final media = _media.value;
    _folders.value = folders;
    _rememberSnapshot(url, _FolderSnapshot(folders, media));
    settings.recordCloudFolder(
      url,
      imageCount: media.where((e) => e.isImage).length,
      folderCount: folders.length,
    );
    settings.forgetCloudFolder(folder.url);
    final key = _asFolderUrl(folder.url);
    final removedSnapshot = _folderSnapshots.remove(key);
    if (removedSnapshot != null) {
      _snapshotEntryCount -= removedSnapshot.folders.length + removedSnapshot.media.length;
      _forgetSnapshotKeys(removedSnapshot);
    }
    _folderLists.remove(key);
    setState(() {});
  }

  // a compact JSON backup of the folder progress, so reinstalling the app does
  // not lose which pictures have already been seen
  Future<void> _exportProgress() async {
    final json = settings.exportCloudFolderStats();
    final bytes = utf8.encode(const JsonEncoder.withIndent('  ').convert(json));
    final basename = 'purer-progress-${DateTime.now().millisecondsSinceEpoch}';
    final result = await storageService.createFile(basename: basename, mimeType: MimeTypes.json, bytes: bytes);
    if (!mounted) return;
    if (result == true) {
      _showMessage(context.l10n.genericSuccessFeedback);
    } else if (result == false) {
      _showMessage(context.l10n.genericFailureFeedback, type: FeedbackType.warn);
    }
  }

  Future<void> _clearProgress() async {
    if (!await _confirm(title: context.l10n.cloudClearProgress, message: context.l10n.cloudClearProgressConfirmation) || !mounted) return;
    settings.clearCloudFolderProgress();
    setState(() {});
    _showMessage(context.l10n.genericSuccessFeedback);
  }

  Future<void> _importProgress() async {
    final bytes = await storageService.openFile();
    if (!mounted || bytes.isEmpty) return;
    try {
      final count = settings.importCloudFolderStats(jsonDecode(utf8.decode(bytes)));
      if (count > 0) {
        _showMessage(context.l10n.cloudProgressImported(count));
        if (mounted) setState(() {});
      } else {
        _showMessage(context.l10n.genericFailureFeedback, type: FeedbackType.warn);
      }
    } catch (_) {
      _showMessage(context.l10n.genericFailureFeedback, type: FeedbackType.warn);
    }
  }

  // stops extracting the thumbnails of a folder that is no longer on screen,
  // after a short grace period so an accidental tap does not lose progress
  void _abandonThumbnailsSoon(Iterable<String> uris) {
    final list = uris.toList();
    if (list.isEmpty) return;
    _abandonTimer?.cancel();
    _abandonTimer = Timer(const Duration(seconds: 3), () {
      _abandonTimer = null;
      abandonCloudVideoThumbnails(list);
    });
  }

  // Real ratio of an entry, in the order: learned in this session, persisted
  // from an earlier decode, carried by the listing, placeholder.
  //
  // The persisted dimensions used to be skipped, so a folder opened a second
  // time still laid out with 1.0 / 16:9 squares and reflowed the whole mosaic
  // as the thumbnails arrived. `cloudImageDimensions` is a map lookup on a
  // cached map, so asking here is cheap even for a folder with thousands of
  // entries.
  double _aspectOf(PurerEntry entry) {
    final cached = _aspects[entry.uri];
    if (cached != null) return cached.clamp(0.35, 2.6);
    final stored = settings.cloudImageDimensions(entry.uri);
    if (stored != null && stored.$1 > 0 && stored.$2 > 0) {
      return (stored.$1 / stored.$2).clamp(0.35, 2.6);
    }
    if (entry.width > 0 && entry.height > 0) {
      return (entry.width / entry.height).clamp(0.35, 2.6);
    }
    return (entry.isVideo ? (16 / 9) : 1.0).clamp(0.35, 2.6);
  }

  void _onScaleStart(ScaleStartDetails details) {
    if (_magnifying || _selectionMode) return;
    _scaleStartColumns = _liveColumns ?? settings.cloudColumns;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    if (_magnifying || _selectionMode) return;
    if (details.pointerCount < 2) return;
    final scale = details.scale;
    if (scale <= 0) return;
    final columns = (_scaleStartColumns / scale).clamp(CloudSettings.minCloudColumns, CloudSettings.maxCloudColumns);
    // quarter-column steps: a continuous value rebuilt the whole mosaic (and
    // recomputed every row) on each frame of the gesture
    final stepped = (columns * 4).roundToDouble() / 4;
    if (stepped == _liveColumns) return;
    // only the local layout value changes while the gesture runs: persisting
    // per frame wrote the preference and rebuilt everything dozens of times
    setState(() => _liveColumns = stepped);
  }

  void _onScaleEnd(ScaleEndDetails details) {
    final columns = _liveColumns;
    if (columns == null) return;
    _liveColumns = null;
    settings.cloudColumns = columns;
    if (mounted) setState(() {});
  }

  // Desktop convenience: Ctrl + mouse wheel changes the column count, matching
  // the two-finger pinch the phone uses. Plain wheel keeps scrolling.
  void _onPointerSignal(PointerSignalEvent event) {
    if (!isDesktopPlatform) return;
    if (event is! PointerScrollEvent) return;
    if (!HardwareKeyboard.instance.isControlPressed) return;
    final dy = event.scrollDelta.dy;
    if (dy == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final current = settings.cloudColumns;
      final next = adjustDesktopColumns(current, dy, min: CloudSettings.minCloudColumns, max: CloudSettings.maxCloudColumns);
      if ((next - current).abs() < 0.001) return;
      settings.cloudColumns = next;
      if (mounted) setState(() {});
    });
  }

  static String _mimeForResource(CloudResource resource) => cloudMimeForResource(resource);

  // Loading libmpv takes long enough to be felt between the tap and the first
  // frame. A folder with videos is the first hint that one may be opened, so
  // the library is loaded once the tiles are laid out, not on the tap.
  static bool _videoBackendLoaded = false;

  void _warmUpVideoBackend() {
    if (_videoBackendLoaded) return;
    _videoBackendLoaded = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // off the first paint of the folder, but well before a user can scroll to
      // and tap a video: MediaKit's start-up (libmpv load) then happens during
      // idle time instead of on the tap, which is what made the first video of
      // a session slow to start
      Future.delayed(const Duration(milliseconds: 300), videoControllerFactory.init);
    });
  }

  void _openFolder(CloudResource folder) => _navigateTo(folder.url);

  Future<void> _openEntry(List<PurerEntry> visibleEntries, PurerEntry entry) async {
    if (_selectionMode) {
      _toggleSelectEntry(entry);
      return;
    }
    // the pointer only released the magnifier
    if (_suppressTap) return;
    if (_stopMosaicAutoMotionIfRunning() || _justTerminatedAutoMotion) return;
    if (entry.isVideo) {
      // remember that this video was opened, and where we stopped watching
      setState(() => settings.markCloudVisited(entry.uri));
      // the player resolves its own stream (a native 115/UC service has to ask
      // for a direct link first, and the link only holds right before playback)
      await Navigator.push(
        context,
        MaterialPageRoute(
          settings: const RouteSettings(name: CloudVideoPage.routeName),
          builder: (context) => CloudVideoPage(entry: entry, storageUri: entry.uri),
        ),
      );
      if (mounted) setState(() {});
      return;
    }
    // the viewer offers the next album: make sure its parent listing is known
    // even in a layout/deep link that never primed siblings
    _primeSiblingsForViewer();
    final index = visibleEntries.indexOf(entry);
    final images = visibleEntries.where((e) => e.isImage).toList();
    final imageIndex = images.indexOf(entry);
    if (index < 0 || images.isEmpty || imageIndex < 0) return;
    final resultUrl = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        settings: const RouteSettings(name: CloudViewerPage.routeName),
        builder: (context) => CloudViewerPage(
          entries: images,
          initialIndex: imageIndex,
          currentFolderUrl: _currentUrl,
          getNextFolder: _nextFolderInParent,
          loadFolderImages: _loadFolderImages,
          onFolderChanged: (newUrl) {
            _navigateTo(newUrl, lateral: true);
          },
        ),
      ),
    );
    if (mounted && resultUrl != null && !_sameFolder(resultUrl, _currentUrl)) {
      _navigateTo(resultUrl, lateral: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget content = PurerScaffold(
      body: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: _onPointerSignal,
        onPointerDown: _onMosaicPointerDown,
        onPointerMove: _onMosaicPointerMove,
        onPointerUp: _onMosaicPointerUp,
        onPointerCancel: _onMosaicPointerUp,
        child: Stack(
          children: [
            ValueListenableBuilder<_LoadState>(
              valueListenable: _state,
              builder: (context, state, child) {
                return ValueListenableBuilder<List<CloudResource>>(
                  valueListenable: _folders,
                  builder: (context, folders, child) {
                    return ValueListenableBuilder<List<PurerEntry>>(
                      valueListenable: _media,
                      builder: (context, media, child) => _buildScrollView(context, state: state, folders: folders, media: media),
                    );
                  },
                );
              },
            ),
            _NextFolderHint(folder: _nextFolder, progress: _nextFolderProgress),
            if (_magnifying)
              FullscreenZoomMagnifier(
                positionNotifier: _magnifierPosition,
                scale: settings.cloudMosaicMagnifierScale,
              ),
          ],
        ),
      ),
    );
    return PopScope(
      // in selection mode, back first leaves the selection instead of the folder
      canPop: _trailIndex <= 0 && !_selectionMode,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_selectionMode) {
          _exitSelectionMode();
        } else {
          _goBack();
        }
      },
      child: content,
    );
  }

  Widget _buildScrollView(BuildContext context, {required _LoadState state, required List<CloudResource> folders, required List<PurerEntry> media}) {
    final committedColumns = context.select<Settings, double>((s) => s.cloudColumns);
    final columns = _liveColumns ?? committedColumns;
    final mediaFilter = context.select<Settings, String>((s) => s.cloudMediaFilter);
    final showNames = context.select<Settings, bool>((s) => s.cloudShowNames);
    final showSizes = context.select<Settings, bool>((s) => s.cloudShowSizes);
    final showDimensions = context.select<Settings, bool>((s) => s.cloudShowDimensions);
    final immersiveEnabled = context.select<Settings, bool>((s) => s.cloudImmersive);
    // a folder holding only videos (or the "videos only" filter) uses the video
    // default layout, everything else the image default
    final videoMode = _isVideoMode(media, mediaFilter);
    final layout = context.select<Settings, String>((s) => s.cloudLayoutFor(_currentUrl, video: videoMode));
    final topInset = MediaQuery.paddingOf(context).top;
    final headerHeight = topInset + kToolbarHeight + CloudBrowserPage.addressBarHeight;
    // the playback band only depends on the list and the viewport: publishing
    // it from an unconditional post-frame callback on every build was pure
    // overhead. Scrolling updates it directly; here it only has to follow a
    // change of the list, the layout or the viewport size.
    final bandSignature = Object.hash(media.length, layout, settings.cloudMosaicScrollDirection, settings.cloudSpritePlaybackZone, MediaQuery.sizeOf(context), topInset);
    if (bandSignature != _spriteBandSignature) {
      _spriteBandSignature = bandSignature;
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateSpritePlaybackBand());
    }

    final sort = context.select<Settings, String>((s) => s.cloudSort);
    // folders only have a name: keep them name-sorted whatever the media sort
    final folderDescending = sort == 'nameDesc';
    final hideCompleted = context.select<Settings, bool>((s) => s.cloudHideCompletedFolders);

    final allSortedFolders = _sortedFoldersFor(folders, descending: folderDescending);
    final sortedFolders = hideCompleted ? allSortedFolders.where((f) => !settings.cloudFolderProgressComplete(f.url)).toList() : allSortedFolders;
    final sortedVisible = _sortedMediaFor(media, mediaFilter, sort);

    final isHorizontalMosaic = layout == 'mosaic' && settings.cloudMosaicScrollDirection == 'horizontal';
    final List<Widget> contentSlivers;
    if (state == _LoadState.loading) {
      contentSlivers = [const SliverFillRemaining(hasScrollBody: false, child: Center(child: CircularProgressIndicator()))];
    } else if (state == _LoadState.error) {
      contentSlivers = [
        SliverFillRemaining(
          hasScrollBody: false,
          child: ValueListenableBuilder<String>(
            valueListenable: _error,
            builder: (context, error, child) => EmptyContent(
              icon: AIcons.error,
              text: '${context.l10n.webdavLoadError}\n$error',
              bottom: Padding(
                padding: const EdgeInsets.only(top: 16),
                child: OutlinedButton(onPressed: _fetch, child: Text(context.l10n.webdavRefresh)),
              ),
            ),
          ),
        ),
      ];
    } else if (sortedFolders.isEmpty && sortedVisible.isEmpty) {
      if (hideCompleted && allSortedFolders.isNotEmpty) {
        contentSlivers = [
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyContent(
              icon: Icons.filter_alt,
              text: context.l10n.cloudAllCompletedHidden,
              bottom: Padding(
                padding: const EdgeInsets.only(top: 16),
                child: TextButton(
                  onPressed: () => settings.cloudHideCompletedFolders = false,
                  child: Text(context.l10n.cloudShowCompletedFolders),
                ),
              ),
            ),
          ),
        ];
      } else {
        contentSlivers = [
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyContent(icon: AIcons.folder, text: context.l10n.webdavEmptyFolder),
          ),
        ];
      }
    } else {
      contentSlivers = [
        if (sortedFolders.isNotEmpty) _buildFolderSliver(context, sortedFolders),
        if (sortedVisible.isNotEmpty)
          // the horizontal mosaic returns its own layout before reaching this
          // list, so only the vertical arrangement is needed here
          if (layout == 'mosaic')
            ..._buildMosaicSlivers(context, sortedVisible, columns, showNames, showSizes, showDimensions)
          else if (layout == 'list')
            _buildListSliver(context, sortedVisible, showNames, showSizes, showDimensions)
          else
            _buildGridSliver(context, sortedVisible, columns, showNames, showSizes, showDimensions),
        const SliverToBoxAdapter(child: SizedBox(height: 8)),
      ];
    }

    if (isHorizontalMosaic && state == _LoadState.ready && sortedVisible.isNotEmpty) {
      // only the images follow the configured direction: the folders keep a
      // normal vertical list above them (they used to scroll sideways too)
      final viewport = MediaQuery.sizeOf(context);
      final folderRowExtent = _folderRowExtent(context);
      final folderHeight = math.min(sortedFolders.length * folderRowExtent, viewport.height * .3);
      return Column(
        children: [
          // the fixed bar has no sliver to scroll away: collapse it like the
          // sliver app bar of the other layouts
          ClipRect(
            child: AnimatedAlign(
              alignment: Alignment.topCenter,
              heightFactor: _immersive ? 0 : 1,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
              child: _buildFixedAppBar(context, immersiveEnabled, videoMode, layout: layout),
            ),
          ),
          if (sortedFolders.isNotEmpty)
            SizedBox(
              height: folderHeight,
              child: ListView.builder(
                padding: EdgeInsets.zero,
                // the same fixed row height as the folder sliver, so the rows
                // are not clipped by the height computed above
                itemExtent: folderRowExtent,
                itemCount: sortedFolders.length,
                itemBuilder: (context, index) => _buildFolderTile(context, sortedFolders[index], showDivider: index > 0),
              ),
            ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => NotificationListener<ScrollNotification>(
                onNotification: _onScrollNotification,
                // no RefreshIndicator: a vertical pull cannot be recognized
                // by a horizontally scrolling list, so the app bar's refresh
                // action is the way to reload this folder
                child: Scrollbar(
                  controller: _scrollController,
                  child: HorizontalMouseWheel(
                    controller: _scrollController,
                    child: CustomScrollView(
                      key: ValueKey<int>(_scrollGeneration),
                      controller: _scrollController,
                      scrollDirection: Axis.horizontal,
                      physics: _magnifying ? const NeverScrollableScrollPhysics() : _LockedScrollPhysics(isLocked: () => _magnifying),
                      scrollCacheExtent: const ScrollCacheExtent.viewport(.5),
                      slivers: [
                        ..._buildHorizontalMosaicSlivers(
                          context,
                          sortedVisible,
                          columns,
                          showNames,
                          showSizes,
                          showDimensions,
                          height: math.max(constraints.maxHeight, 120),
                        ),
                        // landscape notches/rounded corners sit on the sides
                        SliverPadding(padding: EdgeInsets.only(right: MediaQuery.paddingOf(context).right)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    // the page-level Listener already counts pointers in every layout;
    // counting them again here made a single finger look like a pinch
    return RawGestureDetector(
      gestures: {
        EagerScaleGestureRecognizer: GestureRecognizerFactoryWithHandlers<EagerScaleGestureRecognizer>(
          () => EagerScaleGestureRecognizer(debugOwner: this),
          (instance) {
            instance
              ..onStart = _onScaleStart
              ..onUpdate = _onScaleUpdate
              ..onEnd = _onScaleEnd;
          },
        ),
      },
      child: DraggableScrollbar(
        // follow the theme instead of a hard-coded white thumb, which was
        // nearly invisible on a light theme
        backgroundColor: Theme.of(context).colorScheme.primary,
        scrollThumbSize: PurerScrollThumb.thumbSize,
        scrollThumbBuilder: PurerScrollThumb.builder(
          height: PurerScrollThumb.thumbHeight,
          backgroundColor: Theme.of(context).colorScheme.primary,
        ),
        controller: _scrollController,
        // in immersive mode the bar still has to start below the floating
        // toolbar buttons, which no longer occupy a sliver
        padding: EdgeInsets.only(top: immersiveEnabled ? MediaQuery.paddingOf(context).top + kToolbarHeight : headerHeight),
        labelTextBuilder: (offsetY) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(_folderName, style: const TextStyle(color: Colors.black87)),
        ),
        crumbTextBuilder: (label) => const SizedBox.shrink(),
        child: RefreshIndicator(
          // refresh keeps the current tiles (and their image providers) in
          // place: clearing them made every video frame look regenerated
          onRefresh: () => _fetch(keepContent: true),
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: CustomScrollView(
              // a new position per folder, created at that folder's saved
              // offset instead of starting at the top and jumping
              key: ValueKey<int>(_scrollGeneration),
              controller: _scrollController,
              physics: _magnifying ? const NeverScrollableScrollPhysics() : _LockedScrollPhysics(isLocked: () => _magnifying),
              // build half a screen ahead: every remote thumbnail is a full
              // download, and preloading a whole extra screen queued dozens of
              // files the user may never look at, delaying the visible ones
              // and the next folder's listing
              scrollCacheExtent: layout == 'mosaic' || layout == 'grid' ? const ScrollCacheExtent.viewport(.5) : const ScrollCacheExtent.pixels(800),
              slivers: [
                _buildAppBar(context, immersiveEnabled, videoMode, layout: layout),
                ...contentSlivers,
                // the last row must clear the system navigation bar
                SliverPadding(padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // the first three interaction buttons (auto motion toggles and the
  // "completed" filter), kept on the left when full screen is enabled
  List<Widget> _buildLeftAppBarActions(BuildContext context, String layout) {
    // auto scroll / page flip only make sense when the folder actually holds
    // images to move through (a folder of subfolders or videos does not)
    final hasImages = _media.value.any((e) => e.isImage);
    return [
      // the back arrow used to sit in the address bar below; moving it into the
      // toolbar puts the folder navigation next to the other actions
      IconButton(
        tooltip: MaterialLocalizations.of(context).backButtonTooltip,
        icon: const Icon(Icons.arrow_back_ios_new, size: 20),
        onPressed: _trailIndex > 0 ? _goBack : () => Navigator.maybePop(context),
      ),
      if (layout == 'mosaic' && hasImages) ...[
        ValueListenableBuilder<bool>(
          valueListenable: _autoScrollingNotifier,
          builder: (context, autoScrolling, child) => IconButton(
            tooltip: context.l10n.cloudViewerAutoScroll,
            color: autoScrolling ? Theme.of(context).colorScheme.primary : null,
            icon: Icon(autoScrolling ? Icons.pause_circle_filled : Icons.play_circle_outline),
            onPressed: _toggleMosaicAutoScroll,
          ),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: _autoFlippingNotifier,
          builder: (context, autoFlipping, child) => IconButton(
            tooltip: context.l10n.cloudViewerAutoPageFlip,
            color: autoFlipping ? Theme.of(context).colorScheme.primary : null,
            icon: Icon(autoFlipping ? Icons.auto_stories : Icons.auto_stories_outlined),
            onPressed: _toggleMosaicAutoPageFlip,
          ),
        ),
      ],
      IconButton(
        isSelected: settings.cloudHideCompletedFolders,
        tooltip: context.l10n.cloudHideCompletedFolders,
        icon: const Icon(Icons.filter_alt_outlined),
        selectedIcon: const Icon(Icons.filter_alt),
        onPressed: () => settings.cloudHideCompletedFolders = !settings.cloudHideCompletedFolders,
      ),
    ];
  }

  // selection and the view options, kept on the right in every mode
  List<Widget> _buildRightAppBarActions(BuildContext context, bool videoMode, String layout) {
    return [
      IconButton(
        tooltip: context.l10n.webdavRefresh,
        icon: const Icon(Icons.refresh),
        onPressed: () => _fetch(keepContent: true),
      ),
      IconButton(
        tooltip: context.l10n.cloudBatchSelect,
        icon: const Icon(Icons.checklist_rounded),
        onPressed: _startSelectionMode,
      ),
      IconButton(
        tooltip: context.l10n.webdavViewOptions,
        icon: const Icon(Icons.settings_outlined),
        // The sheet keeps a folder URL for its keys but reads the folder it
        // acts on through `currentUrl`: a change made while the sheet is up can
        // never land on the folder that had silently become the previous one.
        onPressed: () async {
          await showCloudViewOptions(
            context,
            url: _currentUrl,
            currentUrl: () => _currentUrl,
            video: videoMode,
            onRebuildThumbnails: _rebuildThumbnails,
            onExportProgress: _exportProgress,
            onImportProgress: _importProgress,
            onClearProgress: _clearProgress,
            onLoadSprites: _loadSpritesNow,
          );
          // the sheet is a modal route, so the auto motion paused itself while
          // it was up: resume as soon as it is gone instead of waiting for the
          // paused-state re-check
          if (!mounted) return;
          _resumeAutoMotion();
        },
      ),
    ];
  }

  List<Widget> _buildSelectionActions(BuildContext context) {
    final visible = _visibleMedia;
    final folders = _visibleFolders;
    final allVisibleSelected = (visible.isEmpty || visible.every(_selectedEntries.contains)) && (folders.isEmpty || folders.every(_selectedFolders.contains)) && (visible.isNotEmpty || folders.isNotEmpty);
    // moving/renaming a folder involves its mirror subtree as well: those
    // actions stay limited to files, deletion handles both
    final filesOnly = _selectedFolders.isEmpty;
    return [
      IconButton(
        tooltip: context.l10n.menuActionSelectAll,
        icon: Icon(allVisibleSelected ? Icons.deselect : Icons.select_all),
        onPressed: visible.isEmpty && folders.isEmpty ? null : _toggleSelectAll,
      ),
      IconButton(
        tooltip: context.l10n.entryActionMove,
        icon: const Icon(Icons.drive_file_move_outline),
        onPressed: filesOnly && _selectedEntries.isNotEmpty ? _moveSelectedEntries : null,
      ),
      IconButton(
        tooltip: context.l10n.entryActionRename,
        icon: const Icon(Icons.drive_file_rename_outline),
        onPressed: filesOnly && _selectedEntries.length == 1 ? _renameSelectedEntry : null,
      ),
      IconButton(
        tooltip: context.l10n.entryActionDelete,
        icon: const Icon(Icons.delete_outline),
        onPressed: _selectionCount == 0 ? null : _deleteSelectedEntries,
      ),
      PopupMenuButton<String>(
        tooltip: context.l10n.cloudMoreActions,
        icon: const Icon(Icons.more_vert),
        onSelected: (value) {
          switch (value) {
            case 'regenerate':
              _regenerateSelectedThumbnails();
            case 'copy':
              _copySelectedLinks();
          }
        },
        itemBuilder: (context) => [
          PopupMenuItem(
            value: 'regenerate',
            enabled: _selectedEntries.any((e) => e.isVideo),
            child: Text(context.l10n.cloudBatchRegenerate),
          ),
          PopupMenuItem(
            value: 'copy',
            enabled: _selectionCount > 0,
            child: Text(context.l10n.cloudCopySelectedLinks),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildAppBarActions(BuildContext context, bool videoMode, String layout) => [
    ..._buildLeftAppBarActions(context, layout),
    ..._buildRightAppBarActions(context, videoMode, layout),
  ];

  static const double _appBarActionWidth = 48;

  // when the system status bar is hidden, the toolbar also moves to the very
  // top and its leading area holds the first interaction buttons
  List<Widget> _appBarLeadingActions(BuildContext context, String layout, {required bool splitActions}) {
    if (_selectionMode) return [IconButton(icon: const Icon(Icons.close), onPressed: _exitSelectionMode)];
    if (!splitActions) return const [];
    return _buildLeftAppBarActions(context, layout);
  }

  Widget _buildFixedAppBar(BuildContext context, bool immersiveEnabled, bool videoMode, {required String layout}) {
    final fullScreen = settings.hideSystemStatusBar;
    final splitActions = fullScreen && !_selectionMode;
    final leadingActions = _appBarLeadingActions(context, layout, splitActions: splitActions);
    final actions = _selectionMode ? _buildSelectionActions(context) : (splitActions ? _buildRightAppBarActions(context, videoMode, layout) : _buildAppBarActions(context, videoMode, layout));
    return AppBar(
      primary: true,
      automaticallyImplyLeading: false,
      // the folder name is redundant with the address bar, and there is no
      // drawer in this app: no leading button, no title while browsing
      leading: leadingActions.isEmpty ? null : Row(mainAxisSize: MainAxisSize.min, children: leadingActions),
      leadingWidth: leadingActions.isEmpty ? null : (_selectionMode ? kToolbarHeight : leadingActions.length * _appBarActionWidth),
      title: _selectionMode ? Text(context.l10n.cloudSelectedCount(_selectionCount)) : null,
      actions: actions,
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(CloudBrowserPage.addressBarHeight),
        child: _buildAddressBar(context),
      ),
    );
  }

  Widget _buildAppBar(BuildContext context, bool immersiveEnabled, bool videoMode, {required String layout}) {
    final fullScreen = settings.hideSystemStatusBar;
    final splitActions = fullScreen && !_selectionMode;
    final leadingActions = _appBarLeadingActions(context, layout, splitActions: splitActions);
    final actions = _selectionMode ? _buildSelectionActions(context) : (splitActions ? _buildRightAppBarActions(context, videoMode, layout) : _buildAppBarActions(context, videoMode, layout));
    return SliverAppBar(
      primary: true,
      pinned: !immersiveEnabled,
      floating: immersiveEnabled,
      snap: immersiveEnabled,
      automaticallyImplyLeading: false,
      leading: leadingActions.isEmpty ? null : Row(mainAxisSize: MainAxisSize.min, children: leadingActions),
      leadingWidth: leadingActions.isEmpty ? null : (_selectionMode ? kToolbarHeight : leadingActions.length * _appBarActionWidth),
      title: _selectionMode ? Text(context.l10n.cloudSelectedCount(_selectionCount)) : null,
      actions: actions,
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(CloudBrowserPage.addressBarHeight),
        child: _buildAddressBar(context),
      ),
    );
  }

  Widget _buildAddressBar(BuildContext context) {
    // the trail keeps the folders we went back from, so the address bar can
    // still show that depth and return to any of them without re-listing
    final crumbs = _breadcrumbs(_deepestTrailUrl);
    final entries = <(String, String)>[(context.l10n.webdavRoot, _baseUrl), ...crumbs];
    final currentIndex = entries.indexWhere((crumb) => _sameFolder(crumb.$2, _currentUrl));
    final selected = currentIndex < 0 ? entries.length - 1 : currentIndex;
    final disabledColor = Theme.of(context).disabledColor;
    return SizedBox(
      height: CloudBrowserPage.addressBarHeight,
      child: Row(
        children: [
          // the back arrow and the jump action moved out of this bar: the
          // back arrow is in the toolbar, and a path can still be reached by
          // tapping any breadcrumb
          const SizedBox(width: 4),
          Expanded(
            child: SingleChildScrollView(
              key: _addressViewportKey,
              controller: _addressScrollController,
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  for (var i = 0; i < entries.length; i++) ...[
                    if (i > 0) const Icon(Icons.chevron_right, size: 16),
                    InkWell(
                      key: i == selected ? _currentCrumbKey : null,
                      onTap: i == selected ? null : () => _navigateTo(entries[i].$2),
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        child: Text(
                          entries[i].$1,
                          style: TextStyle(
                            // folders deeper than the current one were reached
                            // before: dimmed, but still tappable to go forward
                            color: i == selected ? Theme.of(context).colorScheme.primary : (i > selected ? disabledColor : null),
                            fontWeight: i == selected ? FontWeight.bold : null,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          // manual sprite playback: step every sheet in the folder one frame
          // back / forward. Only shown while the option is on and the folder
          // has at least one video with a sprite sheet; hidden in selection
          // mode like the delete action.
          if (!_selectionMode && settings.cloudSpriteAnimationEnabled && settings.cloudSpriteManual && _spriteUris.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: context.l10n.cloudSpritePrev,
                    icon: const Icon(Icons.chevron_left, size: 22),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                    onPressed: () => cloudSpriteManualStep.value--,
                  ),
                  IconButton(
                    tooltip: context.l10n.cloudSpriteNext,
                    icon: const Icon(Icons.chevron_right, size: 22),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                    onPressed: () => cloudSpriteManualStep.value++,
                  ),
                ],
              ),
            ),
          // The delete action belongs to the folder named in the bar: it acts on
          // exactly that folder and everything below it. It sits here instead of
          // in the toolbar because the toolbar's action row is already full in
          // the mosaic layout (back, the two auto motions, the filter, refresh,
          // selection and the view options), and one more button would overflow
          // it on a phone. The service root cannot be deleted, so it is hidden
          // there.
          if (!_selectionMode && _parentOf(_currentUrl) != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: IconButton(
                tooltip: context.l10n.cloudDeleteCurrentFolder,
                icon: const Icon(Icons.delete_outline, size: 20),
                // the bar is 42 high: the button keeps the icon's own padding
                // and size instead of the 48 a toolbar button would ask for
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                onPressed: _deletingCurrentFolder ? null : _deleteCurrentFolder,
              ),
            ),
        ],
      ),
    );
  }

  // height of the hairline that separates two folder rows
  static const double _folderDividerHeight = .5;

  // Height a `ListTile` really renders at in the current theme, so the fixed
  // extents below cannot drift away from it. It mirrors the tile's own
  // calculation: the Material height for one or two lines (48/64 when the
  // theme marks its tiles dense), the vertical visual density (desktop
  // platforms are compact) and, at a large system text scale, whatever the
  // ellipsized title/subtitle need - the only case in which a tile renders
  // taller than its Material height.
  static double _listTileExtent(BuildContext context, {required bool twoLine}) {
    final theme = Theme.of(context);
    final dense = theme.listTileTheme.dense ?? false;
    final base = twoLine ? (dense ? 64.0 : 72.0) : (dense ? 48.0 : 56.0);
    // the system scale as a ratio, applied to the line heights the tile lays
    // out: one line of the title, or one of each when a subtitle is possible
    final ratio = MediaQuery.textScalerOf(context).scale(14) / 14;
    final content = (twoLine ? 36.0 : 20.0) * ratio;
    // `ListTile` keeps 4 dp above and below the text
    return math.max(base, content + 8) + theme.visualDensity.baseSizeAdjustment.dy;
  }

  // Folder rows have a fixed extent: a `SliverList` measured each row, so a
  // folder with thousands of subfolders made the scrollbar thumb drift (and
  // the divider, being a `Column` sibling, made every row a different height).
  Widget _buildFolderSliver(BuildContext context, List<CloudResource> folders) {
    return SliverFixedExtentList.builder(
      itemExtent: _folderRowExtent(context),
      itemCount: folders.length,
      itemBuilder: (context, index) => _buildFolderTile(context, folders[index], showDivider: index > 0),
    );
  }

  double _folderRowExtent(BuildContext context) => _listTileExtent(context, twoLine: false) + _folderDividerHeight;

  Widget _buildFolderTile(BuildContext context, CloudResource folder, {bool showDivider = false}) {
    final disabledColor = Theme.of(context).disabledColor;
    final hintColor = Theme.of(context).hintColor;
    // O(1) via the cached lookup; collection URLs may differ by a slash
    final isVisited = settings.isCloudFolderVisited(folder.url);
    final color = isVisited ? disabledColor : null;
    // "loaded/total" for an image folder, "opened/total" for a folder of
    // folders; one level deep, nothing is counted recursively
    final progress = settings.cloudFolderProgressText(folder.url);
    final selected = _selectedFolders.contains(folder);
    final tileExtent = _listTileExtent(context, twoLine: false);
    final keyboardFocused = _desktopFocusedUri == 'folder:${folder.url}';
    final tile = ListTile(
      // the row has a fixed extent: tell the tile, so it lays out at exactly
      // that height instead of centring a shorter tile inside it
      minTileHeight: tileExtent,
      minLeadingWidth: 56,
      selected: _selectionMode && selected,
      tileColor: keyboardFocused ? Theme.of(context).colorScheme.primaryContainer.withValues(alpha: .35) : null,
      leading: _selectionMode
          // a folder takes part in selection exactly like a picture; the row
          // itself toggles too, so the whole width is a target
          // drawing only: the row's onTap toggles, so a tap on the checkbox
          // cannot toggle twice (once here, once by the tile)
          ? IgnorePointer(
              child: Checkbox(value: selected, onChanged: (_) {}),
            )
          : SizedBox(
              width: 56,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(AIcons.folder, color: color),
                  if (progress != null)
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        progress,
                        maxLines: 1,
                        style: TextStyle(fontSize: 10, height: 1.1, color: color ?? hintColor),
                      ),
                    ),
                ],
              ),
            ),
      // a name that wraps made the row grow (and broke the fixed extent): it is
      // ellipsized like every other row of a fixed-height list now
      title: Text(
        folder.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: color),
      ),
      onTap: _selectionMode ? () => _toggleSelectFolder(folder) : () => _openFolder(folder),
      onLongPress: _selectionMode ? () => _toggleSelectFolder(folder) : () => _showFolderActions(folder),
    );
    final interactive = isDesktopPlatform
        ? GestureDetector(
            behavior: HitTestBehavior.opaque,
            onSecondaryTapDown: (details) => unawaited(_showFolderContextMenu(folder, details.globalPosition)),
            child: tile,
          )
        : tile;
    // The hairline is part of the row's extent, not an extra child: the first
    // row keeps its half pixel empty, so every row starts and ends at the same
    // place whether or not it draws a divider.
    return SizedBox(
      height: _folderRowExtent(context),
      child: Column(
        children: [
          SizedBox(
            height: _folderDividerHeight,
            child: showDivider
                ? Divider(
                    height: _folderDividerHeight,
                    thickness: _folderDividerHeight,
                    indent: 72,
                    endIndent: 16,
                    color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: .5),
                  )
                : null,
          ),
          Expanded(key: _keyForUri('folder:${folder.url}'), child: interactive),
        ],
      ),
    );
  }

  // effective layout of the current folder: video default for video-only
  // content, image default otherwise, overridden by a per-folder choice
  static bool _computeVideoMode(List<PurerEntry> media, String filter) => filter == 'video' || (filter == 'all' && media.isNotEmpty && media.every((e) => e.isVideo));

  // memoized: this runs from `_buildScrollView`, `_resolvedLayout` and the
  // scroll handler, and scanning a large folder each time was measurable
  bool _isVideoMode(List<PurerEntry> media, String filter) {
    if (identical(_videoModeSource, media) && _videoModeFilter == filter) return _videoModeCache;
    final result = _computeVideoMode(media, filter);
    _videoModeSource = media;
    _videoModeFilter = filter;
    _videoModeCache = result;
    return result;
  }

  String _resolvedLayout(List<PurerEntry> media) => settings.cloudLayoutFor(_currentUrl, video: _isVideoMode(media, settings.cloudMediaFilter));

  // watch progress (0..1) of a video, or null when unknown
  static double? _progressOf(PurerEntry entry) {
    if (!entry.isVideo) return null;
    final position = settings.cloudVideoPosition(entry.uri);
    final duration = settings.cloudVideoDuration(entry.uri);
    if (position == null || duration == null || duration <= 0) return null;
    return (position / duration).clamp(0.0, 1.0);
  }

  // a thumbnail decoded: remember the aspect ratio for the mosaic layout and,
  // for images, count the picture as loaded in its folder progress
  void _onTileImageInfo(PurerEntry entry, ImageInfo info) {
    final dim = settings.cloudImageDimensions(entry.uri);
    final width = dim?.$1 ?? info.image.width;
    final height = dim?.$2 ?? info.image.height;
    if (width > 0 && height > 0) {
      entry.width = width;
      entry.height = height;
      _onTileAspect(entry.uri, width / height);
    }
    if (entry.isImage) {
      _loadedImageUris.add(entry.uri);
      // drop the oldest half instead of everything: a `clear` also made the
      // pictures still on screen briefly unable to start the magnifier, since
      // their info event will not fire again
      if (_loadedImageUris.length > 20000) {
        _loadedImageUris.removeAll(_loadedImageUris.take(10000).toList());
      }
      settings.markCloudImageLoaded(entry.uri);
    }
  }

  List<PurerEntry> _sortedMediaFor(List<PurerEntry> media, String filter, String sort) {
    // only videos that have a sheet: the answer comes from the mirror listing
    // of this folder, so until it arrives nothing is hidden
    final spriteOnly = settings.cloudSpriteOnly && _spriteIndexUrl == _currentUrl;
    if (identical(_sortedMediaSource, media) && _sortedMediaFilter == filter && _sortedMediaSort == sort && _sortedMediaSpriteOnly == spriteOnly && identical(_sortedMediaSpriteUris, _spriteUris)) {
      return _sortedMediaCache;
    }
    var visible = switch (filter) {
      'image' => media.where((e) => e.isImage).toList(),
      'video' => media.where((e) => e.isVideo).toList(),
      _ => media,
    };
    if (spriteOnly) {
      // images are left alone: the switch is about skipping unscraped videos
      visible = visible.where((e) => !e.isVideo || _spriteUris.contains(e.uri)).toList();
    }
    _sortedMediaSource = media;
    _sortedMediaFilter = filter;
    _sortedMediaSort = sort;
    _sortedMediaSpriteOnly = spriteOnly;
    _sortedMediaSpriteUris = _spriteUris;
    _sortedMediaCache = _sortEntries(visible, sort);
    return _sortedMediaCache;
  }

  List<CloudResource> _sortedFoldersFor(List<CloudResource> folders, {required bool descending}) {
    if (identical(_sortedFolderSource, folders) && _sortedFolderDescending == descending) {
      return _sortedFolderCache;
    }
    _sortedFolderSource = folders;
    _sortedFolderDescending = descending;
    _sortedFolderCache = sortCloudResourcesByName(folders, descending: descending);
    return _sortedFolderCache;
  }

  // The cache key of a mosaic layout: the list identity, the column count, the
  // viewport extent and the thumbnail generation. Any of these is a real layout
  // change (a rebuild discards every learned ratio, so it must not reuse the
  // rows), while a newly learned ratio only invalidates the tail - see
  // `_restartIndexFor`.
  static String _mosaicLayoutKey(List<PurerEntry> entries, double columns, double extent, int generation) => '${identityHashCode(entries)}|$columns|$extent|$generation';

  // Index of the first entry whose ratio differs from the one the cached
  // layout was built with; `entries.length` when nothing changed.
  int _firstAspectChange(List<PurerEntry> entries, List<double> aspects) {
    final count = math.min(entries.length, aspects.length);
    for (var i = 0; i < count; i++) {
      if (_aspectOf(entries[i]) != aspects[i]) return i;
    }
    return count;
  }

  // Index of the cached row/column holding `entryIndex`; that is the first one
  // that may be laid out again. Rows/columns are runs of increasing indices, so
  // the first one whose last index reaches `entryIndex` is the one.
  static int _restartIndexFor(List<(List<int>, double)> rows, int entryIndex) {
    for (var i = 0; i < rows.length; i++) {
      final indices = rows[i].$1;
      if (indices.isNotEmpty && indices.last >= entryIndex) return i;
    }
    return rows.length;
  }

  // Rows of the vertical mosaic. The layout is cached (see `_mosaicLayoutKey`),
  // and a ratio learned while the user looks at it re-lays out only the rows
  // from the first entry that actually changed: freezing the rows above keeps
  // the tiles already on screen exactly where they are, instead of reflowing
  // the whole mosaic every time a thumbnail decodes.
  List<(List<int>, double)> _mosaicRowsFor(List<PurerEntry> entries, double columns, double width) {
    final key = _mosaicLayoutKey(entries, columns, width, _thumbnailGeneration);
    final cached = _mosaicRowsCache;
    final cachedAspects = _mosaicRowsAspects;
    final sameLayout = cached != null && cachedAspects != null && _mosaicRowsKey == key && cachedAspects.length == entries.length;
    if (sameLayout && _mosaicRowsAspectsVersion == _aspectsVersion) return cached;
    var rows = <(List<int>, double)>[];
    var start = 0;
    if (sameLayout) {
      final changed = _firstAspectChange(entries, cachedAspects);
      if (changed >= entries.length) {
        // the version was bumped by an entry this layout does not use
        _mosaicRowsAspectsVersion = _aspectsVersion;
        return cached;
      }
      final restartRow = _restartIndexFor(cached, changed);
      rows = cached.sublist(0, restartRow);
      start = restartRow < cached.length ? cached[restartRow].$1.first : entries.length;
    }
    _layoutMosaicRows(rows, entries, columns: columns, width: width, start: start);
    _mosaicRowsKey = key;
    _mosaicRowsCache = rows;
    _mosaicRowsAspects = [for (final entry in entries) _aspectOf(entry)];
    _mosaicRowsAspectsVersion = _aspectsVersion;
    return rows;
  }

  // Lays out the mosaic rows from `start`, appending to `rows`. Always begins
  // with an empty row, so the tail is exactly what a full pass produces from
  // that entry on. O(entries - start).
  void _layoutMosaicRows(List<(List<int>, double)> rows, List<PurerEntry> entries, {required double columns, required double width, required int start}) {
    final targetHeight = width / columns;
    var items = <int>[];
    var aspectSum = 0.0;
    void flushRow({required bool complete}) {
      if (items.isEmpty) return;
      var height = complete ? width / aspectSum : targetHeight;
      height = height.clamp(48.0, targetHeight * 2.4);
      // the 48 px minimum can make a row of very wide pictures wider than the
      // viewport; scale it back so the Row never overflows
      if (aspectSum * height > width) height = width / aspectSum;
      rows.add((List.of(items), height));
      items = [];
      aspectSum = 0;
    }

    for (var i = start; i < entries.length; i++) {
      final aspect = _aspectOf(entries[i]);
      final nextWidth = (aspectSum + aspect) * targetHeight;
      if (items.isNotEmpty && nextWidth > width) {
        flushRow(complete: true);
      }
      items.add(i);
      aspectSum += aspect;
    }
    flushRow(complete: false);
  }

  // Columns of the horizontal mosaic, with the same cache and the same frozen
  // prefix (a column already on screen must not move sideways either).
  List<(List<int>, double)> _horizontalColsFor(List<PurerEntry> entries, double columns, double height) {
    final key = _mosaicLayoutKey(entries, columns, height, _thumbnailGeneration);
    final cached = _mosaicColsCache;
    final cachedAspects = _mosaicColsAspects;
    final sameLayout = cached != null && cachedAspects != null && _mosaicColsKey == key && cachedAspects.length == entries.length;
    if (sameLayout && _mosaicColsAspectsVersion == _aspectsVersion) return cached;
    var cols = <(List<int>, double)>[];
    var start = 0;
    if (sameLayout) {
      final changed = _firstAspectChange(entries, cachedAspects);
      if (changed >= entries.length) {
        _mosaicColsAspectsVersion = _aspectsVersion;
        return cached;
      }
      final restartCol = _restartIndexFor(cached, changed);
      cols = cached.sublist(0, restartCol);
      start = restartCol < cached.length ? cached[restartCol].$1.first : entries.length;
    }
    _layoutMosaicCols(cols, entries, columns: columns, height: height, start: start);
    _mosaicColsKey = key;
    _mosaicColsCache = cols;
    _mosaicColsAspects = [for (final entry in entries) _aspectOf(entry)];
    _mosaicColsAspectsVersion = _aspectsVersion;
    return cols;
  }

  void _layoutMosaicCols(List<(List<int>, double)> cols, List<PurerEntry> entries, {required double columns, required double height, required int start}) {
    final targetWidth = height / columns;
    var items = <int>[];
    var invAspectSum = 0.0;
    void flushCol({required bool complete}) {
      if (items.isEmpty) return;
      var w = complete ? height / invAspectSum : targetWidth;
      w = w.clamp(48.0, targetWidth * 2.4);
      // same as a row: a minimum width must not make the column taller than
      // the viewport it is drawn in
      if (invAspectSum * w > height) w = height / invAspectSum;
      cols.add((List.of(items), w));
      items = [];
      invAspectSum = 0;
    }

    for (var i = start; i < entries.length; i++) {
      final aspect = _aspectOf(entries[i]);
      final invAspect = 1.0 / (aspect > 0 ? aspect : 1.0);
      final nextHeight = (invAspectSum + invAspect) * targetWidth;
      if (items.isNotEmpty && nextHeight > height) {
        flushCol(complete: true);
      }
      items.add(i);
      invAspectSum += invAspect;
    }
    flushCol(complete: false);
  }

  // media sort: name, size or duration, each ascending or descending, with the
  // name as a stable tie-breaker. Durations are the ones already known from
  // extraction/playback; unknown values sort as 0.
  //
  // The sort keys are computed once per entry (a Schwartzian transform): the
  // comparator used to lowercase both names on every comparison, which is
  // O(n log n) string allocations for a folder with thousands of entries.
  static List<PurerEntry> _sortEntries(List<PurerEntry> entries, String sort) {
    final descending = sort.endsWith('Desc');
    final bySize = sort.startsWith('size');
    final byDuration = sort.startsWith('duration');
    final byNumber = bySize || byDuration;
    final keyed = [
      for (final entry in entries)
        (
          entry,
          (entry.sourceTitle ?? entry.bestTitle ?? '').toLowerCase(),
          bySize
              ? (entry.sizeBytes ?? 0)
              : byDuration
              ? (settings.cloudVideoDuration(entry.uri) ?? 0)
              : 0,
        ),
    ];
    keyed.sort((a, b) {
      final primary = byNumber ? a.$3.compareTo(b.$3) : a.$2.compareTo(b.$2);
      final result = primary != 0 ? primary : a.$2.compareTo(b.$2);
      return descending ? -result : result;
    });
    return [for (final item in keyed) item.$1];
  }

  Widget _buildListSliver(BuildContext context, List<PurerEntry> entries, bool showNames, bool showSizes, bool showDimensions) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final showThumbnails = context.select<Settings, bool>((s) => s.cloudShowThumbnails);
    final showVideoDuration = context.select<Settings, bool>((s) => s.cloudVideoDurationVisible);
    final showVideoPlayIcon = context.select<Settings, bool>((s) => s.cloudVideoPlayIcon);
    // A fixed extent is what keeps the scrollbar thumb on the content in a
    // folder with thousands of entries. It is the two-line height as soon as
    // one of the metadata options can add a subtitle (an entry without the data
    // still gets that height: `minTileHeight` centres its single line), and the
    // compact one-line height while nothing would ever fill the second line.
    final rowExtent = _listTileExtent(context, twoLine: showSizes || showDimensions || showVideoDuration);
    return SliverFixedExtentList.builder(
      itemExtent: rowExtent,
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        final isSelected = _selectedEntries.contains(entry);
        final watched = entry.isVideo && settings.isCloudVisited(entry.uri);
        final sizeBytes = entry.sizeBytes;
        final sizeText = (showSizes && sizeBytes != null) ? formatFileSize(settings.purerLocale, sizeBytes) : null;
        final dimensionText = (showDimensions && entry.width > 0 && entry.height > 0) ? '${entry.width} × ${entry.height}' : null;
        final durationText = _cloudVideoDurationText(entry, visible: showVideoDuration);
        final subtitleText = [?sizeText, ?dimensionText, ?durationText].join('  ·  ');
        return KeyedSubtree(
          key: _keyForUri('entry:${entry.uri}'),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onSecondaryTapDown: isDesktopPlatform ? (details) => unawaited(_showEntryContextMenu(entry, details.globalPosition)) : null,
            child: ListTile(
              key: ValueKey('${entry.uri}@${settings.cloudThumbnailQuality}@$_thumbnailGeneration'),
              minTileHeight: rowExtent,
              selected: isSelected,
              tileColor: _desktopFocusedUri == 'entry:${entry.uri}' ? Theme.of(context).colorScheme.primaryContainer.withValues(alpha: .35) : null,
              leading: SizedBox(
                width: 56,
                height: 56,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (!showThumbnails) _MediaPlaceholder(entry: entry, icon: entry.isVideo ? Icons.video_file_outlined : Icons.image_outlined),
                    // a contained video leaves letterbox bars: keep them plain, a
                    // type placeholder behind would show through the bars
                    if (showThumbnails && entry.isVideo) const ColoredBox(color: Color(0xFF1E222A)),
                    if (showThumbnails && entry.isVideo)
                      _VideoThumbnail(
                        entry: entry,
                        extent: 56,
                        devicePixelRatio: dpr,
                        isMosaic: false,
                        showLoading: settings.cloudVideoThumbnails,
                        hasSprite: _spriteUris.contains(entry.uri),
                        onImageInfo: _onTileImageInfo,
                        onAspect: (aspect) => _onTileAspect(entry.uri, aspect),
                      )
                    else if (showThumbnails)
                      ThumbnailImage(
                        entry: entry,
                        extent: 56,
                        devicePixelRatio: dpr,
                        fit: BoxFit.cover,
                        showLoadingBackground: false,
                        showLoadingIndicator: true,
                        prioritizeOnVisible: true,
                        onImageInfo: (info) => _onTileImageInfo(entry, info),
                      ),
                    if (showThumbnails && entry.isVideo && settings.cloudVideoThumbnails) _VideoLoadingOverlay(entry.uri),
                    // selection keeps the picture visible, with the check on top
                    if (_selectionMode)
                      Align(
                        alignment: Alignment.topRight,
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isSelected ? Theme.of(context).colorScheme.primary : const Color(0x99000000),
                            border: Border.all(
                              color: isSelected ? Theme.of(context).colorScheme.primary : Colors.white,
                              width: 2,
                            ),
                          ),
                          child: isSelected ? const Icon(Icons.check, size: 14, color: Colors.white) : null,
                        ),
                      ),
                  ],
                ),
              ),
              // one line each: a wrapping title would grow the row beyond its
              // fixed extent and overflow into the next one
              title: Text(
                entry.sourceTitle ?? entry.bestTitle ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: watched ? TextStyle(color: Theme.of(context).disabledColor) : null,
              ),
              subtitle: subtitleText.isEmpty ? null : Text(subtitleText, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: entry.isVideo && showVideoPlayIcon ? const Icon(Icons.play_circle_outline, size: 20) : null,
              onTap: () => _openEntry(entries, entry),
              onLongPress: () => _onEntryLongPress(entry),
            ),
          ),
        );
      },
    );
  }

  Widget _buildGridSliver(BuildContext context, List<PurerEntry> entries, double columns, bool showNames, bool showSizes, bool showDimensions) {
    final crossAxisCount = columns.round().clamp(CloudSettings.minCloudColumns.round(), CloudSettings.maxCloudColumns.round());
    final width = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // no padding or spacing: the images touch each other edge to edge
    return SliverGrid.builder(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: crossAxisCount,
        mainAxisSpacing: 0,
        crossAxisSpacing: 0,
      ),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        return KeyedSubtree(
          key: _keyForUri('entry:${entry.uri}'),
          child: _CloudTile(
            // the quality is part of the identity: changing it recreates the
            // tile state, which re-resolves its provider at the new decode cap
            key: ValueKey('${entry.uri}@${settings.cloudThumbnailQuality}@$_thumbnailGeneration'),
            entry: entry,
            hasSprite: _spriteUris.contains(entry.uri),
            extent: width / crossAxisCount,
            devicePixelRatio: dpr,
            showName: showNames,
            showSize: showSizes,
            showDimensions: showDimensions,
            watched: entry.isVideo && settings.isCloudVisited(entry.uri),
            progress: _progressOf(entry),
            onImageInfo: _onTileImageInfo,
            onAspect: (aspect) => _onTileAspect(entry.uri, aspect),
            onTap: () => _openEntry(entries, entry),
            onLongPress: () => _onEntryLongPress(entry),
            selectionMode: _selectionMode,
            isSelected: _selectedEntries.contains(entry),
            keyboardFocused: _desktopFocusedUri == 'entry:${entry.uri}',
            onSecondaryTap: (position) => unawaited(_showEntryContextMenu(entry, position)),
          ),
        );
      },
    );
  }

  List<Widget> _buildMosaicSlivers(BuildContext context, List<PurerEntry> entries, double columns, bool showNames, bool showSizes, bool showDimensions) {
    final width = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // no gaps: rows are edge to edge, and the whole mosaic uses the full width
    final rows = _mosaicRowsFor(entries, columns, width);

    return [
      SliverList.builder(
        itemCount: rows.length,
        itemBuilder: (context, rowIndex) {
          final (indices, height) = rows[rowIndex];
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var k = 0; k < indices.length; k++)
                SizedBox(
                  key: _keyForUri('entry:${entries[indices[k]].uri}'),
                  width: _aspectOf(entries[indices[k]]) * height,
                  height: height,
                  child: _CloudTile(
                    key: ValueKey('${entries[indices[k]].uri}@${settings.cloudThumbnailQuality}@$_thumbnailGeneration'),
                    entry: entries[indices[k]],
                    hasSprite: _spriteUris.contains(entries[indices[k]].uri),
                    extent: math.max(_aspectOf(entries[indices[k]]) * height, 48),
                    devicePixelRatio: dpr,
                    showName: showNames,
                    showSize: showSizes,
                    showDimensions: showDimensions,
                    watched: entries[indices[k]].isVideo && settings.isCloudVisited(entries[indices[k]].uri),
                    progress: _progressOf(entries[indices[k]]),
                    isMosaic: true,
                    onImageInfo: _onTileImageInfo,
                    onAspect: (aspect) => _onTileAspect(entries[indices[k]].uri, aspect),
                    onImagePointerDown: entries[indices[k]].isImage ? () => _pointerImageUri = entries[indices[k]].uri : null,
                    onTap: () => _openEntry(entries, entries[indices[k]]),
                    onLongPress: entries[indices[k]].isVideo ? () => _onEntryLongPress(entries[indices[k]]) : null,
                    selectionMode: _selectionMode,
                    isSelected: _selectedEntries.contains(entries[indices[k]]),
                    keyboardFocused: _desktopFocusedUri == 'entry:${entries[indices[k]].uri}',
                    onSecondaryTap: (position) => unawaited(_showEntryContextMenu(entries[indices[k]], position)),
                  ),
                ),
            ],
          );
        },
      ),
    ];
  }

  // images laid out in columns of the given height; `height` is the space left
  // below the app bar and the folder list, so the columns always fit exactly
  List<Widget> _buildHorizontalMosaicSlivers(
    BuildContext context,
    List<PurerEntry> entries,
    double columns,
    bool showNames,
    bool showSizes,
    bool showDimensions, {
    required double height,
  }) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cols = _horizontalColsFor(entries, columns, height);

    return [
      SliverList.builder(
        itemCount: cols.length,
        itemBuilder: (context, colIndex) {
          final (indices, colWidth) = cols[colIndex];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var k = 0; k < indices.length; k++)
                SizedBox(
                  key: _keyForUri('entry:${entries[indices[k]].uri}'),
                  width: colWidth,
                  height: colWidth / (_aspectOf(entries[indices[k]]) > 0 ? _aspectOf(entries[indices[k]]) : 1.0),
                  child: _CloudTile(
                    key: ValueKey('${entries[indices[k]].uri}@${settings.cloudThumbnailQuality}@$_thumbnailGeneration'),
                    entry: entries[indices[k]],
                    hasSprite: _spriteUris.contains(entries[indices[k]].uri),
                    extent: math.max(colWidth, 48),
                    devicePixelRatio: dpr,
                    showName: showNames,
                    showSize: showSizes,
                    showDimensions: showDimensions,
                    watched: entries[indices[k]].isVideo && settings.isCloudVisited(entries[indices[k]].uri),
                    progress: _progressOf(entries[indices[k]]),
                    isMosaic: true,
                    onImageInfo: _onTileImageInfo,
                    onAspect: (aspect) => _onTileAspect(entries[indices[k]].uri, aspect),
                    onImagePointerDown: entries[indices[k]].isImage ? () => _pointerImageUri = entries[indices[k]].uri : null,
                    onTap: () => _openEntry(entries, entries[indices[k]]),
                    onLongPress: entries[indices[k]].isVideo ? () => _onEntryLongPress(entries[indices[k]]) : null,
                    selectionMode: _selectionMode,
                    isSelected: _selectedEntries.contains(entries[indices[k]]),
                    keyboardFocused: _desktopFocusedUri == 'entry:${entries[indices[k]].uri}',
                    onSecondaryTap: (position) => unawaited(_showEntryContextMenu(entries[indices[k]], position)),
                  ),
                ),
            ],
          );
        },
      ),
    ];
  }
}

// play affordance, duration badge and watch progress, stacked on top of a video
// tile whether or not its frame could be extracted
class _VideoOverlay extends StatelessWidget {
  final double? progress;
  final String? durationText;
  final bool showPlayIcon;
  // uri of the video whose sheet is animating in this tile: the play badge then
  // draws the sheet playback progress in its ring
  final String? spriteProgressUri;

  const new({this.progress, this.durationText, this.showPlayIcon = true, this.spriteProgressUri});

  @override
  Widget build(BuildContext context) {
    final value = progress;
    final duration = durationText;
    final hasProgress = value != null && value > 0;
    // keep the bottom row clear of the progress bar
    final bottomInset = hasProgress ? 5.0 : 3.0;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (showPlayIcon)
          Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: EdgeInsets.only(left: 3, bottom: bottomInset),
              child: spriteProgressUri == null
                  ? const Icon(
                      Icons.play_circle_outline,
                      color: Colors.white,
                      size: 22,
                      shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
                    )
                  : _SpritePlayProgressIcon(uri: spriteProgressUri!),
            ),
          ),
        if (duration != null)
          Align(
            alignment: Alignment.bottomRight,
            child: Padding(
              padding: EdgeInsets.only(right: 3, bottom: bottomInset),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  child: Text(
                    duration,
                    style: const TextStyle(color: Colors.white, fontSize: 11, height: 1.2),
                  ),
                ),
              ),
            ),
          ),
        if (hasProgress)
          Align(
            alignment: Alignment.bottomCenter,
            child: LinearProgressIndicator(
              value: value.clamp(0.0, 1.0),
              minHeight: 3,
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation(Colors.redAccent),
            ),
          ),
      ],
    );
  }
}

// Play affordance of a sprite-animated tile: the ring around the play glyph is
// the sheet's playback progress, so a glance at the tile tells how far the
// little animation is from looping.
class _SpritePlayProgressIcon extends StatelessWidget {
  final String uri;

  const new({required this.uri});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: cloudSpriteProgressNotifier(uri),
      builder: (context, progress, child) => CustomPaint(
        size: const Size(22, 22),
        painter: _SpritePlayProgressPainter(progress),
      ),
    );
  }
}

class _SpritePlayProgressPainter extends CustomPainter {
  final double progress;

  const new(this.progress);

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 1.2;
    // dark disc, so the ring stays visible on a bright frame
    canvas.drawCircle(center, radius + 0.6, Paint()..color = Colors.black45);
    final ringRect = Rect.fromCircle(center: center, radius: radius);
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = Colors.white24
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    final value = progress.isFinite ? progress.clamp(0.0, 1.0) : 0.0;
    if (value > 0) {
      canvas.drawArc(
        ringRect,
        -math.pi / 2,
        2 * math.pi * value,
        false,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round,
      );
    }
    final glyph = Path()
      ..moveTo(center.dx - 2.4, center.dy - 4.0)
      ..lineTo(center.dx + 4.2, center.dy)
      ..lineTo(center.dx - 2.4, center.dy + 4.0)
      ..close();
    canvas.drawPath(
      glyph.shift(const Offset(0, 1)),
      Paint()
        ..color = Colors.black54
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5),
    );
    canvas.drawPath(glyph, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant _SpritePlayProgressPainter oldDelegate) => oldDelegate.progress != progress;
}

class _CloudTile extends StatelessWidget {
  final PurerEntry entry;
  // true when this video has a sprite sheet, so the tile animates it and skips
  // extracting a frame
  final bool hasSprite;
  final double extent;
  final double devicePixelRatio;
  final bool isMosaic;
  final bool showName;
  final bool showSize;
  final bool showDimensions;
  final bool watched;
  final double? progress;
  final VoidCallback onTap;
  final void Function(PurerEntry entry, ImageInfo info)? onImageInfo;
  // a sprite sheet's cell aspect ratio is the video's, so it can be learned
  // without extracting a frame
  final void Function(double aspect)? onAspect;
  final bool selectionMode;
  final bool isSelected;
  // only set for image tiles of the mosaic: tells the page that the pointer
  // went down on an image, so the long-press magnifier may start
  final VoidCallback? onImagePointerDown;
  // grid only: long press starts (or extends) a batch selection
  final VoidCallback? onLongPress;
  // desktop keyboard cursor: the tile the arrow keys currently point at
  final bool keyboardFocused;
  // desktop right click
  final void Function(Offset globalPosition)? onSecondaryTap;

  const new({
    super.key,
    required this.entry,
    required this.extent,
    required this.devicePixelRatio,
    required this.onTap,
    this.hasSprite = false,
    this.isMosaic = false,
    this.showName = false,
    this.showSize = false,
    this.showDimensions = false,
    this.watched = false,
    this.progress,
    this.onImageInfo,
    this.onAspect,
    this.selectionMode = false,
    this.isSelected = false,
    this.onImagePointerDown,
    this.onLongPress,
    this.keyboardFocused = false,
    this.onSecondaryTap,
  });

  @override
  Widget build(BuildContext context) {
    // options are selected here (rather than read from `settings` directly) so
    // that toggling them applies immediately, even from the options sheet
    final showVideoDuration = context.select<Settings, bool>((s) => s.cloudVideoDurationVisible);
    final showVideoPlayIcon = context.select<Settings, bool>((s) => s.cloudVideoPlayIcon);
    final showThumbnails = context.select<Settings, bool>((s) => s.cloudShowThumbnails);
    Widget content;
    if (!showThumbnails) {
      // nothing is downloaded while thumbnails are off: a tile only says what
      // kind of file it is
      content = _MediaPlaceholder(
        entry: entry,
        icon: entry.isVideo ? Icons.video_file_outlined : Icons.image_outlined,
      );
    } else if (entry.isVideo) {
      final videoThumbnailsEnabled = context.select<Settings, bool>((s) => s.cloudVideoThumbnails);
      content = Stack(
        fit: StackFit.expand,
        children: [
          // stands in until the frame arrives; a contained video leaves
          // letterbox bars, so this is plain instead of the type placeholder
          const ColoredBox(color: Color(0xFF1E222A)),
          // the animation built from a sprite sheet replaces the static frame;
          // when no animation exists this falls back to the frame thumbnail
          _VideoThumbnail(
            entry: entry,
            extent: extent,
            devicePixelRatio: devicePixelRatio,
            isMosaic: isMosaic,
            showLoading: videoThumbnailsEnabled,
            hasSprite: hasSprite,
            onImageInfo: onImageInfo,
            onAspect: onAspect,
          ),
          // the frame is being extracted: say so instead of showing an empty tile
          if (videoThumbnailsEnabled) _VideoLoadingOverlay(entry.uri),
        ],
      );
    } else {
      content = ThumbnailImage(
        entry: entry,
        extent: extent,
        devicePixelRatio: devicePixelRatio,
        fit: BoxFit.cover,
        isMosaic: isMosaic,
        heroTag: null,
        // the bytes are local already; a low-res pass would decode the same
        // file a second time for no benefit on an image tile
        progressive: false,
        // no `errorPlaceholder`: a tile that really cannot be loaded keeps the
        // standard broken-image look instead of becoming an invisible hole
        retryDelays: _cloudThumbnailRetryDelays,
        showLoadingIndicator: true,
        prioritizeOnVisible: true,
        onImageInfo: (info) => onImageInfo?.call(entry, info),
      );
    }
    // videos already watched are dimmed. A translucent overlay looks the same
    // as `Opacity` but does not push a save layer for every tile of the grid.
    if (watched) {
      content = Stack(
        fit: StackFit.expand,
        children: [
          content,
          const ColoredBox(color: Color(0x73000000)),
        ],
      );
    }
    if (showName || showSize || showDimensions) {
      final sizeBytes = entry.sizeBytes;
      final sizeText = (showSize && sizeBytes != null) ? formatFileSize(settings.purerLocale, sizeBytes) : null;
      final dimensionText = (showDimensions && entry.width > 0 && entry.height > 0) ? '${entry.width} × ${entry.height}' : null;
      final detailsText = [?sizeText, ?dimensionText].join('  ·  ');
      final nameText = showName ? (entry.sourceTitle ?? entry.bestTitle ?? '') : null;
      content = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 3),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (nameText != null)
                    ScrollingText(
                      nameText,
                      // only the mosaic scrolls: a wall of moving names would be
                      // noisy, and grid tiles are too small to read anyway
                      enabled: isMosaic && context.select<Settings, bool>((s) => s.cloudMosaicNameScroll),
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  if (detailsText.isNotEmpty)
                    Text(
                      detailsText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white70, fontSize: 10),
                    ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    if (entry.isVideo) {
      // above the name/size gradient: the badge and the play icon used to be
      // covered by it when file names were shown
      content = Stack(
        fit: StackFit.expand,
        children: [
          content,
          _VideoOverlay(
            progress: progress,
            durationText: _cloudVideoDurationText(entry, visible: showVideoDuration),
            showPlayIcon: showVideoPlayIcon,
            // with a sheet animation the badge's ring tracks its progress
            spriteProgressUri: hasSprite && showVideoPlayIcon && context.select<Settings, bool>((s) => s.cloudSpriteAnimationEnabled && !s.cloudSpriteManual) ? entry.uri : null,
          ),
        ],
      );
    }
    if (selectionMode) {
      content = Stack(
        fit: StackFit.expand,
        children: [
          content,
          if (isSelected)
            Container(
              decoration: BoxDecoration(
                border: Border.all(color: Theme.of(context).colorScheme.primary, width: 3),
                color: Colors.white24,
              ),
            ),
          Positioned(
            top: 6,
            right: 6,
            child: Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isSelected ? Theme.of(context).colorScheme.primary : const Color(0x99000000),
                border: Border.all(
                  color: isSelected ? Theme.of(context).colorScheme.primary : Colors.white,
                  width: 2,
                ),
                boxShadow: const [
                  BoxShadow(color: Colors.black45, blurRadius: 4, offset: Offset(0, 1)),
                ],
              ),
              child: isSelected ? const Icon(Icons.check, size: 16, color: Colors.white) : null,
            ),
          ),
        ],
      );
    }
    if (keyboardFocused) {
      // the desktop cursor: a primary coloured ring drawn over the tile, so
      // the arrow-key cursor is visible on any picture
      content = Stack(
        fit: StackFit.expand,
        children: [
          content,
          IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: Theme.of(context).colorScheme.primary, width: 3),
              ),
            ),
          ),
        ],
      );
    }
    final tile = InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapDown: onSecondaryTap == null ? null : (details) => onSecondaryTap!(details.globalPosition),
      child: content,
    );
    final onDown = onImagePointerDown;
    final body = onDown == null ? tile : Listener(onPointerDown: (_) => onDown(), child: tile);
    // One repaint boundary per tile (not per row): a per-frame animation inside
    // a tile - a scrolling name, a sprite sheet playing - then repaints only
    // that tile instead of the whole mosaic row it is laid out in.
    return RepaintBoundary(child: body);
  }
}

// Video thumbnail that prefers the looping animation built from a sprite sheet,
// if one exists, and otherwise shows the regular extracted frame. A missing or
// broken animation must never leave the tile blank, so any load error falls
// back to the frame thumbnail.
class _VideoThumbnail extends StatefulWidget {
  final PurerEntry entry;
  final double extent;
  final double devicePixelRatio;
  final bool isMosaic;
  final bool showLoading;
  // true when the folder listing already knows this video has a sprite sheet
  final bool hasSprite;
  final void Function(PurerEntry entry, ImageInfo info)? onImageInfo;
  final void Function(double aspect)? onAspect;

  const new({
    required this.entry,
    required this.extent,
    required this.devicePixelRatio,
    required this.isMosaic,
    required this.showLoading,
    this.hasSprite = false,
    this.onImageInfo,
    this.onAspect,
  });

  @override
  State<_VideoThumbnail> createState() => _VideoThumbnailState();
}

class _VideoThumbnailState extends State<_VideoThumbnail> {
  // null while checking, then whether an animation is available for this video
  bool? _hasAnimation;
  bool _animationError = false;
  bool _fetchingSprite = false;

  String get _uri => widget.entry.uri;

  @override
  void initState() {
    super.initState();
    cloudSpriteAnimationsVersion.addListener(_onAnimationsInvalidated);
    cloudSpriteAnimationUpdates.addListener(_onSpriteUpdated);
    _check();
  }

  @override
  void didUpdateWidget(covariant _VideoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.uri != _uri || oldWidget.hasSprite != widget.hasSprite) {
      _hasAnimation = null;
      _animationError = false;
      _check();
    } else {
      _maybeFetchSprite();
    }
  }

  @override
  void dispose() {
    cloudSpriteAnimationsVersion.removeListener(_onAnimationsInvalidated);
    cloudSpriteAnimationUpdates.removeListener(_onSpriteUpdated);
    super.dispose();
  }

  void _onAnimationsInvalidated() {
    _animationError = false;
    _check();
  }

  // only this video's sheet changed: the other tiles of the folder do not need
  // to stat the disk again (a global bump made this quadratic while a folder
  // auto-loaded its sheets)
  void _onSpriteUpdated() {
    if (!cloudSpriteAnimationUpdates.value.contains(_uri)) return;
    _animationError = false;
    if (mounted) setState(() => _hasAnimation = true);
  }

  Future<void> _check() async {
    if (!settings.cloudSpriteAnimationEnabled) {
      if (mounted && _hasAnimation != false) setState(() => _hasAnimation = false);
      return;
    }
    final has = await hasCloudSpriteAnimation(_uri);
    if (!mounted) return;
    if (has != _hasAnimation) {
      setState(() {
        _hasAnimation = has;
        // a fresh animation replaces any previous decode failure
        if (has) _animationError = false;
      });
    }
    if (!has) _maybeFetchSprite();
  }

  // Starts the sheet download once, outside of build. The tile prefers the
  // animation when the folder listing says the video has a sheet, and skips
  // extracting a frame that would just be hidden.
  void _maybeFetchSprite() {
    if (_fetchingSprite || _animationError) return;
    if (!settings.cloudSpriteAnimationEnabled || !widget.hasSprite || _hasAnimation == true) return;
    _fetchingSprite = true;
    unawaited(_fetchSpriteNow());
  }

  // the sheet is downloaded: show the animation right away and drop the frame
  void _onAnimationReady() {
    if (!mounted) return;
    _animationError = false;
    if (_hasAnimation != true) setState(() => _hasAnimation = true);
  }

  Widget _buildFrame() => ThumbnailImage(
    // toggling "automatic video thumbnails" must retry a tile that failed
    // while the feature was off, instead of keeping its error placeholder
    key: ValueKey('cloud-frame-${widget.entry.uri}@${widget.showLoading}'),
    entry: widget.entry,
    extent: widget.extent,
    devicePixelRatio: widget.devicePixelRatio,
    // a fixed tile shows the whole frame at its real ratio instead of
    // cropping it; the mosaic already sizes the tile to that ratio
    fit: widget.isMosaic ? BoxFit.cover : BoxFit.contain,
    isMosaic: widget.isMosaic,
    heroTag: null,
    showLoadingBackground: false,
    showLoadingIndicator: widget.showLoading,
    errorPlaceholder: _MediaPlaceholder(entry: widget.entry),
    retryDelays: widget.showLoading ? _cloudThumbnailRetryDelays : const [],
    onImageInfo: (info) => widget.onImageInfo?.call(widget.entry, info),
  );

  @override
  Widget build(BuildContext context) {
    final animationEnabled = settings.cloudSpriteAnimationEnabled;
    // sprite-first: when the video has a sprite sheet, wait for/display its
    // animation and do NOT extract a frame that would just be hidden. A sheet
    // that fails to load falls back to the frame; a video with no sheet shows
    // the frame as usual.
    final preferSprite = animationEnabled && widget.hasSprite && !_animationError;
    if (preferSprite) {
      if (_hasAnimation == true) {
        return CloudSpriteAnimation(
          key: ValueKey('sprite-$_uri@${settings.cloudSpriteAnimationOrder}@${settings.cloudSpriteAnimationSpeed}@${settings.cloudSpriteStartPercent}@${settings.cloudSpriteManual}'),
          uri: _uri,
          order: settings.cloudSpriteAnimationOrder,
          speed: settings.cloudSpriteAnimationSpeed,
          startPercent: settings.cloudSpriteStartPercent,
          manual: settings.cloudSpriteManual,
          // decode the sheet for the cell size this tile is drawn at
          cellDim: (widget.extent * widget.devicePixelRatio).round().clamp(96, 1024),
          // a fixed tile keeps the video's real ratio; the mosaic tile already
          // has that ratio, so it can fill it
          fit: widget.isMosaic ? BoxFit.cover : BoxFit.contain,
          onCellAspect: widget.onAspect,
          onError: () {
            if (mounted && !_animationError) setState(() => _animationError = true);
          },
        );
      }
      // the sheet is on its way: show a spinner instead of a frame that would
      // be hidden as soon as the sheet arrives. The download itself is started
      // by `didUpdateWidget`/`_check`, never as a side effect of build.
      if (!_fetchingSprite && !_animationError) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _maybeFetchSprite();
        });
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          _MediaPlaceholder(entry: widget.entry),
          const Center(
            child: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white54),
            ),
          ),
        ],
      );
    }
    // no sprite sheet (or animation disabled): regular extracted frame
    return _buildFrame();
  }

  Future<void> _fetchSpriteNow() async {
    try {
      final service = mediaFetchService;
      if (service is! CloudAwareMediaFetchService) return;
      final ok = await service.animateSpriteThumbnail(_uri);
      if (!mounted) return;
      if (ok == true) {
        _onAnimationReady();
      } else {
        // no sheet after all, or a download/decode failure: keep the frame, so
        // a tile is never stuck on the placeholder
        if (_animationError != true) setState(() => _animationError = true);
      }
    } finally {
      _fetchingSprite = false;
    }
  }
}

// a small spinner over a video tile while its frame is being extracted
class _VideoLoadingOverlay extends StatelessWidget {
  final String uri;

  const new(this.uri);

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Set<String>>(
      valueListenable: cloudGeneratingVideoThumbnails,
      builder: (context, generating, child) {
        if (!generating.contains(uri)) return const SizedBox.shrink();
        return const Center(
          child: SizedBox(
            width: 26,
            height: 26,
            child: DecoratedBox(
              decoration: BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
              child: Padding(
                padding: EdgeInsets.all(5),
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
              ),
            ),
          ),
        );
      },
    );
  }
}

// stand-in for a tile whose thumbnail is not drawn: either a video whose frame
// is still being extracted, or any file while thumbnails are turned off. It
// shows the type, which is the useful information a file list needs.
class _MediaPlaceholder extends StatelessWidget {
  final PurerEntry entry;
  final IconData icon;

  const new({required this.entry, this.icon = Icons.video_file_outlined});

  @override
  Widget build(BuildContext context) {
    var ext = (entry.extension ?? '').replaceFirst('.', '').trim();
    if (ext.isEmpty) {
      final name = entry.sourceTitle ?? entry.bestTitle ?? entry.uri;
      final dot = name.lastIndexOf('.');
      if (dot != -1 && dot < name.length - 1) {
        ext = name.substring(dot + 1).split('?').first.split('/').first;
      }
    }
    ext = ext.toUpperCase();

    return ColoredBox(
      color: const Color(0xFF1E222A),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 32,
              color: Colors.white.withValues(alpha: 0.65),
            ),
            if (ext.isNotEmpty) ...[
              const SizedBox(height: 3),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.2), width: 0.5),
                ),
                child: Text(
                  ext,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 9.5,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// over-scroll hint shown while the user is pulling past the end of a mosaic
class _NextFolderHint extends StatelessWidget {
  final ValueListenable<CloudResource?> folder;
  final ValueListenable<double> progress;

  const new({required this.folder, required this.progress});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CloudResource?>(
      valueListenable: folder,
      builder: (context, next, child) {
        if (next == null) return const SizedBox.shrink();
        return ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (context, value, child) {
            if (value <= 0) return const SizedBox.shrink();
            final isHorizontal = settings.cloudMosaicScrollDirection == 'horizontal';
            return Align(
              alignment: isHorizontal ? Alignment.centerRight : Alignment.bottomCenter,
              child: Padding(
                padding: isHorizontal ? EdgeInsets.only(right: 16 + MediaQuery.paddingOf(context).right) : EdgeInsets.only(left: 16, right: 16, bottom: 16 + MediaQuery.paddingOf(context).bottom),
                child: IgnorePointer(
                  child: Material(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(24),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(isHorizontal ? Icons.keyboard_arrow_right : Icons.keyboard_arrow_down, color: Colors.white, size: 20),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              context.l10n.cloudNextFolder(next.name),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 13),
                            ),
                          ),
                          const SizedBox(width: 12),
                          SizedBox(
                            width: 72,
                            child: LinearProgressIndicator(
                              value: value.clamp(0.0, 1.0),
                              minHeight: 3,
                              backgroundColor: Colors.white24,
                              valueColor: const AlwaysStoppedAnimation(Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

// listing kept in memory so navigating within the trail is instant
class _DesktopItem {
  final String key;
  final CloudResource? folder;
  final PurerEntry? entry;

  const new({required this.key, this.folder, this.entry});
}

class _FolderSnapshot {
  final List<CloudResource> folders;
  final List<PurerEntry> media;

  const new(this.folders, this.media);
}

class _LockedScrollPhysics extends AlwaysScrollableScrollPhysics {
  final bool Function() isLocked;
  const new({super.parent, required this.isLocked});

  @override
  _LockedScrollPhysics applyTo(ScrollPhysics? ancestor) => _LockedScrollPhysics(
    parent: buildParent(ancestor),
    isLocked: isLocked,
  );

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) {
    if (isLocked()) return false;
    // Ctrl + wheel is the desktop column zoom (handled by the page), not a scroll
    if (isDesktopPlatform && HardwareKeyboard.instance.isControlPressed) return false;
    return super.shouldAcceptUserOffset(position);
  }

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    if (isLocked()) return 0.0;
    return super.applyPhysicsToUserOffset(position, offset);
  }
}

// progress of a batch action (delete, rebuild thumbnails, load sprite sheets),
// with an optional cancel button
class _TaskProgressDialog extends StatelessWidget {
  final String title;
  final ValueNotifier<(int, int)> progress;
  final ValueNotifier<bool> cancelled;

  const new({
    required this.title,
    required this.progress,
    required this.cancelled,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<(int, int)>(
      valueListenable: progress,
      builder: (context, value, child) {
        final (done, total) = value;
        return PopScope(
          // the system back button used to dismiss the dialog without
          // cancelling the task, which then kept running invisibly
          canPop: false,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) return;
            cancelled.value = true;
            Navigator.of(context).pop();
          },
          child: AlertDialog(
            title: Text(title),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LinearProgressIndicator(value: total <= 0 ? null : done / total),
                const SizedBox(height: 12),
                Text(context.l10n.cloudRegenerateProgress(done, total)),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  cancelled.value = true;
                  Navigator.pop(context);
                },
                child: Text(context.l10n.cancelTooltip),
              ),
            ],
          ),
        );
      },
    );
  }
}
