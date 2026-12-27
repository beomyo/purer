import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:purer/image_providers/region_provider.dart';
import 'package:purer/image_providers/thumbnail_provider.dart';
import 'package:purer/model/entry/entry.dart';
import 'package:purer/services/media/media_fetch_service.dart';
import 'package:flutter/painting.dart';

// The Windows counterpart of `PlatformMediaFetchService` (the Android bridge
// to Glide / MediaMetadataRetriever / MediaStore).
//
// On Windows the cloud path does almost everything in Dart already:
//  * remote images are downloaded and decoded by Flutter's own codecs via
//    `CloudImageLoader`, so `getFullImage` / `getThumbnail` for cloud URIs
//    never reach this delegate;
//  * remote video frames are extracted by libmpv (`videoMetadataFetcher`) —
//    `getThumbnailBytes` returns empty bytes on purpose, which makes the cloud
//    layer fall through to its libmpv fallback instead of a platform decoder;
//  * the video duration is probed by libmpv when the platform has no answer.
//
// The methods below therefore only cover the "not a cloud URI" cases (which the
// cloud-only build never produces) and the cache-clearing hooks.
class WindowsMediaFetchService implements MediaFetchService {
  @override
  Future<PurerEntry?> getEntry(String uri, String? mimeType, {bool allowUnsized = false}) async => null;

  @override
  Future<Uint8List> getOriginalBytes(PurerEntry entry) async => Uint8List(0);

  @override
  Future<ui.Codec> getFullImage({
    required bool decoded,
    required ImageRequest request,
    required ImageDecoderCallback decode,
  }) {
    // remote images go through `CloudImageLoader`; a non-cloud URI never exists
    // in this cloud-only build
    throw UnsupportedError('getFullImage is handled by CloudImageLoader for remote entries');
  }

  @override
  Future<ui.Codec> getRegion({
    required bool decoded,
    required RegionProviderKey request,
    required ImageDecoderCallback decode,
    Object? taskKey,
    int? priority,
  }) {
    throw UnsupportedError('region decoding is not supported for remote entries');
  }

  @override
  Future<ui.Codec> getThumbnail({
    required bool decoded,
    required ThumbnailProviderKey request,
    ImageDecoderCallback? decode,
    Object? taskKey,
    int? priority,
  }) {
    throw UnsupportedError('getThumbnail is handled by CloudImageLoader for remote entries');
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
  }) async {
    // Empty bytes tell the cloud layer "the platform produced no frame", which
    // is exactly the signal it uses to run libmpv instead.
    return Uint8List(0);
  }

  @override
  Future<int?> getVideoDuration(String uri, {Map<String, String>? httpHeaders}) async {
    // no platform duration probe on Windows: libmpv reads it when the caller
    // allows it (see `CloudAwareMediaFetchService._probeDuration`)
    return null;
  }

  @override
  Future<void> clearDecoders() async {}

  @override
  Future<void> clearImageDiskCache() async {}

  @override
  Future<void> clearImageMemoryCache() async {}

  @override
  bool cancelRegion(Object taskKey) => false;

  @override
  bool cancelThumbnail(Object taskKey) => false;

  @override
  bool prioritizeThumbnail(Object taskKey) => false;

  @override
  Future<T>? resumeLoading<T>(Object taskKey) => null;
}
