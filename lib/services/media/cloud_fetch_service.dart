import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

import 'package:purer/image_providers/region_provider.dart';
import 'package:purer/image_providers/thumbnail_provider.dart';
import 'package:purer/model/entry/cache.dart';
import 'package:purer/model/entry/entry.dart';
import 'package:purer/model/entry/extensions/props.dart';
import 'package:purer/model/settings/modules/cloud.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/ref/mime_types.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/common/decoding.dart';
import 'package:purer/services/common/service_policy.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_disk_cache.dart';
import 'package:purer/services/media/frame_analysis.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:purer/services/media/cloud_traffic.dart';
import 'package:purer/services/media/media_fetch_service.dart';
import 'package:purer/utils/cloud_url.dart';
import 'package:purer_model/purer_model.dart';
import 'package:purer_report/purer_report.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

class CloudImageLoader {
  // hard caps on the decoded dimensions: remote files can be enormous, and
  // decoding several of them at native resolution is what used to OOM
  static const int _maxThumbnailDim = 1024;
  static const int _highThumbnailDim = 2048;
  static const int _maxOriginalThumbnailDim = 3072;
  static const int _minFullImageDim = 1024;
  // the viewer can zoom up to 6x: decoding at barely more than one screen
  // width made text unreadable as soon as the user pinched in.
  //
  // The three full-image caps have to grow monotonically, otherwise the quality
  // choice lies to the user: 'original' used to be capped at the same 4096 as
  // 'standard' (identical on any phone) while 'high' allowed 5120, so asking for
  // the original resolution actually got a *smaller* picture than 'high'.
  static const int _maxFullImageDim = 4096;
  static const int _maxHighFullImageDim = 5120;
  // not truly native: a hard cap keeps a 50MP+ file from allocating hundreds of
  // megabytes in one go, and the decoded bitmap budget then decides how many of
  // them stay cached
  static const int _maxOriginalFullImageDim = 6144;

  // a thumbnail and the viewer can ask for the same file at the same time;
  // share the download instead of fetching it twice
  final Map<String, Future<Uint8List>> _inflight = {};
  // one per download in progress, so a folder that was left stops pulling
  // bytes instead of keeping the connection and the bandwidth for minutes
  final Map<String, CloudAbort> _aborts = {};
  // URLs some caller (the full-screen viewer) must not lose: leaving a folder
  // aborts the thumbnail requests it started, but the viewer's download of the
  // same URL is shared, and aborting it would fail the picture it is opening
  final Set<String> _protected = {};

  // A URL that answered with a terminal status keeps answering the same way for
  // a while. Every tile retries its thumbnail up to 4 times and evicts the
  // entry first, so a folder of 2000 pictures on a server that answers 403 used
  // to mean up to 20000 full downloads. Remembering the answer makes those
  // retries cost nothing.
  static const Duration _negativeTtl = Duration(minutes: 10);
  final Map<String, _NegativeEntry> _negative = {};

  // One host can refuse everything at once (a wrong cookie, an offline NAS, a
  // rate limit). Counting consecutive failures per host and stopping requests
  // for a short window is what keeps a folder of tiles from multiplying the
  // same failure by its picture count.
  static const int _breakerThreshold = 6;
  static const Duration _breakerCooldown = Duration(seconds: 60);
  final Map<String, _HostHealth> _hosts = {};

  static String hostKeyFor(String url) {
    final server = cloudRegistry.serverForUrl(url);
    if (server != null) return server.id;
    try {
      final uri = Uri.parse(url);
      if (uri.host.isEmpty) return '';
      return '${uri.scheme}://${uri.host}:${uri.port}';
    } catch (_) {
      return '';
    }
  }

  // the status a recent failure of this URL answered with, or null
  int? _negativeStatus(String url) {
    final entry = _negative[url];
    if (entry == null) return null;
    if (DateTime.now().isAfter(entry.until)) {
      _negative.remove(url);
      return null;
    }
    return entry.statusCode;
  }

  bool _breakerOpen(String host) {
    final health = _hosts[host];
    if (health == null) return false;
    final until = health.openUntil;
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    // the window passed: close it and give the server a fresh chance
    health.openUntil = null;
    health.failures = 0;
    return false;
  }

  void _recordSuccess(String url) {
    _negative.remove(url);
    final host = hostKeyFor(url);
    final health = _hosts[host];
    if (health == null) return;
    health.failures = 0;
    health.openUntil = null;
    if (health.failures == 0 && health.openUntil == null) _hosts.remove(host);
  }

  void _recordFailure(String url, Object error) {
    // the folder was left (or the tile scrolled away): not the server's fault
    if (error is CloudAbortException || error is CancelledException) return;
    final status = error is CloudException ? error.statusCode : null;
    if (status != null && _isTerminal(status)) {
      if (_negative.length >= 4000) _negative.remove(_negative.keys.first);
      _negative[url] = _NegativeEntry(status, DateTime.now().add(_negativeTtl));
    }
    // a missing or forbidden *file* says nothing about the host; an expired
    // credential, a rate limit, a timeout or a 5xx does
    final affectsHost = status == null || status == 401 || status == 403 || status == 408 || status == 429 || status >= 500;
    if (!affectsHost) return;
    final host = hostKeyFor(url);
    if (host.isEmpty) return;
    final health = _hosts.putIfAbsent(host, _HostHealth.new);
    health.failures++;
    if (health.failures >= _breakerThreshold && health.openUntil == null) {
      health.openUntil = DateTime.now().add(_breakerCooldown);
      purerLog.warn(PurerLogCategory.network, '取图连续失败，暂停该服务 ${PurerLog.redactUrl(url)} failures=${health.failures}');
    }
    // bound the map over a long session on many services
    if (_hosts.length > 64) {
      final stale = _hosts.entries.where((e) => e.value.openUntil == null && e.value.failures == 0).map((e) => e.key).toList();
      for (final key in stale) {
        _hosts.remove(key);
      }
    }
  }

  static bool _isTerminal(int status) => status == 401 || status == 403 || status == 404 || status == 405;

  // Forgets every failure remembered for a service (or for every service when
  // none is given). The negative entries and the breaker are what stop requests
  // after a run of refusals; a user who re-entered the credentials or changed
  // the account has fixed exactly that, and waiting out a ten-minute negative
  // TTL would look like the login did not take.
  void clearHealth({String? serverId}) {
    if (serverId == null) {
      _negative.clear();
      _hosts.clear();
      return;
    }
    _negative.removeWhere((url, _) => hostKeyFor(url) == serverId);
    _hosts.remove(serverId);
  }

  // `cancelable: false` marks a download another caller cannot lose (the
  // viewer); `abandon` then leaves it running even if the thumbnail side does
  // not need it any more.
  //
  // `persistOriginal: false` is the tile path: a mosaic only ever shows a
  // bounded decode, so keeping the full original (a 12MP JPEG is about 5 MB)
  // would fill the disk budget with pictures whose small copy is already
  // written separately. Only the viewer and an explicit "download" keep the
  // original bytes.
  Future<Uint8List> bytesFor(
    String url, {
    bool cancelable = true,
    bool persistOriginal = true,
    void Function(int cumulativeBytes, int? totalBytes)? onProgress,
  }) {
    if (!cancelable) _protected.add(url);
    if (onProgress != null) {
      // one transfer is shared by every caller of the same URL, and the tile
      // usually asks first: the viewer that joins it still has to be able to
      // show the progress of the download it became part of
      _progressOf.putIfAbsent(url, () => []).add(onProgress);
    }
    final pending = _inflight[url];
    if (pending != null) return pending;
    final abort = CloudAbort();
    _aborts[url] = abort;
    final future = _loadBytes(url, abort, persistOriginal: persistOriginal);
    _inflight[url] = future;
    return future.whenComplete(() {
      // only clear our own entries: an aborted transfer completes after a new
      // request for the same URL may already have replaced them
      if (identical(_inflight[url], future)) {
        _inflight.remove(url);
        _progressOf.remove(url);
      }
      if (identical(_aborts[url], abort)) {
        _aborts.remove(url);
        _protected.remove(url);
      }
    });
  }

  // callers waiting for the progress of the download of a URL (see `bytesFor`)
  final Map<String, List<void Function(int, int?)>> _progressOf = {};

  void _reportProgress(String url, int cumulativeBytes, int? totalBytes) {
    final listeners = _progressOf[url];
    if (listeners == null || listeners.isEmpty) return;
    // a listener belongs to a page that may have closed between two chunks: its
    // stream is gone, and throwing here would fail the transfer itself
    List<void Function(int, int?)>? dead;
    for (final listener in listeners) {
      try {
        listener(cumulativeBytes, totalBytes);
      } catch (_) {
        (dead ??= []).add(listener);
      }
    }
    if (dead != null) {
      listeners.removeWhere(dead.contains);
      if (listeners.isEmpty) _progressOf.remove(url);
    }
  }

  // drops the downloads belonging to entries the user left. The transfer is
  // aborted at the socket level so the next folder's listing does not queue
  // behind it. A later request for the same URL starts over. A download the
  // viewer is waiting on is left alone, unless `force` is set: the viewer
  // itself calls that when it closes, because nothing can show those pictures
  // any more.
  void abandon(Iterable<String> urls, {bool force = false}) {
    for (final url in urls) {
      if (!force && _protected.contains(url)) continue;
      final abort = _aborts.remove(url);
      if (abort == null) continue;
      _inflight.remove(url);
      // the aborted future completes without matching `_inflight`, so its own
      // cleanup never runs: dropping the listeners here is what keeps a later
      // download of the same URL from reporting progress into the chunk stream
      // of the page that was closed (which then throws "add after close")
      _progressOf.remove(url);
      _protected.remove(url);
      abort.abort();
    }
  }

  Future<Uint8List> _loadBytes(String url, CloudAbort abort, {bool persistOriginal = true}) async {
    final cached = await cloudDiskCache.get(url);
    if (cached != null) return cached;

    // fail fast instead of paying for a request that just answered with the
    // same refusal (see `_negative` / the per-host breaker above)
    final refused = _negativeStatus(url);
    if (refused != null) {
      throw CloudException('该文件暂时无法读取', statusCode: refused);
    }
    if (_breakerOpen(hostKeyFor(url))) {
      throw const CloudException('服务器暂时不可用，稍后自动重试', statusCode: 503);
    }

    final client = cloudRegistry.clientForUrl(url);
    if (client == null) {
      throw const CloudException('没有为该地址配置云服务');
    }
    final Uint8List bytes;
    try {
      bytes = await client.getBytes(url, abort: abort, onProgress: (cumulative, total) => _reportProgress(url, cumulative, total));
    } catch (error) {
      _recordFailure(url, error);
      rethrow;
    }
    _recordSuccess(url);
    if (bytes.isNotEmpty && persistOriginal) {
      await cloudDiskCache.put(url, bytes);
    }
    return bytes;
  }

