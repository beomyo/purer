import 'package:purer/ref/mime_types.dart';

class AppSupport {
  static const Set<String> undecodableImages = {
    // unsupported
    MimeTypes.aces,
    MimeTypes.art,
    MimeTypes.bpg,
    MimeTypes.cdr,
    MimeTypes.cdrt,
    MimeTypes.cpt,
    MimeTypes.cur,
    MimeTypes.dds,
    MimeTypes.djvu,
    MimeTypes.dwg,
    MimeTypes.dxf,
    MimeTypes.emf,
    MimeTypes.exr,
    MimeTypes.fits,
    MimeTypes.flif,
    MimeTypes.icns,
    MimeTypes.jng,
    MimeTypes.jpeg2000,
    MimeTypes.jpx,
    MimeTypes.jxl,
    MimeTypes.pat,
    MimeTypes.pcx,
    MimeTypes.pcxX,
    MimeTypes.pbm,
    MimeTypes.pgm,
    MimeTypes.pnm,
    MimeTypes.ppm,
    MimeTypes.psdVnd,
    MimeTypes.psdX,
    MimeTypes.qoi,
    MimeTypes.ras,
    MimeTypes.rgb,
    MimeTypes.rgbe,
    MimeTypes.sgif,
    MimeTypes.tga,
    MimeTypes.tap,
    MimeTypes.vtf,
    MimeTypes.wmf,
    MimeTypes.xbm,
    MimeTypes.xcf,
    MimeTypes.xpm,
    MimeTypes.xwd,
    // RAW
    MimeTypes.crw,
    // non-media
    MimeTypes.octetStream,
    MimeTypes.zip,
  };

  static bool canDecode(String mimeType) => !undecodableImages.contains(mimeType);

  // Formats the Android side can render (via Glide) but Flutter's own codecs
  // cannot. Remote images are decoded in Dart from the downloaded bytes, so
  // these must not be requested: they would fail after a full download.
  static const Set<String> cloudUndecodableImages = {
    MimeTypes.svg,
    MimeTypes.tiff,
  };

  static bool canDecodeRemote(String mimeType) => canDecode(mimeType) && !cloudUndecodableImages.contains(mimeType) && !MimeTypes.isRaw(mimeType);

  // `exifinterface` v1.3.3 declared support for DNG, but it strips non-standard Exif tags when saving attributes,
  // and DNG requires DNG-specific tags saved along standard Exif. So it was actually breaking DNG files.
  static bool canEditExif(String mimeType) {
    switch (mimeType.toLowerCase()) {
      // as of androidx.exifinterface:exifinterface:1.3.4
      case MimeTypes.jpeg:
      case MimeTypes.png:
      case MimeTypes.webp:
        return true;
      default:
        return false;
    }
  }

  static bool canEditIptc(String mimeType) {
    switch (mimeType.toLowerCase()) {
      // as of latest PixyMeta
      case MimeTypes.jpeg:
      case MimeTypes.tiff:
        return true;
      default:
        return false;
    }
  }

  static bool canEditXmp(String mimeType) {
    switch (mimeType.toLowerCase()) {
      // as of latest PixyMeta
      case MimeTypes.gif:
      case MimeTypes.jpeg:
      case MimeTypes.png:
      case MimeTypes.tiff:
        return true;
      // using `mp4parser`
      case MimeTypes.mp4:
        return true;
      default:
        return false;
    }
  }

  static bool canRemoveMetadata(String mimeType) {
    switch (mimeType.toLowerCase()) {
      // as of latest PixyMeta
      case MimeTypes.jpeg:
      case MimeTypes.tiff:
        return true;
      default:
        return false;
    }
  }
}
