import 'dart:async';

import 'package:purer_model/purer_model.dart';
import 'package:purer_utils/purer_utils.dart';
import 'package:purer_video/purer_video.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:leak_tracker/leak_tracker.dart';

abstract class PurerVideoControllerFactory {
  void init();

  PurerVideoController buildController(
    PurerEntryBase entry, {
    required PlaybackStateHandler playbackStateHandler,
    required VideoSettings settings,
    int startMillis = 0,
    // overrides the configured hardware acceleration for this player (the page
    // uses it to retry with software decoding when the device cannot start a
    // hardware decoded stream)
    VideoHardwareAcceleration? hardwareAccelerationOverride,
    // HTTP headers the backend must send when it opens the stream itself (the
    // native 115/UC backends hand out a CDN URL that is only valid together
    // with a Referer/User-Agent; the player does not go through the app's own
    // HTTP layer, so it has to be told these separately)
    Map<String, String>? httpHeaders,
  });
}

abstract class PurerVideoController(
  final PurerEntryBase entry, {
  required final PlaybackStateHandler playbackStateHandler,
  required final VideoSettings settings,
}) extends Disposer with ABRepeatMixin, SlowMotionMixin {
  bool _disposed = false;

  static const resumeTimeSaveMinDuration = Duration(minutes: 2);
  static const playbackStateSaveInterval = Duration(seconds: 5);

  Timer? _playbackStateSaveTimer;

  this {
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectCreated(
        library: 'purer',
        className: '$PurerVideoController',
        object: this,
      );
    }
    entry.visualChangeNotifier.addListener(onVisualChanged);
    // save while playing too, so the position survives a process kill
    // (it is also saved on dispose)
    _playbackStateSaveTimer = Timer.periodic(playbackStateSaveInterval, (_) {
      if (isPlaying) unawaited(_savePlaybackState());
    });
  }

  @override
  Future<void> dispose() async {
    assert(!_disposed);
    _disposed = true;
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectDisposed(object: this);
    }
    _playbackStateSaveTimer?.cancel();
    _playbackStateSaveTimer = null;
    entry.visualChangeNotifier.removeListener(onVisualChanged);
    await _savePlaybackState();
    super.dispose();
  }

  Future<void> _savePlaybackState() async {
    if (!isReady || duration < resumeTimeSaveMinDuration.inMilliseconds) return;
    await playbackStateHandler.saveResumeTime(entryId: entry.id, position: currentPosition, progress: progress);
  }

  Future<int?> getResumeTime(BuildContext context) => playbackStateHandler.getResumeTime(entryId: entry.id, context: context);

  void onVisualChanged();

  Future<void> enableLoop(bool enabled);

  Future<void> play();

  Future<void> pause();

  Future<void> seekTo(int targetMillis);

  Future<void> seekToProgress(double progress) => seekTo((duration * progress.clamp(0, 1)).toInt());

  Future<void> skipFrames(int frameCount);

  Listenable get playCompletedListenable;

  PlaybackStatus get status;

  Stream<PlaybackStatus> get statusStream;

  Stream<VideoEvent> get eventStream;

  Stream<double> get volumeStream;

  Stream<double> get speedStream;

  bool get isReady;

  Future<void> get untilReady {
    if (isReady) return Future.value();
    // a player that failed before its first frame will never become ready:
    // report readiness instead of leaving every caller waiting forever (the
    // page's own watchdog/error handling decides what to show)
    if (status == .error) return Future.value();

    final completer = Completer<void>();
    late StreamSubscription<PlaybackStatus> sub;
    void finish([Object? error, StackTrace? stack]) {
      if (completer.isCompleted) return;
      unawaited(sub.cancel());
      if (error != null) {
        completer.completeError(error, stack);
      } else {
        completer.complete();
      }
    }

    sub = statusStream.listen(
      (_) {
        if (isReady || status == .error) finish();
      },
      onError: finish,
      // the stream closing (the controller was disposed) must not hang the
      // caller either
      onDone: finish,
    );
    return completer.future;
  }

  bool get isPlaying => status == .playing;

  int get duration;

  @override
  int get currentPosition;

  double get progress {
    final _duration = duration;
    return _duration != 0 ? currentPosition.toDouble() / _duration : 0;
  }

  Stream<int> get positionStream;

  Stream<String?> get timedTextStream;

  ValueNotifier<bool> get canCaptureFrameNotifier;

  ValueNotifier<bool> get canMuteNotifier;

  ValueNotifier<bool> get canSetSpeedNotifier;

  ValueNotifier<bool> get canSelectTrackNotifier;

  ValueNotifier<double?> get sarNotifier;

  bool get isMuted;

  double get speed;

  double get minSpeed;

  double get maxSpeed;

  Future<void> setSpeed(double speed);

  Future<void> selectTrack(MediaTrackType type, MediaTrackSummary? selected);

  Future<MediaTrackSummary?> getSelectedTrack(MediaTrackType type);

  List<MediaTrackSummary> get tracks;

  Future<Uint8List?> captureFrame();

  Future<void> mute(bool muted);

  // player volume, 0..100 (the desktop keys change it by steps). Muting is
  // `mute(true)`, which the backends map to volume 0.
  double get volume;

  Future<void> setVolume(double volume);

  Widget buildPlayerWidget(BuildContext context);

  // A one-line description of the decoder/stream state, for the log when the
  // first frame never arrives (which is otherwise invisible).
  Future<String?> describePlaybackState() async => null;
}

enum PlaybackStatus {
  idle,
  initialized,
  paused,
  playing,
  completed,
  error,
}

class VideoEvent;

class LagEvent extends VideoEvent;

// The player could not open the stream or decode it. `message` is meant for the
// log, not for the UI. `fatal` means playback cannot continue (a recoverable
// per-track error is reported too, but must not stop the page).
class PlaybackErrorEvent extends VideoEvent {
  final String message;
  final bool fatal;

  new(this.message, {this.fatal = false});
}

abstract class PlaybackStateHandler {
  Future<int?> getResumeTime({required int entryId, required BuildContext context});

  Future<void> saveResumeTime({required int entryId, required int position, required double progress});
}