  // decodes while bounding the longest side to `maxDim` (never upscaling),
  // so memory stays proportional to the tile/screen size instead of the file
  static Future<ui.Codec> decodeBounded(
    Uint8List bytes,
    ImageDecoderCallback decode,
    int maxDim, {
    void Function(int width, int height)? onDimensions,
  }) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(
      buffer,
      getTargetSize: (intrinsicWidth, intrinsicHeight) {
        if (intrinsicWidth > 0 && intrinsicHeight > 0) {
          onDimensions?.call(intrinsicWidth, intrinsicHeight);
        }
        // a non-positive cap means 'keep the native resolution'
        if (maxDim <= 0) return const ui.TargetImageSize();
        final longest = math.max(intrinsicWidth, intrinsicHeight);
        if (longest <= maxDim || longest == 0) {
          return const ui.TargetImageSize();
        }
        final scale = maxDim / longest;
        return ui.TargetImageSize(
          width: math.max(1, (intrinsicWidth * scale).round()),
          height: math.max(1, (intrinsicHeight * scale).round()),
        );
      },
    );
  }

  // largest side to decode a thumbnail at, for a tile of the given extent.
  // 0 means 'no bound' (the `original` quality decodes at native resolution).
  static int thumbnailMaxDim(double extent) {
    final devicePixelRatio = ui.PlatformDispatcher.instance.views.firstOrNull?.devicePixelRatio ?? 1.0;
    final requested = extent > 0 ? (extent * devicePixelRatio).round() : 256;
    return switch (settings.cloudThumbnailQuality) {
      // the file is already downloaded in full: the quality only decides how
      // much of it is decoded, so memory stays proportional to the tile.
      // 'original' decodes exactly the tile's pixels (never upscaled, and never
      // beyond what a screen can show), which is what a mosaic needs
      'original' => requested.clamp(1, _maxOriginalThumbnailDim),
      'high' => requested.clamp(1, _highThumbnailDim),
      _ => requested.clamp(1, _maxThumbnailDim),
    };
  }

  Future<ui.Codec> loadThumbnail(
    ThumbnailProviderKey request,
    ImageDecoderCallback? decode,
    Object? taskKey,
    int? priority,
  ) {
    applyCloudDecodeBudget();
    final extent = request.extent;
    final maxDim = thumbnailMaxDim(extent);
    final key = CloudAwareMediaFetchService.cloudKey(taskKey ?? request);
    return servicePolicy.call(
      () async {
        // a small copy of the image a tile displayed before: decoding it is
        // local and costs no download. It is never allowed to replace the
        // original dimensions recorded for the viewer.
        final small = await _smallThumbnailOf(request.uri, maxDim);
        if (small != null) {
          try {
            return await decodeBounded(small, decoderFor(decode), maxDim);
          } catch (_) {
            await evictCloudThumbnailCopy(request.uri);
          }
        }
        // the original is not kept on disk for a tile: the small copy written
        // by `cacheCloudThumbnailCopy` is what a revisit decodes
        final bytes = await bytesFor(request.uri, persistOriginal: false);
        try {
          return await decodeBounded(
            bytes,
            decoderFor(decode),
            maxDim,
            onDimensions: (width, height) {
              settings.setCloudImageDimensions(request.uri, width, height);
            },
          );
        } catch (_) {
          // a payload that cannot be decoded (truncated, corrupt, or a stale
          // cache entry) must be dropped so the next attempt downloads it again
          await cloudDiskCache.remove(request.uri);
          rethrow;
        }
      },
      priority: priority ?? (extent == 0 ? ServiceCallPriority.getFastThumbnail : ServiceCallPriority.getSizedThumbnail),
      key: key,
    );
  }

  Future<ui.Codec> loadFullImage(
    ImageRequest request,
    ImageDecoderCallback decode,
  ) {
    applyCloudDecodeBudget();
    final view = ui.PlatformDispatcher.instance.views.firstOrNull;
    // decode at roughly the screen size, allowing a little zoom headroom,
    // instead of at the file's native resolution
    final longSide = view == null ? _minFullImageDim : math.max(view.physicalSize.width, view.physicalSize.height).round();
    final maxDim = switch (settings.cloudThumbnailQuality) {
      // 'original' decodes the file as-is, but a hard cap keeps a huge photo
      // (50MP+) from allocating hundreds of MB in one go; the decoded bitmap
      // budget then decides how many of them stay cached
      'original' => _maxOriginalFullImageDim,
      'high' => (longSide * 3.0).round().clamp(_minFullImageDim, _maxHighFullImageDim),
      _ => (longSide * 2.0).round().clamp(_minFullImageDim, _maxFullImageDim),
    };
    return servicePolicy.call(
      () async {
        // forward the download progress: the viewer shows a real percentage for
        // a large original instead of an indeterminate spinner for ten seconds
        final bytes = await bytesFor(request.uri, cancelable: false, onProgress: request.onBytesReceived);
        try {
          return await decodeBounded(
            bytes,
            decode,
            maxDim,
            // the intrinsic pixel size, not the bounded decode size: the viewer
            // caption and the persisted dimensions must describe the original,
            // and decoding at 4096/6144 must not rewrite it as "6144 × 4608"
            onDimensions: (width, height) {
              settings.setCloudImageDimensions(request.uri, width, height);
              // tells the open viewer to re-read the caption (the decoded
              // bitmap it holds is the bounded one)
              _fullImageDimensionsVersion.value++;
            },
          );
        } catch (_) {
          // a truncated/corrupt download must not stay cached: the viewer's
          // retry would otherwise decode the same bad bytes forever
          await cloudDiskCache.remove(request.uri);
          rethrow;
        }
      },
      // the viewer is what the user is looking at right now: it must not queue
      // behind the thumbnails of the grid still mounted behind it, which used
      // to make opening a picture slower than the thumbnails it was covering
      priority: ServiceCallPriority.getFullImage,
      // one request per file and decode size, even when the viewer and a
      // prefetch ask together (a quality change must not reuse the old codec)
      key: '${request.uri}@$maxDim',
    );
  }

  // the framework provides a decoder for sized thumbnails; fall back to
  // `instantiateImageCodec` when it is missing
  static ImageDecoderCallback decoderFor(ImageDecoderCallback? decode) {
    if (decode != null) return decode;
    throw UnreportedStateError('missing decoder for cloud thumbnail');
  }
}

// a URL that answered with a terminal status, kept until `until`
class _NegativeEntry {
  final int statusCode;
  final DateTime until;

  const new(this.statusCode, this.until);
}

// consecutive failures of one service, and until when it is left alone
class _HostHealth {
  int failures = 0;
  DateTime? openUntil;

  new();
}

// Bumped whenever a full-size decode learns a file's original pixel size. The
// viewer listens to it to refresh its caption: the bitmap it displays is
// bounded, so its own size cannot be shown.
final ValueNotifier<int> _fullImageDimensionsVersion = ValueNotifier(0);

// A listenable the viewer cannot reach directly (it is private to this
// library); the loader exposes it read-only.
ValueListenable<int> get cloudImageDimensionsVersion => _fullImageDimensionsVersion;

final cloudImageLoader = CloudImageLoader();

// ---- small thumbnail copies ----
//
// A tile only ever displays a bounded decode of a remote original, but the disk
// cache used to keep the full downloaded bytes. For a phone browsing a NAS full
// of 12MP JPEGs that cache holds a few dozen images. Copies of the decoded
// tile-sized images are much smaller, so the same budget serves an order of
// magnitude more pictures and coming back to a folder needs no download.
const String _thumbCopyDataPrefix = 'thumb-copy:';
const String _thumbCopyMetaPrefix = 'thumb-copy-meta:';
// Above this the copy is resized down: a larger copy would cost more CPU and
// disk for a tile that is rarely shown that large.
//
// It has to stay above the largest decode a tile can ask for, though: a tile no
// longer keeps the original on disk (only this copy), so a copy smaller than
// the tile's decode size would make every revisit download the file again.
// A full-width tile at the 'original' quality can ask for up to 3072, so the
// copy follows the quality: 3072 for 'original', 2048 for the other two (whose
// own caps never exceed that).
const int _thumbCopyAbsoluteMaxDim = 3072;

int _thumbCopyMaxDimForQuality() => settings.cloudThumbnailQuality == 'original' ? _thumbCopyAbsoluteMaxDim : 2048;
// at most this many copies wait for the next idle moment, so browsing a large
// folder never holds hundreds of decoded images (or encodes) at once
const int _thumbCopyMaxPending = 3;
// a picture decoded during a scroll is not encoded at once: the queue only
// drains once no new tile has been decoded for this long. Encoding every tile
// the user scrolled past meant a fresh isolate and a full RGBA readback for
// each picture, competing with the scroll itself.
const Duration _thumbCopyIdleDelay = Duration(milliseconds: 900);

final Map<String, int> _thumbCopyDims = {};
final Set<String> _thumbCopyQueued = {};
final List<_ThumbCopyJob> _thumbCopyJobs = [];
Timer? _thumbCopyIdleTimer;
bool _thumbCopyDraining = false;
int _thumbCopyGeneration = 0;

class _ThumbCopyJob {
  final String uri;
  // a clone of the decoded image: the tile disposes its own `ImageInfo` as soon
  // as it is replaced, while this copy is only read when the queue drains
  final ui.Image image;
  final int targetDim;
  // bumped by a cache clear: an encode that finishes afterwards must not write
  // its copy back into the cache the user just emptied
  final int generation;

  new(this.uri, this.image, this.targetDim, this.generation);
}

String _thumbCopyDataKey(String uri) => '$_thumbCopyDataPrefix$uri';
// legacy metadata file: the size used to be stored next to the payload, which
// could disagree with it after a failed or interrupted write. The size now
// lives in a 4 byte header of the payload itself; this key is only removed.
String _thumbCopyMetaKey(String uri) => '$_thumbCopyMetaPrefix$uri';

const int _thumbCopyHeaderBytes = 4;

// the size stored in a payload's header, or 0 when the payload is missing or
// predates the header (a JPEG/PNG starts with bytes that decode to an absurd
// dimension, which is rejected here)
int _thumbCopyDimOf(Uint8List? data) {
  if (data == null || data.length < _thumbCopyHeaderBytes + 2) return 0;
  final dim = ByteData.sublistView(data).getUint32(0);
  return (dim > 0 && dim <= _thumbCopyAbsoluteMaxDim * 2) ? dim : 0;
}

// `_thumbCopyDims` is an LRU, not a FIFO: a copy that keeps being read must not
// be the first one dropped. Re-inserting moves the key to the end of the
// insertion order, which is the eviction order here.
void _rememberThumbCopyDim(String uri, int dim) {
  _thumbCopyDims.remove(uri);
  if (_thumbCopyDims.length >= 4000) {
    // drop the least recently used size instead of forgetting every size at
    // once (which made each tile re-read the file)
    _thumbCopyDims.remove(_thumbCopyDims.keys.first);
  }
  _thumbCopyDims[uri] = dim;
}

void _touchThumbCopyDim(String uri) {
  final dim = _thumbCopyDims.remove(uri);
  if (dim != null) _thumbCopyDims[uri] = dim;
}

Future<int> _thumbCopyDim(String uri) async {
  final cached = _thumbCopyDims[uri];
  if (cached != null) {
    _touchThumbCopyDim(uri);
    return cached;
  }
  // only the header is needed to learn the size: pulling the whole copy into
  // memory for four bytes was the cost of every revisit past 4000 pictures
  final header = await cloudDiskCache.readHeader(_thumbCopyDataKey(uri), _thumbCopyHeaderBytes + 2);
  final dim = _thumbCopyDimOf(header);
  if (header != null && dim == 0) {
    // a payload without the header (written by an older version): drop it so
    // the next displayed copy replaces it
    await evictCloudThumbnailCopy(uri);
  }
  _rememberThumbCopyDim(uri, dim);
  return dim;
}

Future<Uint8List?> _smallThumbnailOf(String uri, int maxDim) async {
  final known = _thumbCopyDims[uri];
  // the memoized size is only a hint (and saves the file read when the copy is
  // known to be too small); the payload itself decides
  if (known != null) {
    _touchThumbCopyDim(uri);
    if (known <= 0 || known < maxDim * 0.7) return null;
  }
  final data = await cloudDiskCache.get(_thumbCopyDataKey(uri));
  if (data == null) {
    // the payload was evicted while the in-memory size stayed: forget it,
    // otherwise the copy is never written again
    _thumbCopyDims.remove(uri);
    return null;
  }
  final stored = _thumbCopyDimOf(data);
  if (stored <= 0) {
    await evictCloudThumbnailCopy(uri);
    return null;
  }
  if (stored != known) _rememberThumbCopyDim(uri, stored);
  // a much smaller copy would look soft: keep the original instead
  if (stored < maxDim * 0.7) return null;
  return Uint8List.sublistView(data, _thumbCopyHeaderBytes);
}

// Queues a JPEG copy of a cloud image that was just displayed. The copy is
// encoded after a short idle period, in a separate isolate, so it never blocks
// a frame or competes with the tiles of a scroll.
Future<void> cacheCloudThumbnailCopy(String uri, ui.Image image) async {
  if (!isCloudUri(uri)) return;
  final width = image.width;
  final height = image.height;
  final longest = math.max(width, height);
  if (longest < 96) return;
  final targetDim = math.min(longest, _thumbCopyMaxDimForQuality());
  final known = await _thumbCopyDim(uri);
  if (known >= targetDim * 0.9) return;
  if (!_thumbCopyQueued.add(uri)) return;
  ui.Image? copy;
  try {
    copy = image.clone();
  } catch (_) {
    copy = null;
  }
  if (copy == null) {
    _thumbCopyQueued.remove(uri);
    return;
  }
  // keep the newest few: when the queue is full the oldest picture is the one
  // most likely to be far off screen by now
  if (_thumbCopyJobs.length >= _thumbCopyMaxPending) {
    final dropped = _thumbCopyJobs.removeAt(0);
    dropped.image.dispose();
    _thumbCopyQueued.remove(dropped.uri);
  }
  _thumbCopyJobs.add(_ThumbCopyJob(uri, copy, targetDim, _thumbCopyGeneration));
  _scheduleThumbCopyDrain();
}

// Restarts the idle timer on every decoded picture: the queue is encoded only
// once the tiles have settled.
void _scheduleThumbCopyDrain() {
  _thumbCopyIdleTimer?.cancel();
  _thumbCopyIdleTimer = Timer(_thumbCopyIdleDelay, () {
    _thumbCopyIdleTimer = null;
    _drainThumbCopyJobs();
  });
}

void _drainThumbCopyJobs() {
  if (_thumbCopyDraining || _thumbCopyJobs.isEmpty) return;
  final jobs = List.of(_thumbCopyJobs);
  _thumbCopyJobs.clear();
  _thumbCopyDraining = true;
  unawaited(() async {
    try {
      for (final job in jobs) {
        await _encodeThumbCopy(job);
      }
    } finally {
      _thumbCopyDraining = false;
      // pictures decoded while these were encoding wait for the next pause
      if (_thumbCopyJobs.isNotEmpty) _scheduleThumbCopyDrain();
    }
  }());
}

Future<void> _encodeThumbCopy(_ThumbCopyJob job) async {
  final image = job.image;
  ui.Image? scaled;
  try {
    final width = image.width;
    final height = image.height;
    final longest = math.max(width, height);
    final scale = longest > job.targetDim ? job.targetDim / longest : 1.0;
    final targetWidth = math.max(1, (width * scale).round());
    final targetHeight = math.max(1, (height * scale).round());
    // Scale on the GPU *before* reading the pixels back. A 2048 px tile copied
    // to a 1600 px thumbnail used to read 16 MB out of the raster surface and
    // move all of it into the isolate, only to throw most of it away in
    // `copyResize`.
    ui.Image source = image;
    if (targetWidth != width || targetHeight != height) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        ui.Rect.fromLTWH(0, 0, targetWidth.toDouble(), targetHeight.toDouble()),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      scaled = await recorder.endRecording().toImage(targetWidth, targetHeight);
      source = scaled;
    }
    final data = await source.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return;
    final rgba = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final jpeg = await Isolate.run(() => _encodeThumbnailJpeg(rgba, targetWidth, targetHeight));
    if (jpeg == null || jpeg.isEmpty) return;
    final encodedDim = math.max(targetWidth, targetHeight);
    if ((_thumbCopyDims[job.uri] ?? 0) >= encodedDim) return;
    // the user can clear the cache while the isolate encodes: writing the copy
    // back then would resurrect what was dropped
    if (job.generation != _thumbCopyGeneration) return;
    // size header + JPEG in one payload, so the size can never disagree with
    // the bytes it describes
    final payload = Uint8List(jpeg.length + _thumbCopyHeaderBytes);
    ByteData.sublistView(payload).setUint32(0, encodedDim);
    payload.setRange(_thumbCopyHeaderBytes, payload.length, jpeg);
    await cloudDiskCache.put(_thumbCopyDataKey(job.uri), payload);
    _rememberThumbCopyDim(job.uri, encodedDim);
  } catch (error) {
    purerLog.debug(PurerLogCategory.thumbnail, '缓存缩略图副本失败 ${PurerLog.redactUrl(job.uri)} error=$error');
  } finally {
    scaled?.dispose();
    image.dispose();
    _thumbCopyQueued.remove(job.uri);
  }
}

Future<void> evictCloudThumbnailCopy(String uri) async {
  _thumbCopyDims.remove(uri);
  await cloudDiskCache.remove(_thumbCopyDataKey(uri));
  await cloudDiskCache.remove(_thumbCopyMetaKey(uri));
}

// The local cache directory was wiped from the settings page: forget what has
// been written this session, otherwise the in-memory dimensions would keep
// skipping the copy that no longer exists.
void resetCloudThumbnailCaches() {
  // invalidates the encodes already running: they would otherwise write their
  // copies back into the cache this reset just emptied
  _thumbCopyGeneration++;
  _thumbCopyDims.clear();
  _thumbCopyQueued.clear();
  _thumbCopyIdleTimer?.cancel();
  _thumbCopyIdleTimer = null;
  for (final job in _thumbCopyJobs) {
    job.image.dispose();
  }
  _thumbCopyJobs.clear();
  for (final key in _decodedSpriteSheets.keys.toList()) {
    final entry = _decodedSpriteSheets.remove(key)!;
    entry.evicted = true;
    if (entry.refs <= 0 && !entry.disposed) {
      entry.disposed = true;
      entry.image.dispose();
    }
  }
}

// runs in a separate isolate. The pixels already have their final size (the
// scaling happens on the GPU before the readback), so this only encodes.
Uint8List? _encodeThumbnailJpeg(Uint8List rgba, int width, int height) {
  try {
    final image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
      order: img.ChannelOrder.rgba,
    );
    return Uint8List.fromList(img.encodeJpg(image, quality: 85));
  } catch (_) {
    return null;
  }
}

// ---- decoded sprite sheets ----
//
// Every video tile used to decode its whole sprite sheet on its own, and again
// each time the mosaic reflowed its rows. The decoded images are now shared and
// kept in a small reference-counted cache, and each one is decoded for the size
// a cell is actually shown at (not a fixed 2048px cap).
class CloudSpriteSheetHandle {
  final ui.Image image;
  final int cols;
  final int rows;
  final void Function() release;

  const new({
    required this.image,
    required this.cols,
    required this.rows,
    required this.release,
  });
}

class _DecodedSpriteSheet {
  final String key;
  final ui.Image image;
  final int cols;
  final int rows;
  int refs = 1;
  bool evicted = false;
  bool disposed = false;

  new({
    required this.key,
    required this.image,
    required this.cols,
    required this.rows,
  });
}

const int _maxDecodedSpriteSheets = 8;
// a sheet is one JPEG holding many cells, so decoded size is what matters, not
// the number of sheets
const int _maxDecodedSpriteBytes = 64 << 20;
final Map<String, _DecodedSpriteSheet> _decodedSpriteSheets = {};
// the load in progress, shared so a second tile does not decode the same sheet
// again. It resolves to the cached entry, not to a handle: every caller owns
// its own reference (and its own handle), otherwise releasing one caller's
// handle could dispose an image another tile is still drawing.
final Map<String, Future<_DecodedSpriteSheet?>> _spriteSheetLoads = {};

// Decodes (or reuses) the sheet of a video for a cell of about `cellDim` pixels.
// The returned handle must be released once its tile no longer draws it.
// Nearby tile sizes share one decode: the sheet is decoded in steps of 64px
// per cell. Exposed so a resized tile does not reload a sheet it can reuse.
int cloudSpriteCellBucket(int cellDim) => ((cellDim / 64).ceil() * 64).clamp(64, 1024);

Future<CloudSpriteSheetHandle?> acquireCloudSpriteSheet(String uri, {required int cellDim}) async {
  final bucket = cloudSpriteCellBucket(cellDim);
  final key = '$uri|$bucket';
  final existing = _decodedSpriteSheets.remove(key);
  if (existing != null) {
    existing.refs++;
    _decodedSpriteSheets[key] = existing;
    return _spriteSheetHandle(existing);
  }
  final pending = _spriteSheetLoads[key];
  if (pending != null) {
    // share the decode, not the reference: each caller gets a handle of its
    // own, so the last one to release (not the first) owns the disposal
    final entry = await pending;
    if (entry == null) return null;
    if (entry.disposed) {
      // the sheet was dropped (its video changed or the cache was reset)
      // while it loaded: load the current one instead of handing out a
      // disposed image
      return acquireCloudSpriteSheet(uri, cellDim: cellDim);
    }
    entry.refs++;
    return _spriteSheetHandle(entry);
  }
  final future = _loadDecodedSpriteSheet(key, uri, bucket);
  _spriteSheetLoads[key] = future;
  try {
    final entry = await future;
    if (entry == null) return null;
    // this caller created the entry with one reference (see _DecodedSpriteSheet)
    return _spriteSheetHandle(entry);
  } finally {
    // the map stores the Future itself, so the removed value is ignored: every
    // caller already awaits it
    if (identical(_spriteSheetLoads[key], future)) _spriteSheetLoads.remove(key)?.ignore();
  }
}

Future<_DecodedSpriteSheet?> _loadDecodedSpriteSheet(String key, String uri, int cellDim) async {
  final loaded = await loadCloudSpriteSheet(uri, cellDim: cellDim);
  if (loaded == null) return null;
  final (image, cols, rows) = loaded;
  // a sheet that was already decoded for this key while this load ran (or a
  // reset in between) wins: drop the duplicate image instead of leaking it
  final raced = _decodedSpriteSheets[key];
  if (raced != null) {
    image.dispose();
    raced.refs++;
    return raced;
  }
  final entry = _DecodedSpriteSheet(key: key, image: image, cols: cols, rows: rows);
  _decodedSpriteSheets[key] = entry;
  _trimDecodedSpriteSheets();
  return entry;
}

CloudSpriteSheetHandle _spriteSheetHandle(_DecodedSpriteSheet entry) {
  var released = false;
  return CloudSpriteSheetHandle(
    image: entry.image,
    cols: entry.cols,
    rows: entry.rows,
    release: () {
      if (released) return;
      released = true;
      entry.refs--;
      if (entry.refs > 0) return;
      if (entry.evicted) {
        if (!entry.disposed) {
          entry.disposed = true;
          entry.image.dispose();
        }
      } else {
        _trimDecodedSpriteSheets();
      }
    },
  );
}

int _decodedSpriteBytes() {
  var total = 0;
  for (final entry in _decodedSpriteSheets.values) {
    total += entry.image.width * entry.image.height * 4;
  }
  return total;
}

void _trimDecodedSpriteSheets() {
  while (_decodedSpriteSheets.length > _maxDecodedSpriteSheets || _decodedSpriteBytes() > _maxDecodedSpriteBytes) {
    String? victim;
    for (final entry in _decodedSpriteSheets.entries) {
      if (entry.value.refs <= 0) {
        victim = entry.key;
        break;
      }
    }
    // every sheet is still drawn by a tile: allow the temporary overshoot
    if (victim == null) return;
    final entry = _decodedSpriteSheets.remove(victim)!;
    if (!entry.disposed) {
      entry.disposed = true;
      entry.image.dispose();
    }
  }
}

// Drops the decoded copies of a video's sheet (its file was removed or
// replaced), disposing the ones nobody draws any more.
void _forgetDecodedSpriteSheets(String uri) {
  final prefix = '$uri|';
  for (final key in _decodedSpriteSheets.keys.toList()) {
    if (!key.startsWith(prefix)) continue;
    final entry = _decodedSpriteSheets.remove(key)!;
    entry.evicted = true;
    if (entry.refs <= 0 && !entry.disposed) {
      entry.disposed = true;
      entry.image.dispose();
    }
  }
}

// The budget used for the 'no budget' choice, see `applyCloudDecodeBudget`.
//
// It is derived from the device rather than fixed: a quarter of the total RAM,
// kept between 512 MiB and 4 GiB. A small phone then still evicts instead of
// being killed by the system, while a large one keeps far more decoded
// pictures. One gigabyte is used when the total cannot be read.
int? _unlimitedDecodeBudgetCache;

int get _unlimitedDecodeBudgetBytes => _unlimitedDecodeBudgetCache ??= _resolveUnlimitedDecodeBudget();

int _resolveUnlimitedDecodeBudget() {
  const fallback = 1 << 30;
  try {
    final text = File('/proc/meminfo').readAsStringSync();
    final match = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true).firstMatch(text);
    final totalBytes = (match == null ? 0 : int.parse(match.group(1)!)) * 1024;
    if (totalBytes <= 0) return fallback;
    return (totalBytes ~/ 4).clamp(512 << 20, 4 << 30);
  } catch (_) {
    return fallback;
  }
}

// Applies the user's decoded bitmap budget to Flutter's global image cache.
// The cache evicts the least recently used images above it, which is what
// keeps the 'high'/'original' qualities from exhausting the heap.
void applyCloudDecodeBudget() {
  // `0` is the user's 'no budget' choice: the cap is a quarter of the device
  // RAM (see `_unlimitedDecodeBudgetBytes`), high enough that the cache stops
  // dropping pictures the user just looked at, while a phone with little memory
  // still evicts before the system kills the process.
  final limitMb = settings.cloudDecodeMemoryLimitMb;
  final bytes = limitMb <= 0 ? _unlimitedDecodeBudgetBytes : limitMb * 1024 * 1024;
  if (imageCache.maximumSizeBytes != bytes) {
    imageCache.maximumSizeBytes = bytes;
  }
}

// URIs whose video frame is being extracted (queued or running), so a tile can
// show a progress indicator instead of an empty placeholder
final ValueNotifier<Set<String>> cloudGeneratingVideoThumbnails = ValueNotifier(const {});
// more than one request for the same video can overlap (a rebuilt tile with a
// different extent, another layout): count them so the first one to finish does
// not clear the spinner while another is still extracting
final Map<String, int> _videoGeneratingCounts = {};

void _setVideoThumbnailGenerating(String uri, bool generating) {
  final before = _videoGeneratingCounts[uri] ?? 0;
  final after = generating ? before + 1 : math.max(0, before - 1);
  if (after <= 0) {
    _videoGeneratingCounts.remove(uri);
  } else {
    _videoGeneratingCounts[uri] = after;
  }
  final wasGenerating = before > 0;
  final isGenerating = after > 0;
  if (wasGenerating == isGenerating) return;
  final next = {...cloudGeneratingVideoThumbnails.value};
  if (isGenerating) {
    next.add(uri);
  } else {
    next.remove(uri);
  }
  cloudGeneratingVideoThumbnails.value = next;
}

// URIs whose sprite sheet is being fetched, so the tile can show a spinner for
// that button while it runs. Only the sheet is downloaded; the animation itself
// just crops its cells on screen (no re-encoding), so there is nothing to build.
final ValueNotifier<Set<String>> cloudGeneratingSpriteAnimations = ValueNotifier(const {});

// bumped when a sprite sheet is dropped or invalidated globally (order change,
// quality change), so every tile re-checks whether it should animate
final ValueNotifier<int> cloudSpriteAnimationsVersion = ValueNotifier(0);
// the URIs whose sheet just finished downloading: only the tiles of those
// videos need to re-check (a global bump made every video tile stat the disk
// once per downloaded sheet, which is quadratic while a folder auto-loads)
final ValueNotifier<Set<String>> cloudSpriteAnimationUpdates = ValueNotifier(const {});

void _setSpriteAnimationGenerating(String uri, bool generating) {
  final before = cloudGeneratingSpriteAnimations.value.contains(uri);
  if (before == generating) return;
  final next = {...cloudGeneratingSpriteAnimations.value};
  if (generating) {
    next.add(uri);
  } else {
    next.remove(uri);
  }
  cloudGeneratingSpriteAnimations.value = next;
}

// The animation needs only the sprite sheet file, so its cache key is the sheet
// URL. The playback speed/order are applied at draw time and do not affect the
// cached bytes, so changing them never forces a re-download.
String _spriteSheetKey(String uri) => '${CloudAwareMediaFetchService._spriteAnimationCachePrefix}$uri';

// Whether a video already has its sprite sheet downloaded, so the tile can
// animate from it instead of showing the static frame.
Future<bool> hasCloudSpriteAnimation(String uri) async {
  if (!isCloudUri(uri)) return false;
  return cloudDiskCache.has(_spriteSheetKey(uri));
}

// Drops the downloaded sprite sheet of a video (e.g. its sheet changed or was
// removed), so the tile falls back to the static frame.
Future<void> evictCloudSpriteAnimation(String uri) async {
  await cloudDiskCache.remove(_spriteSheetKey(uri));
  _forgetDecodedSpriteSheets(uri);
  EntryCache.evict(uri);
  cloudSpriteAnimationsVersion.value++;
}

// drops the cached payload of a cloud entry (the extracted video frame, the
// downloaded sprite sheet and any downloaded image bytes), so the next request
// fetches it again
Future<void> evictCloudThumbnail(String uri, {bool video = false}) async {
  await cloudDiskCache.remove('${CloudAwareMediaFetchService._videoThumbnailCachePrefix}$uri');
  await cloudDiskCache.remove(_spriteSheetKey(uri));
  await cloudDiskCache.remove(uri);
  await evictCloudThumbnailCopy(uri);
  _forgetDecodedSpriteSheets(uri);
  cloudSpriteAnimationsVersion.value++;
  // a forced rebuild must replace the shared copy too, otherwise the next visit
  // would immediately load the stale one again
  if (video) {
    await cloudMediaCache.remove(uri);
  }
}

// Drops the local payload of one entry (extracted frame, sprite sheet and the
// downloaded original bytes) without touching the shared WebDAV mirror. The
// decoded bitmaps are dropped too, so the next resolve decodes the new bytes.
Future<void> evictCloudThumbnailLocal(PurerEntry entry) async {
  final uri = entry.uri;
  await cloudDiskCache.remove('${CloudAwareMediaFetchService._videoThumbnailCachePrefix}$uri');
  await cloudDiskCache.remove(_spriteSheetKey(uri));
  await cloudDiskCache.remove(uri);
  await evictCloudThumbnailCopy(uri);
  _forgetDecodedSpriteSheets(uri);
  EntryCache.evict(uri);
}

// Drops the local payloads under a folder subtree. A folder rename or move
// changes every URL below it; the browser only dropped its in-memory snapshots,
// so the old URLs' frames, sheets and copies stayed on disk until the budget
// evicted them. `uris` are the entries the page knew about.
Future<void> evictCloudThumbnailLocalForUris(Iterable<String> uris) async {
  for (final uri in uris) {
    await cloudDiskCache.remove('${CloudAwareMediaFetchService._videoThumbnailCachePrefix}$uri');
    await cloudDiskCache.remove(_spriteSheetKey(uri));
    await cloudDiskCache.remove(uri);
    await evictCloudThumbnailCopy(uri);
    _forgetDecodedSpriteSheets(uri);
    EntryCache.evict(uri);
  }
}

// Drops the shared-cache entries of several videos with one mirror listing per
// folder (bulk actions would otherwise cost one PROPFIND per video).
Future<void> evictCloudThumbnailsShared(Iterable<PurerEntry> entries) async {
  final byFolder = <String, List<String>>{};
  for (final entry in entries) {
    if (!entry.isVideo) continue;
    byFolder.putIfAbsent(CloudSettings.cloudParentUrl(entry.uri), () => []).add(CloudMediaCache.nameFor(entry.uri));
  }
  for (final item in byFolder.entries) {
    await cloudMediaCache.removeMany(item.key, item.value);
  }
}

// Local and shared cleanup of several entries (deleted files, or thumbnails
// that are about to be regenerated).
Future<void> evictCloudThumbnails(Iterable<PurerEntry> entries) async {
  final list = entries.toList();
  for (final entry in list) {
    await evictCloudThumbnailLocal(entry);
  }
  await evictCloudThumbnailsShared(list);
  cloudSpriteAnimationsVersion.value++;
}

// Decodes the downloaded sprite sheet of a video, bounded so a huge sheet
// cannot allocate tens of megabytes. The tile draws cells straight from the
// returned image (no per-frame image allocation). The sheet is decoded so one
// cell is about `cellDim` pixels, instead of at a fixed size that was far
// larger than most tiles.
Future<(ui.Image, int, int)?> loadCloudSpriteSheet(String uri, {required int cellDim}) async {
  final service = mediaFetchService;
  if (service is! CloudAwareMediaFetchService) return null;
  final bytes = await service.cachedSpriteSheet(uri);
  if (bytes == null || bytes.isEmpty) return null;
  final layout = await service.cachedSpriteLayout(uri);
  if (layout == null) return null;
  final (cols, rows) = layout;
  if (cols <= 0 || rows <= 0) return null;
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final longest = math.max(descriptor.width, descriptor.height);
    // a cell must have enough pixels for the tile, so the sheet needs
    // `cellDim` per row/column at least; still bounded so a huge sheet cannot
    // allocate tens of megabytes
    final targetLongest = (cellDim * math.max(cols, rows)).clamp(64, 2048);
    final scale = longest > targetLongest ? targetLongest / longest : 1.0;
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    final frame = await codec.getNextFrame();
    return (frame.image, cols, rows);
  } catch (error) {
    purerLog.warn(PurerLogCategory.thumbnail, '雪碧图解码失败 ${PurerLog.redactUrl(uri)} error=$error');
    return null;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

// drops the downloads of entries the user has left (a folder change), so they
// stop competing with the listing of the folder being opened.
//
// `force` also drops the transfers that were started with `cancelable: false`
// (the full-screen viewer's). The viewer passes it when it closes: nothing can
// display those pictures any more, so leaving them running only burns traffic
// and keeps the grid behind it busy.
void abandonCloudImages(Iterable<String> uris, {bool force = false}) => cloudImageLoader.abandon(uris, force: force);

// whether a thumbnail already exists for this video, locally or in the shared
// mirror, without downloading anything
Future<bool> cloudVideoThumbnailExists(String uri) async {
  if (await cloudDiskCache.has('${CloudAwareMediaFetchService._videoThumbnailCachePrefix}$uri')) return true;
  return cloudMediaCache.hasFrame(uri);
}

// stores a frame captured while the user was watching the video, so the grid can
// show a thumbnail without asking the server to extract one
Future<void> saveCloudVideoThumbnail(String uri, Uint8List bytes, {int? durationMillis}) async {
  // a frame already there (scraped, extracted, or captured on an earlier exit)
  // must not be replaced: the upload would spend traffic to overwrite the same
  // mirror file
  if (await cloudVideoThumbnailExists(uri)) return;
  await cloudDiskCache.put('${CloudAwareMediaFetchService._videoThumbnailCachePrefix}$uri', bytes);
  await cloudMediaCache.put(
    uri,
    bytes,
    durationMillis: durationMillis ?? settings.cloudVideoDuration(uri),
    contentType: CloudAwareMediaFetchService._imageContentType(bytes),
  );
}

// drops the queued thumbnail extractions of entries the user has left, so the
// app stops generating for a folder that is no longer on screen
void abandonCloudVideoThumbnails(Iterable<String> uris) {
  final service = mediaFetchService;
  if (service is CloudAwareMediaFetchService) {
    service.abandonVideoThumbnails(uris);
  }
}

// thrown when the user left the folder an extraction belongs to
class _VideoThumbnailAbandoned implements Exception {
  const new();
}

// why an extraction did not produce a usable frame: the scrape page shows the
// reason per video so a failing library can be diagnosed instead of just
// counted
enum CloudVideoThumbnailFailure {
  disabled('自动抽帧已关闭'),
  cooldown('冷却中，稍后自动重试'),
  timeout('服务器响应超时'),
  rateLimited('服务器限流（429）'),
  auth('认证失败（401/403），请检查账号密码'),
  notFound('文件不存在（404）'),
  server('服务器错误（5xx）'),
  noFrame('无法解码视频（格式不支持或服务器不支持定位）'),
  abandoned('已取消'),
  unknown('未知错误');

  final String label;

  new(this.label);
}

class CloudVideoThumbnailResult {
  final Uint8List? bytes;
  // the frame was already available locally or in the shared cache
  final bool cached;
  final CloudVideoThumbnailFailure? failure;
  final String? message;
  final int attempts;
  // position (percent of the duration) of the frame that was kept
  final double? percent;
  final int? durationMillis;
  final int? width;
  final int? height;
  // 'platform' or 'mpv'
  final String? method;

  const new({
    this.bytes,
    this.cached = false,
    this.failure,
    this.message,
    this.attempts = 0,
    this.percent,
    this.durationMillis,
    this.width,
    this.height,
    this.method,
  });

  bool get ok => bytes != null;

  CloudVideoThumbnailResult withProgress({int? durationMillis, int? width, int? height}) {
    return CloudVideoThumbnailResult(
      bytes: bytes,
      cached: cached,
      failure: failure,
      message: message,
      attempts: attempts,
      percent: percent,
      durationMillis: durationMillis ?? this.durationMillis,
      width: width ?? this.width,
      height: height ?? this.height,
      method: method,
    );
  }
}

// What one "animate sprite thumbnails" action achieved for a folder.
class CloudSpriteAnimationSummary {
  final int generated;
  // videos of the folder without a sprite sheet (their thumbnail is untouched)
  final int skipped;
  final int failed;

  const new({this.generated = 0, this.skipped = 0, this.failed = 0});
}

// Decorates the platform media fetch service so that remote URIs
// (WebDAV entries) are served from the network while every other URI
// keeps using the platform implementation unchanged.
class CloudAwareMediaFetchService implements MediaFetchService {
  // the platform stream carries a one byte trailer describing the payload
  // (should match `FORMAT_BYTE_*` on the Android side)
  static const int _formatByteEncoded = 0xCA;
  static const int _formatByteDecoded = 0xFE;
  static const int _rawFrameMaxDim = 1024;
  // smallest extent a frame is extracted at, so a frame cached from a small
  // list tile still looks right in the grid and the mosaic
  static const double _minVideoThumbnailExtent = 256;

  // remote servers can rate limit aggressive clients (AList/OpenList expose such
  // a limit), and one frame extraction costs several round trips, so the budget
  // is generous; extractions are also serialized below so the limit is shared
  // rather than multiplied
  static const _videoThumbnailTimeout = Duration(seconds: 45);
  static const _videoThumbnailCooldown = Duration(seconds: 30);
  // a timeout is usually a slow/rate limited server rather than a file that
  // cannot be thumbnailed: retry it sooner than a decode failure, but not so
  // soon that another streaming read is queued while the platform retriever
  // (which Dart cannot cancel) may still be reading the file
  static const _videoThumbnailTimeoutCooldown = Duration(seconds: 60);
  // an automatic extraction that keeps failing backs off further, up to this
  static const _maxVideoThumbnailCooldown = Duration(minutes: 30);
  // extracted frames live in `cloudDiskCache`, so they survive a restart
  static const _videoThumbnailCachePrefix = 'video-thumb:';
  // looping GIF built from a scraped sprite sheet, kept separately from the
  // static frame so it can be shown instead of it once the user asks for it
  static const _spriteAnimationCachePrefix = 'video-sprite:';
  // how many sprite sheets are converted to animations at once (each runs in
  // its own isolate via `compute`, so this bounds CPU and memory)
  static const int _spriteAnimationConcurrency = 3;
  // the looping animation replays at a fixed rate set by the user (default 2
  // frames/s), independent of the video duration
  static const _durationProbeTimeout = Duration(seconds: 20);
  // At most this many frame extractions run at once. The tile path and the
  // scraper share this budget, on top of the per-folder rate limit, so
  // browsing and scraping never multiply the load on the server.
  //
  // It used to equal `ServicePolicy.concurrentTaskMax`, and the native read a
  // single extraction performs takes one of those same global slots
  // (`getThumbnailBytes` is queued at `getVideoThumbnail`). Four extractions
  // therefore occupied every slot for up to the 45 s timeout, and the image
  // thumbnails of the folder being looked at could not start at all. Keeping
  // three slots free is what makes the grid paint while videos are extracted.
  static const int _videoExtractionMax = ServicePolicy.concurrentTaskMax - 3;
  int _videoExtractionRunning = 0;
  final Queue<Completer<void>> _videoExtractionWaiters = Queue();
  // shared-cache uploads started by a tile, so a scrape can wait for them
  // before listing the mirror instead of re-extracting the same video
  final Map<String, Future<void>> _frameUploads = {};

  final MediaFetchService _delegate;
  final Map<String, DateTime> _videoThumbCooldown = {};
  // durations already probed in this session, so a grid of tiles does not probe
  // the same video over and over
  final Set<String> _durationProbed = {};
  // long sessions over large libraries must not keep every failed video and
  // every probed duration forever
  static const int _maxCooldownEntries = 4000;
  static const int _maxDurationProbed = 4000;

  // consecutive failures per video: the cooldown doubles on each one, so a
  // video that cannot be thumbnailed is not re-read on every rebuild, folder
  // visit or retry. Without this, a single failing file could keep the
  // connection busy for as long as the folder stayed open.
  final Map<String, int> _videoThumbFailureCount = {};

  void _rememberCooldown(String uri, Duration duration) {
    var failures = (_videoThumbFailureCount[uri] ?? 0) + 1;
    if (_videoThumbFailureCount.length >= _maxCooldownEntries) {
      _videoThumbFailureCount.removeWhere((key, _) => !_videoThumbCooldown.containsKey(key));
      if (_videoThumbFailureCount.length >= _maxCooldownEntries) {
        _videoThumbFailureCount.remove(_videoThumbFailureCount.keys.first);
      }
    }
    _videoThumbFailureCount[uri] = failures;
    var delay = duration;
    for (var i = 1; i < failures && delay < _maxVideoThumbnailCooldown; i++) {
      delay *= 2;
    }
    if (delay > _maxVideoThumbnailCooldown) delay = _maxVideoThumbnailCooldown;
    final now = DateTime.now();
    if (_videoThumbCooldown.length >= _maxCooldownEntries) {
      _videoThumbCooldown.removeWhere((_, until) => !now.isBefore(until));
      if (_videoThumbCooldown.length >= _maxCooldownEntries) {
        _videoThumbCooldown.remove(_videoThumbCooldown.keys.first);
      }
    }
    _videoThumbCooldown[uri] = now.add(delay);
  }

  // a frame was extracted (or the user asked for a fresh one): the video is
  // readable again, so the backoff starts from the base delay next time
  void _clearCooldown(String uri) {
    _videoThumbCooldown.remove(uri);
    _videoThumbFailureCount.remove(uri);
  }

  // extraction rate limit: minimum interval between starts per folder. The
  // rate is read on every acquire so a change applies to the next extraction
  // (and to the scraper). A minimum interval yields a steady N per second
  // instead of a burst of N requests at the start of every second.
  final Map<String, DateTime> _videoThumbnailLastStart = {};

  // generation per entry, bumped when the user leaves the folder it belongs to,
  // so queued extractions of that folder are dropped
  final Map<String, int> _abandonedVideoGeneration = {};

  new(this._delegate);

  @override
  Future<PurerEntry?> getEntry(String uri, String? mimeType, {bool allowUnsized = false}) {
    if (isCloudUri(uri)) return Future.value(null);
    return _delegate.getEntry(uri, mimeType, allowUnsized: allowUnsized);
  }

  @override
  Future<Uint8List> getOriginalBytes(PurerEntry entry) {
    if (isCloudUri(entry.uri)) return cloudImageLoader.bytesFor(entry.uri, cancelable: false);
    return _delegate.getOriginalBytes(entry);
  }

  @override
  Future<ui.Codec> getFullImage({
    required bool decoded,
    required ImageRequest request,
    required ImageDecoderCallback decode,
  }) {
    if (isCloudUri(request.uri)) {
      return cloudImageLoader.loadFullImage(request, decode);
    }
    return _delegate.getFullImage(decoded: decoded, request: request, decode: decode);
  }

  @override
  Future<ui.Codec> getRegion({
    required bool decoded,
    required RegionProviderKey request,
    required ImageDecoderCallback decode,
    Object? taskKey,
    int? priority,
  }) {
    // remote entries never use tiling (see `ExtraPurerEntryProps.useTiles`)
    if (isCloudUri(request.uri)) {
      throw UnreportedStateError('region requests are not supported for remote entries uri=${request.uri}');
    }
    return _delegate.getRegion(decoded: decoded, request: request, decode: decode, taskKey: taskKey, priority: priority);
  }

  @override
  Future<ui.Codec> getThumbnail({
    required bool decoded,
    required ThumbnailProviderKey request,
    ImageDecoderCallback? decode,
    Object? taskKey,
    int? priority,
  }) {
    if (isCloudUri(request.uri)) {
      if (MimeTypes.isVideo(request.mimeType)) {
        return _getCloudVideoThumbnail(
          decoded: decoded,
          request: request,
          decode: decode,
          taskKey: taskKey,
          priority: priority,
        );
      }
      return cloudImageLoader.loadThumbnail(request, decode, taskKey, priority);
    }
    return _delegate.getThumbnail(decoded: decoded, request: request, decode: decode, taskKey: taskKey, priority: priority);
  }

  @override
  Future<Uint8List> getThumbnailBytes({
    required bool decoded,
    required ThumbnailProviderKey request,
    String? uriOverride,
    Map<String, String>? httpHeaders,
    double? previewFraction,
    Object? taskKey,
    int? priority,
  }) {
    return _delegate.getThumbnailBytes(
      decoded: decoded,
      request: request,
      uriOverride: uriOverride,
      httpHeaders: httpHeaders,
      previewFraction: previewFraction,
      taskKey: taskKey,
      priority: priority,
    );
  }

  @override
  Future<int?> getVideoDuration(String uri, {Map<String, String>? httpHeaders}) => _delegate.getVideoDuration(uri, httpHeaders: httpHeaders);

  // remote videos are extracted as a frame by the platform, which needs the
  // playable URL and the auth headers of the owning server. The extracted frame
  // is cached on disk so that a restart does not fetch it again, and libmpv is
  // used as a fallback for containers the platform cannot decode.

  // abandons the queued extractions of entries the user has left. Nothing is
  // cancelled mid-flight (a platform call cannot be aborted), but the rest of
  // the queue is dropped instead of hitting the server.
  void abandonVideoThumbnails(Iterable<String> uris) {
    for (final uri in uris) {
      _abandonedVideoGeneration[uri] = (_abandonedVideoGeneration[uri] ?? 0) + 1;
    }
    if (_abandonedVideoGeneration.length > 4000) {
      _abandonedVideoGeneration.clear();
    }
  }

  int _generationOf(String uri) => _abandonedVideoGeneration[uri] ?? 0;

  void _throwIfAbandoned(int generation, String uri) {
    if (generation != _generationOf(uri)) {
      throw const _VideoThumbnailAbandoned();
    }
  }

  static String _folderOf(String uri) => CloudSettings.cloudParentUrl(uri);

  // waits until another extraction may start for this folder, then records
  // this one. The minimum interval (1/rate) keeps the server at the configured
  // rate, steadily, instead of releasing a whole second's budget at once.
  Future<void> _acquireVideoThumbnailRate(String uri) async {
    // the same rule for browsing and scraping: the video's own folder
    final folder = _folderOf(uri);
    while (true) {
      final now = DateTime.now();
      final rate = settings.cloudThumbnailRateForFolder(folder);
      final interval = Duration(microseconds: (Duration.microsecondsPerSecond / rate).round());
      final last = _videoThumbnailLastStart[folder];
      if (last == null || now.difference(last) >= interval) {
        _videoThumbnailLastStart[folder] = now;
        if (_videoThumbnailLastStart.length > 2000) {
          _videoThumbnailLastStart.removeWhere((_, started) => now.difference(started) > const Duration(minutes: 1));
        }
        return;
      }
      await Future<void>.delayed(last.add(interval).difference(now));
    }
  }

  // local disk cache first, then the optional shared WebDAV cache. A frame
  // found remotely is copied into the local cache so the next visit is local.
  Future<Uint8List?> _cachedVideoThumbnailBytes(String uri) async {
    final cacheKey = '$_videoThumbnailCachePrefix$uri';
    final local = await cloudDiskCache.get(cacheKey);
    if (local != null) return local;
    final remote = await cloudMediaCache.get(uri);
    if (remote != null) {
      unawaited(cloudDiskCache.put(cacheKey, remote));
      return remote;
    }
    return null;
  }

  // the uniformity analysis is advisory (it only decides whether another
  // position is worth trying): a failure there must never turn an extracted
  // frame into a failed thumbnail
  static Future<FrameAnalysis?> _safeAnalyze(Uint8List bytes, String uri) async {
    try {
      return await analyzeFrame(bytes);
    } catch (error) {
      purerLog.warn(PurerLogCategory.thumbnail, '画面分析失败 ${PurerLog.redactUrl(uri)} error=$error');
      return null;
    }
  }

  static CloudVideoThumbnailFailure _classifyFailure(Object error) {
    if (error is TimeoutException) return CloudVideoThumbnailFailure.timeout;
    if (error is CloudAbortException) return CloudVideoThumbnailFailure.abandoned;
    if (error is CloudException) {
      final status = error.statusCode;
      if (status == 401 || status == 403) return CloudVideoThumbnailFailure.auth;
      if (status == 404) return CloudVideoThumbnailFailure.notFound;
      if (status == 408) return CloudVideoThumbnailFailure.timeout;
      if (status == 429) return CloudVideoThumbnailFailure.rateLimited;
      if (status != null && status >= 500) return CloudVideoThumbnailFailure.server;
      return CloudVideoThumbnailFailure.unknown;
    }
    // `PlatformException` from the native extractor: the container could not be
    // decoded, or the server did not give it the bytes it needed
    return CloudVideoThumbnailFailure.noFrame;
  }

  // The platform answers with a payload carrying a one byte format trailer:
  // usually an encoded JPEG/PNG, but it falls back to raw pixels when the
  // bitmap cannot be compressed (HDR/10 bit frames, unusual color spaces).
  // Raw pixels are not a decodable image, so they are re-encoded to PNG here;
  // the trailer is stripped from encoded payloads too.
  static Future<Uint8List?> _normalizeFramePayload(Uint8List payload, String uri) async {
    if (payload.isEmpty) return null;
    final trailer = payload.last;
    if (trailer == _formatByteEncoded) {
      if (payload.length <= 1) return null;
      // strip the trailer: some decoders reject bytes after the image data
      return Uint8List.sublistView(payload, 0, payload.length - 1);
    }
    if (trailer != _formatByteDecoded) {
      // not a payload in this format: accept it only if it really is an image,
      // otherwise let the caller try libmpv instead of handing garbage to the
      // decoder (which would be reported as an undecodable frame)
      return _looksLikeEncodedImage(payload) ? payload : null;
    }
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await InteropDecoding.rawBytesToDescriptor(payload);
      if (descriptor == null) return null;
      final width = descriptor.width;
      final height = descriptor.height;
      final longest = math.max(width, height);
      final scale = longest > _rawFrameMaxDim ? _rawFrameMaxDim / longest : 1.0;
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) return null;
      purerLog.info(PurerLogCategory.thumbnail, '抽帧返回原始像素，已重新编码为 PNG ${PurerLog.redactUrl(uri)}');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (error) {
      purerLog.warn(PurerLogCategory.thumbnail, '原始像素帧无法转换 ${PurerLog.redactUrl(uri)} error=$error');
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
    }
  }

  static bool _looksLikeEncodedImage(Uint8List bytes) {
    if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true; // JPEG
    if (bytes.length >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A) {
      return true; // PNG
    }
    if (bytes.length >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
      return true; // WebP
    }
    if (bytes.length >= 4 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) return true; // GIF
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) return true; // BMP
    return false;
  }

  // first bytes of a payload, for a failure report that says what was actually
  // produced (JPEG starts with ffd8, PNG with 89504e47)
  static String _hexHead(Uint8List bytes) {
    final count = math.min(4, bytes.length);
    return [for (var i = 0; i < count; i++) bytes[i].toRadixString(16).padLeft(2, '0')].join();
  }

  static String _imageContentType(Uint8List bytes) {
    // `put` names the file `.jpg`, but a frame re-encoded from libmpv is a PNG:
    // the server should serve the right type
    if (bytes.length > 3 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) return 'image/png';
    return 'image/jpeg';
  }

  Future<ui.Codec> _getCloudVideoThumbnail({
    required bool decoded,
    required ThumbnailProviderKey request,
    ImageDecoderCallback? decode,
    Object? taskKey,
    int? priority,
  }) async {
    final uri = request.uri;
    final decoder = CloudImageLoader.decoderFor(decode);
    final maxDim = CloudImageLoader.thumbnailMaxDim(request.extent);
    final cacheKey = '$_videoThumbnailCachePrefix$uri';
    final cached = await _cachedVideoThumbnailBytes(uri);
    if (cached != null) {
      try {
        final codec = await CloudImageLoader.decodeBounded(cached, decoder, maxDim);
        // a cached frame may predate the duration cache: fill it in without
        // holding the tile
        unawaited(_ensureDuration(uri, request.mimeType));
        return codec;
      } catch (_) {
        // drop a corrupt entry so the next attempt extracts a fresh frame
        purerLog.warn(PurerLogCategory.thumbnail, '缓存帧无法解码，重新抽帧 ${PurerLog.redactUrl(uri)}');
        unawaited(cloudDiskCache.remove(cacheKey));
        unawaited(cloudMediaCache.remove(uri));
      }
    }

    // automatic extraction is the expensive, server-hitting part, so it can be
    // turned off; a frame already known (captured while watching, or cached
    // from an earlier extraction) is still served
    if (!settings.cloudVideoThumbnails) {
      throw const CloudException('automatic video thumbnails are disabled');
    }

    final cooldownUntil = _videoThumbCooldown[uri];
    if (cooldownUntil != null && DateTime.now().isBefore(cooldownUntil)) {
      throw const CloudException('video thumbnail temporarily unavailable');
    }

    final generation = _generationOf(uri);
    final started = DateTime.now();
    _setVideoThumbnailGenerating(uri, true);
    try {
      final result = await _extractVideoFrame(
        uri: uri,
        mimeType: request.mimeType,
        // a frame extracted for a small tile is reused by every other layout
        // (the decoded bitmap is never upscaled), so extract at least at the
        // size the scraper uses
        extentDip: math.max(request.extent, _minVideoThumbnailExtent),
        basePercent: settings.cloudVideoThumbnailPercent,
        generation: generation,
        taskKey: taskKey,
        priority: priority,
      );
      if (!result.ok) {
        throw CloudException(result.failure?.label ?? 'failed to extract a video frame');
      }
      final bytes = result.bytes!;
      // the video is readable again: drop the failure backoff for it
      _clearCooldown(uri);
      final codec = await CloudImageLoader.decodeBounded(bytes, decoder, maxDim);
      // only cache a frame that decoded, so a bad entry cannot wedge the tile
      // same persistence as the scraper, so a frame created while browsing
      // is named, cached and uploaded exactly like a scraped one
      final upload = _persistFrame(uri, request.mimeType, result, probeDurationFallback: true);
      _trackFrameUpload(uri, upload);
      unawaited(upload);
      _logVideoThumbnail(uri, started, 'extracted', extra: 'percent=${result.percent?.toStringAsFixed(0)} attempts=${result.attempts} method=${result.method} bytes=${bytes.length}');
      return codec;
    } catch (error) {
      if (error is _VideoThumbnailAbandoned) {
        // the folder was left before this extraction started: not its fault
        _logVideoThumbnail(uri, started, 'abandoned');
        rethrow;
      }
      final failure = _classifyFailure(error);
      // a task paused while the tile scrolled away never completes, so the
      // timeout above fires without the file being at fault: do not back it off
      final isTimeout = error is TimeoutException;
      final pausedDuringWait = isTimeout && taskKey != null && servicePolicy.isPaused(taskKey);
      if (!pausedDuringWait && failure != CloudVideoThumbnailFailure.cooldown) {
        _rememberCooldown(uri, isTimeout ? _videoThumbnailTimeoutCooldown : _videoThumbnailCooldown);
      }
      _logVideoThumbnail(uri, started, 'failed', extra: 'reason=${failure.name} timeout=$isTimeout paused=$pausedDuringWait message=$error');
      rethrow;
    } finally {
      _setVideoThumbnailGenerating(uri, false);
    }
  }

  // Extractions in flight, keyed by video and folder visit.
  //
  // The same video can be requested several times at once (its tile, a tile
  // rebuilt at another extent, and the scraper). Each request used to start its
  // own streaming read of the file, which is what kept the network busy for a
  // long time after one extraction failed. Now they share a single read.
  final Map<String, Future<CloudVideoThumbnailResult>> _inflightExtractions = {};

  // Extracts a frame at the configured position.
  //
  // The platform extractor is used first; when it returns nothing (a container
  // it cannot decode, e.g. some MKV/WebM streams) libmpv is tried, so a video
  // the platform cannot handle is not counted as a failure.
  Future<CloudVideoThumbnailResult> _extractVideoFrame({
    required String uri,
    required String mimeType,
    required double extentDip,
    required double basePercent,
    required int generation,
    Object? taskKey,
    int? priority,
  }) {
    final key = '$uri|$generation';
    final existing = _inflightExtractions[key];
    if (existing != null) return existing;
    final future = _runExtraction(
      uri: uri,
      mimeType: mimeType,
      extentDip: extentDip,
      basePercent: basePercent,
      generation: generation,
      taskKey: taskKey,
      priority: priority,
    );
    _inflightExtractions[key] = future;
    unawaited(
      future
          .whenComplete(() {
            if (identical(_inflightExtractions[key], future)) _inflightExtractions.remove(key);
          })
          .catchError((Object _) => const CloudVideoThumbnailResult(failure: CloudVideoThumbnailFailure.abandoned)),
    );
    return future;
  }

  Future<CloudVideoThumbnailResult> _runExtraction({
    required String uri,
    required String mimeType,
    required double extentDip,
    required double basePercent,
    required int generation,
    Object? taskKey,
    int? priority,
  }) async {
    // visible in the log page's traffic panel: a frame extraction is one of
    // the few tasks whose transfer the app cannot measure, and leaving it out
    // made unexplained network activity look like a leak
    final transfer = cloudTraffic.begin('抽帧', uri);
    try {
      // wait for the folder's rate limit *before* taking a global slot: a
      // folder that has to wait its turn used to hold a slot while doing
      // nothing, starving the other folders
      await _acquireVideoThumbnailRate(uri);
      _throwIfAbandoned(generation, uri);
      await _acquireVideoExtractionSlot();
      try {
        return await _extractVideoFrameUnbounded(
          uri: uri,
          mimeType: mimeType,
          extentDip: extentDip,
          basePercent: basePercent,
          generation: generation,
          taskKey: taskKey,
          priority: priority,
        );
      } finally {
        _releaseVideoExtractionSlot();
      }
    } finally {
      cloudTraffic.finish(transfer);
    }
  }

  Future<void> _acquireVideoExtractionSlot() async {
    if (_videoExtractionRunning < _videoExtractionMax) {
      _videoExtractionRunning++;
      return;
    }
    final completer = Completer<void>();
    _videoExtractionWaiters.add(completer);
    await completer.future;
  }

  void _releaseVideoExtractionSlot() {
    if (_videoExtractionWaiters.isNotEmpty) {
      _videoExtractionWaiters.removeFirst().complete();
    } else if (_videoExtractionRunning > 0) {
      _videoExtractionRunning--;
    }
  }

  Future<CloudVideoThumbnailResult> _extractVideoFrameUnbounded({
    required String uri,
    required String mimeType,
    required double extentDip,
    required double basePercent,
    required int generation,
    Object? taskKey,
    int? priority,
  }) async {
    final source = await cloudRegistry.playbackSource(uri);
    final headers = source.headers.isEmpty ? null : source.headers;
    final request = ThumbnailProviderKey(
      uri: uri,
      mimeType: mimeType,
      pageId: null,
      rotationDegrees: 0,
      isFlipped: false,
      dateModifiedMillis: 0,
      extent: extentDip,
      videoThumbnailMethods: null,
    );

    var attempts = 0;
    CloudVideoThumbnailFailure? lastFailure;
    // a platform call that timed out may still be reading the file on the
    // native side (it cannot be cancelled): see the libmpv fallback below
    var platformTimedOut = false;
    // duration libmpv read while extracting, so the cache file name carries it
    int? mpvDurationMillis;
    String? lastMpvReason;
    String? lastMessage;

    final percent = basePercent.clamp(1.0, 99.0);
    final fraction = percent / 100;
    attempts++;
    _throwIfAbandoned(generation, uri);

    Uint8List? bytes;
    // Android cannot decode AVI/WMV on most devices; asking it anyway burns
    // the full platform timeout. libmpv reads them, so go there directly.
    final mpvFirst = _prefersLibMpv(mimeType);
    var method = mpvFirst ? 'mpv' : 'platform';
    if (mpvFirst) {
      purerLog.debug(PurerLogCategory.thumbnail, 'AVI/WMV 直接使用 libmpv 抽帧 ${PurerLog.redactUrl(uri)} percent=${percent.toStringAsFixed(0)}');
    } else {
      try {
        bytes = await _delegate
            .getThumbnailBytes(
              decoded: false,
              request: request,
              uriOverride: source.url,
              httpHeaders: headers,
              previewFraction: fraction,
              priority: priority ?? ServiceCallPriority.getVideoThumbnail,
            )
            .timeout(_videoThumbnailTimeout);
        if (bytes.isEmpty) bytes = null;
      } catch (error) {
        if (error is _VideoThumbnailAbandoned) rethrow;
        platformTimedOut = error is TimeoutException;
        lastFailure = _classifyFailure(error);
        lastMessage = '$error';
        purerLog.warn(PurerLogCategory.thumbnail, '平台抽帧失败 ${PurerLog.redactUrl(uri)} attempt=$attempts percent=${percent.toStringAsFixed(0)} reason=${lastFailure.name} error=$error');
      }
    }

    if (bytes != null) {
      // the payload may be raw pixels rather than an encoded image
      final pBytes = bytes;
      bytes = await _normalizeFramePayload(pBytes, uri);
      if (bytes == null) {
        purerLog.warn(
          PurerLogCategory.thumbnail,
          '平台抽帧数据无法解析，改用 libmpv ${PurerLog.redactUrl(uri)} attempt=$attempts bytes=${pBytes.length} trailer=0x${pBytes.last.toRadixString(16)}',
        );
      }
    }

    if (bytes == null) {
      if (platformTimedOut) {
        // `timeout` only abandons the Dart future: the platform retriever
        // (`MediaMetadataRetriever` over HTTP) can still be streaming the
        // video. Starting libmpv now would open a second read of the same
        // file and double the traffic on a server that is already too slow.
        purerLog.warn(PurerLogCategory.thumbnail, '平台抽帧超时，跳过 libmpv 后备 ${PurerLog.redactUrl(uri)}');
        return CloudVideoThumbnailResult(
          failure: lastFailure ?? CloudVideoThumbnailFailure.timeout,
          message: lastMessage,
          attempts: attempts,
        );
      }
      // the platform could not extract a frame from this container: let libmpv try
      _throwIfAbandoned(generation, uri);
      bytes = await _libMpvFrameBytes(
        uri: source.url,
        mimeType: mimeType,
        extentDip: extentDip,
        fraction: fraction,
        headers: headers,
        onDuration: (ms) => mpvDurationMillis = ms,
        onFailure: (reason) => lastMpvReason = reason,
      );
      method = 'mpv';
      if (bytes == null) {
        return CloudVideoThumbnailResult(
          failure: lastFailure ?? CloudVideoThumbnailFailure.noFrame,
          message: lastMessage ?? lastMpvReason,
          attempts: attempts,
        );
      }
    }

    var frameBytes = bytes;
    var analysis = await _safeAnalyze(frameBytes, uri);
    if (analysis == null && method != 'mpv') {
      // the platform payload is not a decodable image (unusual pixel format,
      // truncated transfer, ...): ask libmpv for the same position instead of
      // failing a file the platform could actually read
      purerLog.warn(
        PurerLogCategory.thumbnail,
        '平台帧无法解码，改用 libmpv ${PurerLog.redactUrl(uri)} attempt=$attempts bytes=${frameBytes.length} head=${_hexHead(frameBytes)}',
      );
      final fallback = await _libMpvFrameBytes(
        uri: source.url,
        mimeType: mimeType,
        extentDip: extentDip,
        fraction: fraction,
        headers: headers,
        onDuration: (ms) => mpvDurationMillis = ms,
        onFailure: (reason) => lastMpvReason = reason,
      );
      if (fallback != null) {
        frameBytes = fallback;
        method = 'mpv';
        analysis = await _safeAnalyze(frameBytes, uri);
      }
    }
    if (analysis == null) {
      lastFailure = CloudVideoThumbnailFailure.noFrame;
      lastMessage = '抽出的帧无法解码（${frameBytes.length} 字节，来源 $method，头部 ${_hexHead(frameBytes)}）';
      purerLog.warn(
        PurerLogCategory.thumbnail,
        '抽帧结果无法解码 ${PurerLog.redactUrl(uri)} attempt=$attempts percent=${percent.toStringAsFixed(0)} method=$method bytes=${frameBytes.length} head=${_hexHead(frameBytes)}',
      );
      return CloudVideoThumbnailResult(
        failure: lastFailure,
        message: lastMessage,
        attempts: attempts,
      );
    }
    return CloudVideoThumbnailResult(
      bytes: frameBytes,
      attempts: attempts,
      percent: percent,
      durationMillis: mpvDurationMillis,
      width: analysis.width,
      height: analysis.height,
      method: method,
    );
  }

  static bool _prefersLibMpv(String mimeType) {
    switch (mimeType.toLowerCase()) {
      // Android cannot decode these on most devices; asking it anyway burns
      // the full platform timeout. libmpv reads them, so go there directly.
      case 'video/x-msvideo':
      case 'video/avi':
      case 'video/msvideo':
      case 'video/vnd.avi':
      case 'video/x-ms-wmv':
      case 'video/x-ms-asf':
      case 'video/x-ms-wm':
      case 'video/x-ms-wtv':
      case 'video/x-ms-dvr':
      case 'video/x-pn-realvideo':
      case 'video/dv':
      case 'video/mxf':
      case 'video/x-nut':
      case 'video/x-amv':
      case 'video/vnd.radgamettools.bik':
      case 'video/vnd.radgamettools.smacker':
      case 'video/x-roq':
      case 'video/gxf':
      case 'video/x-ivf':
      case 'video/x-yuv4mpeg':
      // HLS: the platform extractor cannot read a playlist, and libmpv
      // follows the playlist and its segments by itself.
      case 'application/vnd.apple.mpegurl':
      case 'application/x-mpegurl':
      case 'video/vnd.apple.mpegurl':
        return true;
      default:
        return false;
    }
  }

  // a frame extracted by libmpv, PNG encoded so the shared cache can store the
  // same bytes the tile decodes
  Future<Uint8List?> _libMpvFrameBytes({
    required String uri,
    required String mimeType,
    required double extentDip,
    required double fraction,
    Map<String, String>? headers,
    void Function(int durationMillis)? onDuration,
    void Function(String reason)? onFailure,
  }) async {
    // libmpv is initialized on first use rather than during app startup
    videoMetadataFetcher.init();
    try {
      // the backend returns the frame already PNG encoded at the tile's size:
      // decoding and re-encoding it here used to repeat the PNG round trip on
      // the UI isolate for every extracted frame
      final bytes = await videoMetadataFetcher
          .getThumbnailBytes(
            uri: uri,
            mimeType: mimeType,
            targetExtentDip: extentDip,
            // a non-empty list is required: with no method the mpv backend
            // looks for nothing and always returns no frame (which used to
            // make every container the platform cannot decode, such as AVI
            // and WMV, fail). `first` is the fallback when seeking fails.
            methods: const [VideoThumbnailMethod.preview, VideoThumbnailMethod.first],
            httpHeaders: headers,
            previewFraction: fraction,
            tempDirectory: await mpvTempDirectory(),
            onDuration: onDuration,
            onFailure: (reason) {
              onFailure?.call(reason);
              purerLog.warn(PurerLogCategory.thumbnail, 'libmpv 未能抽帧 ${PurerLog.redactUrl(uri)} percent=${(fraction * 100).toStringAsFixed(0)} reason=$reason');
            },
          )
          .timeout(_videoThumbnailTimeout);
      if (bytes == null) {
        purerLog.warn(PurerLogCategory.thumbnail, 'libmpv 未返回画面 ${PurerLog.redactUrl(uri)} percent=${(fraction * 100).toStringAsFixed(0)}');
        return null;
      }
      return bytes;
    } catch (error) {
      purerLog.warn(PurerLogCategory.thumbnail, 'libmpv 抽帧失败 ${PurerLog.redactUrl(uri)} error=$error');
      return null;
    }
  }

  // stores the extracted frame locally and, when the shared cache is on, in
  // the mirrored WebDAV folder. The duration becomes part of the file name, so
  // the next listing also restores it.
  Future<void> _persistFrame(String uri, String mimeType, CloudVideoThumbnailResult result, {bool probeDurationFallback = false}) async {
    final bytes = result.bytes;
    if (bytes == null) return;
    await cloudDiskCache.put('$_videoThumbnailCachePrefix$uri', bytes);
    var durationMillis = settings.cloudVideoDuration(uri) ?? result.durationMillis;
    // the platform usually knows the duration from the extraction that just
    // ran. Only the libmpv fallback opens the video again, and only when the
    // shared cache needs the duration for the file name: a local-only cache
    // must not re-read a video that is already cached.
    durationMillis ??= await _probeDuration(uri, mimeType, allowMpv: probeDurationFallback && cloudMediaCache.isReady);
    if (durationMillis != null && durationMillis > 0) {
      settings.setCloudVideoDuration(uri, durationMillis);
    }
    await cloudMediaCache.put(uri, bytes, durationMillis: durationMillis, contentType: _imageContentType(bytes));
  }

  // the platform probes the duration while extracting the frame; persist it so
  // the tile can show it, and so it survives a restart. When the platform did
  // not get it (some remote servers answer without a duration), libmpv can read
  // it from the container.
  Future<int?> _probeDuration(String uri, String mimeType, {bool allowMpv = false}) async {
    final already = settings.cloudVideoDuration(uri);
    if (already != null && already > 0) return already;
    // the libmpv fallback is a separate (more expensive) probe: a platform-only
    // attempt must not stop a later scrape from trying it
    final probeKey = allowMpv ? '$uri|mpv' : uri;
    if (_durationProbed.length >= _maxDurationProbed) _durationProbed.clear();
    if (!_durationProbed.add(probeKey)) return null;
    try {
      final source = await cloudRegistry.playbackSource(uri);
      // the native lookup only reads a duration the platform already probed;
      // the libmpv fallback opens the stream itself, so it needs the service's
      // Authorization header (a protected WebDAV stream answers 401 without it)
      final headers = source.headers.isEmpty ? null : source.headers;
      final fromPlatform = await _delegate.getVideoDuration(source.url, httpHeaders: headers);
      if (fromPlatform != null && fromPlatform > 0) {
        purerLog.debug(PurerLogCategory.video, '读取时长 ${PurerLog.redactUrl(uri)} ${fromPlatform}ms');
        return fromPlatform;
      }
      if (!allowMpv) return null;
      videoMetadataFetcher.init();
      final metadata = await videoMetadataFetcher.getMetadata(uri: source.url, mimeType: mimeType, httpHeaders: headers).timeout(_durationProbeTimeout);
      final seconds = metadata[Keys.duration];
      if (seconds is num && seconds > 0) {
        final millis = (seconds * 1000).round();
        purerLog.debug(PurerLogCategory.video, 'libmpv 读取时长 ${PurerLog.redactUrl(uri)} ${millis}ms');
        return millis;
      }
    } catch (error) {
      purerLog.debug(PurerLogCategory.video, '读取时长失败 ${PurerLog.redactUrl(uri)} error=$error');
    }
    return null;
  }

  // Fills in the duration of a video whose frame came from the cache, without
  // blocking the tile and without repeating the probe for every layout pass.
  Future<void> _ensureDuration(String uri, String mimeType) async {
    if (settings.cloudVideoDuration(uri) != null) return;
    final duration = await _probeDuration(uri, mimeType);
    if (duration != null && duration > 0) settings.setCloudVideoDuration(uri, duration);
  }

  static void _logVideoThumbnail(String uri, DateTime started, String outcome, {String? extra}) {
    final elapsedMs = DateTime.now().difference(started).inMilliseconds;
    purerLog.log(
      outcome == 'failed' ? PurerLogLevel.warn : PurerLogLevel.info,
      PurerLogCategory.thumbnail,
      '抽帧 $outcome ${PurerLog.redactUrl(uri)} ${elapsedMs}ms${extra == null ? '' : ' $extra'}',
    );
  }

  // Ensures a video has a thumbnail that can be shared through the WebDAV
  // cache, without a tile requesting it: used by the background scraper of a
  // folder. A frame already in the local or shared cache counts as done; a
  // missing one is extracted at the same rate limit as on-screen requests.
  //
  // `ignoreCooldown` lets a user-initiated retry really try again: the short
  // cooldown that keeps tiles from hammering a failing video would otherwise
  // answer the retry without reading anything.
  Future<CloudVideoThumbnailResult> scrapeVideoThumbnail(String uri, {required String mimeType, bool ignoreCooldown = false}) async {
    if (!isCloudUri(uri)) {
      return const CloudVideoThumbnailResult(failure: CloudVideoThumbnailFailure.unknown, message: 'not a cloud uri');
    }
    final cached = await _cachedVideoThumbnailBytes(uri);
    if (cached != null) {
      // a frame found locally may predate the shared copy: upload it, so other
      // devices find it (and its duration) in the mirrored cache folder
      final result = CloudVideoThumbnailResult(cached: true, bytes: cached, percent: settings.cloudVideoThumbnailPercent);
      await _persistFrame(uri, mimeType, result, probeDurationFallback: true);
      return result.withProgress(durationMillis: settings.cloudVideoDuration(uri));
    }

    if (ignoreCooldown) {
      // the user asked for this video specifically: start from a clean
      // backoff instead of inheriting the one from the automatic attempts
      _clearCooldown(uri);
    }
    final cooldownUntil = _videoThumbCooldown[uri];
    if (!ignoreCooldown && cooldownUntil != null && DateTime.now().isBefore(cooldownUntil)) {
      return const CloudVideoThumbnailResult(failure: CloudVideoThumbnailFailure.cooldown);
    }

    final generation = _generationOf(uri);
    final started = DateTime.now();
    _setVideoThumbnailGenerating(uri, true);
    try {
      final result = await _extractVideoFrame(
        uri: uri,
        mimeType: mimeType,
        // the scraper only needs a usable frame: a small one keeps the upload
        // and the decode cheap
        extentDip: 256,
        basePercent: settings.cloudVideoThumbnailPercent,
        generation: generation,
        priority: ServiceCallPriority.getVideoThumbnail,
      );
      if (!result.ok) {
        // a tile may have uploaded the frame while the extraction was running,
        // or the shared cache may have been briefly unavailable when the
        // scrape started: an existing frame must never be reported as a failure
        final existing = await _cachedAfterFailure(uri);
        if (existing != null) {
          _logVideoThumbnail(uri, started, 'scrape-found-cached', extra: 'reason=${result.failure?.name}');
          return existing;
        }
        _rememberCooldown(uri, result.failure == CloudVideoThumbnailFailure.timeout ? _videoThumbnailTimeoutCooldown : _videoThumbnailCooldown);
        _logVideoThumbnail(uri, started, 'scrape-failed', extra: 'reason=${result.failure?.name} attempts=${result.attempts}');
        return result;
      }
      // the extractor only returns frames it could decode and analyze, so the
      // frame can be cached and shared as is; the scraper waits for the upload,
      // so the mirrored cache folder only lists frames that are really there
      await _persistFrame(uri, mimeType, result, probeDurationFallback: true);
      _clearCooldown(uri);
      final duration = settings.cloudVideoDuration(uri);
      _logVideoThumbnail(
        uri,
        started,
        'scraped',
        extra: 'percent=${result.percent?.toStringAsFixed(0)} attempts=${result.attempts} method=${result.method} bytes=${result.bytes!.length}',
      );
      return result.withProgress(durationMillis: duration);
    } catch (error) {
      if (error is _VideoThumbnailAbandoned) {
        _logVideoThumbnail(uri, started, 'abandoned');
        return const CloudVideoThumbnailResult(failure: CloudVideoThumbnailFailure.abandoned);
      }
      final failure = _classifyFailure(error);
      final existing = await _cachedAfterFailure(uri);
      if (existing != null) {
        _logVideoThumbnail(uri, started, 'scrape-found-cached', extra: 'reason=${failure.name}');
        return existing;
      }
      _rememberCooldown(uri, failure == CloudVideoThumbnailFailure.timeout ? _videoThumbnailTimeoutCooldown : _videoThumbnailCooldown);
      _logVideoThumbnail(uri, started, 'scrape-failed', extra: 'reason=${failure.name} message=$error');
      return CloudVideoThumbnailResult(failure: failure, message: '$error');
    } finally {
      _setVideoThumbnailGenerating(uri, false);
    }
  }

  void _trackFrameUpload(String uri, Future<void> upload) {
    _frameUploads[uri] = upload;
    unawaited(
      upload
          .whenComplete(() {
            if (identical(_frameUploads[uri], upload)) _frameUploads.remove(uri);
          })
          .catchError((Object _) {}),
    );
  }

  // waits for the shared-cache uploads of a folder started while browsing, so
  // their files are visible when the scrape lists the mirror
  Future<void> waitForFrameUploads(String folderUrl) async {
    final folderKey = CloudSettings.cloudFolderKey(folderUrl);
    final pending = [
      for (final entry in _frameUploads.entries)
        if (CloudSettings.cloudFolderKey(CloudSettings.cloudParentUrl(entry.key)) == folderKey) entry.value,
    ];
    if (pending.isEmpty) return;
    await Future.wait(pending.map((upload) => upload.then<void>((_) {}, onError: (_, _) {})));
  }

  // checks the local and shared caches after an extraction failed, so a frame
  // that appeared meanwhile (another request, a slow upload) is not lost
  Future<CloudVideoThumbnailResult?> _cachedAfterFailure(String uri) async {
    final cached = await _cachedVideoThumbnailBytes(uri);
    if (cached == null) return null;
    final duration = settings.cloudVideoDuration(uri);
    return CloudVideoThumbnailResult(
      bytes: cached,
      cached: true,
      percent: settings.cloudVideoThumbnailPercent,
      durationMillis: duration,
    );
  }

  // Re-extracts a frame even though one is cached, used by the batch action on
  // the videos whose current thumbnail is not representative. The caller has
  // already evicted the cached frame.
  Future<CloudVideoThumbnailResult> regenerateVideoThumbnail(String uri, {required String mimeType}) async {
    if (!isCloudUri(uri)) return const CloudVideoThumbnailResult(failure: CloudVideoThumbnailFailure.unknown);
    final started = DateTime.now();
    _setVideoThumbnailGenerating(uri, true);
    try {
      // the user is asking for another frame: do not let a previous failure's
      // cooldown keep answering with the same old frame
      _clearCooldown(uri);
      final result = await _extractVideoFrame(
        uri: uri,
        mimeType: mimeType,
        extentDip: 256,
        basePercent: settings.cloudVideoThumbnailPercent,
        generation: _generationOf(uri),
        priority: ServiceCallPriority.getVideoThumbnail,
      );
      if (!result.ok) {
        _logVideoThumbnail(uri, started, 'regenerate-failed', extra: 'reason=${result.failure?.name} attempts=${result.attempts}');
        return result;
      }
      await _persistFrame(uri, mimeType, result, probeDurationFallback: true);
      _clearCooldown(uri);
      _logVideoThumbnail(uri, started, 'regenerated', extra: 'percent=${result.percent?.toStringAsFixed(0)} attempts=${result.attempts} method=${result.method}');
      return result;
    } catch (error) {
      final failure = _classifyFailure(error);
      _logVideoThumbnail(uri, started, 'regenerate-failed', extra: 'reason=${failure.name} message=$error');
      return CloudVideoThumbnailResult(failure: failure, message: '$error');
    } finally {
      _setVideoThumbnailGenerating(uri, false);
    }
  }

  // ---- sprite sheet thumbnails ----
  //
  // The desktop scraper can store a sprite sheet for a video (one JPEG holding
  // a `cols x rows` grid of frames). The app animates such a sheet by cropping
  // its cells one after another (no re-encoding, so no quality loss) in place of
  // the single extracted frame. Videos without a sheet keep their thumbnail.

  // the downloaded sprite sheet of a video, if it was fetched before
  Future<Uint8List?> cachedSpriteSheet(String uri) async {
    if (!isCloudUri(uri)) return null;
    return cloudDiskCache.get(_spriteSheetKey(uri));
  }

  // downloads the sprite sheet of a video and caches it, so the tile can animate
  // from it. Returns true when a sheet is now available, false on a real
  // download/decoding failure, and null when the video has no sprite sheet.
  Future<bool?> fetchSpriteSheet(String uri) async {
    if (!isCloudUri(uri)) return false;
    // already downloaded: nothing to do (the animation just needs to be shown)
    if (await cloudDiskCache.has(_spriteSheetKey(uri))) {
      cloudSpriteAnimationUpdates.value = {uri};
      return true;
    }
    final sprite = await cloudMediaCache.spriteFor(uri);
    if (sprite == null) return null;
    final bytes = await cloudMediaCache.spriteBytes(sprite);
    if (bytes == null || bytes.isEmpty) return false;
    await cloudDiskCache.put(_spriteSheetKey(uri), bytes);
    _rememberSpriteLayout(uri, (sprite.cols, sprite.rows));
    // the sheet replaces the static frame on the tile
    EntryCache.evict(uri);
    cloudSpriteAnimationUpdates.value = {uri};
    purerLog.info(PurerLogCategory.thumbnail, '雪碧图已下载并缓存 ${PurerLog.redactUrl(uri)} bytes=${bytes.length} ${sprite.cols}x${sprite.rows}');
    return true;
  }

  // sheets currently being fetched, keyed by uri, so the same video is not
  // downloaded twice when the folder auto-run and the button overlap
  final Map<String, Future<bool?>> _spriteFetches = {};
  // grid layout (cols, rows) of a downloaded sheet, remembered so the animating
  // provider does not have to re-list the folder on every first draw
  final Map<String, (int, int)> _spriteLayouts = {};

  void _rememberSpriteLayout(String uri, (int, int) layout) {
    _spriteLayouts[uri] = layout;
    // bound the memo of a long session over a large library
    while (_spriteLayouts.length > 4000) {
      _spriteLayouts.remove(_spriteLayouts.keys.first);
    }
  }

  Future<(int, int)?> cachedSpriteLayout(String uri) async {
    final cached = _spriteLayouts[uri];
    if (cached != null) return cached;
    final sprite = await cloudMediaCache.spriteFor(uri);
    if (sprite == null) return null;
    final layout = (sprite.cols, sprite.rows);
    _rememberSpriteLayout(uri, layout);
    return layout;
  }

  // Finds the sprite sheet of a folder and downloads it for every video that has
  // one and no cached sheet yet, several at a time. Only the sheets are fetched;
  // the frames themselves are never re-extracted, so this is cheap when the
  // scraper has already done the work. Videos without a sheet stay as they are.
  Future<CloudSpriteAnimationSummary> animateSpriteThumbnailsForFolder(
    String folderUrl,
    List<String> videoUris, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final total = videoUris.length;
    final spriteMap = await cloudMediaCache.spriteIndex(folderUrl);
    if (spriteMap.isEmpty) {
      onProgress?.call(total, total);
      return CloudSpriteAnimationSummary(skipped: total);
    }
    var generated = 0, skipped = 0, failed = 0, done = 0;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= videoUris.length) return;
        if (isCancelled?.call() ?? false) return;
        final uri = videoUris[i];
        bool? result;
        if (!isCloudUri(uri)) {
          result = null;
        } else {
          final sprite = spriteMap[CloudMediaCache.nameFor(uri)];
          result = sprite == null ? null : await _fetchSprite(uri);
        }
        switch (result) {
          case true:
            generated++;
          case null:
            skipped++;
          case false:
            failed++;
        }
        done++;
        onProgress?.call(done, total);
      }
    }

    final workers = math.min(_spriteAnimationConcurrency, videoUris.length);
    await Future.wait(List.generate(workers, (_) => worker()));
    return CloudSpriteAnimationSummary(generated: generated, skipped: skipped, failed: failed);
  }

  // Fetches one video's sprite sheet on demand (a tile that wants it right now).
  // Returns true on success, false on a real failure, and null when the video
  // has no sprite sheet.
  Future<bool?> animateSpriteThumbnail(String uri) => _fetchSprite(uri);

  Future<bool?> _fetchSprite(String uri) {
    final pending = _spriteFetches[uri];
    if (pending != null) return pending;
    _setSpriteAnimationGenerating(uri, true);
    final future = fetchSpriteSheet(uri);
    _spriteFetches[uri] = future;
    return future.whenComplete(() {
      _setSpriteAnimationGenerating(uri, false);
      if (identical(_spriteFetches[uri], future)) _spriteFetches.remove(uri);
    });
  }

  @override
  Future<void> clearDecoders() => _delegate.clearDecoders();

  @override
  Future<void> clearImageDiskCache() async {
    await _delegate.clearImageDiskCache();
    await cloudDiskCache.clear();
  }

  @override
  Future<void> clearImageMemoryCache() => _delegate.clearImageMemoryCache();

  // The queue key used to collapse every request for a URI onto one entry,
  // which made a large tile share the codec decoded for a small one. The
  // provider key already carries the URI and the extent, so use it as is.
  static Object cloudKey(Object key) => key;

  @override
  bool cancelRegion(Object taskKey) => _delegate.cancelRegion(taskKey);

  @override
  bool cancelThumbnail(Object taskKey) => _delegate.cancelThumbnail(cloudKey(taskKey));

  @override
  bool prioritizeThumbnail(Object taskKey) => _delegate.prioritizeThumbnail(cloudKey(taskKey));

  @override
  Future<T>? resumeLoading<T>(Object taskKey) => _delegate.resumeLoading<T>(cloudKey(taskKey));
}
