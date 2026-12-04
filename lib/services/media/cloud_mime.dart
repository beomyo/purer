import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/ref/mime_types.dart';

// mime sniffing for remote (WebDAV) resources, shared by the cloud browser
// and the in-player video picker, so media detection stays identical
String cloudMimeForResource(CloudResource resource) {
  if (resource.isCollection) return 'application/octet-stream';
  final reported = resource.mimeType;
  if (reported != null && (MimeTypes.isImage(reported) || MimeTypes.isVideo(reported))) {
    return reported;
  }
  return cloudMimeForName(resource.name);
}

// RAW formats have no decoder in this app, but they are common on a camera
// library: they are still listed (and can be saved), with an error thumbnail.
const Map<String, String> _rawMimesByExtension = {
  '.arw': MimeTypes.arw,
  '.cr2': MimeTypes.cr2,
  '.crw': MimeTypes.crw,
  '.dcr': MimeTypes.dcr,
  '.dng': MimeTypes.dng,
  '.erf': MimeTypes.erf,
  '.k25': MimeTypes.k25,
  '.kdc': MimeTypes.kdc,
  '.mrw': MimeTypes.mrw,
  '.nef': MimeTypes.nef,
  '.nrw': MimeTypes.nrw,
  '.orf': MimeTypes.orf,
  '.pef': MimeTypes.pef,
  '.raf': MimeTypes.raf,
  '.raw': MimeTypes.raw,
  '.rw2': MimeTypes.rw2,
  '.sr2': MimeTypes.sr2,
  '.srf': MimeTypes.srf,
  '.srw': MimeTypes.srw,
  '.x3f': MimeTypes.x3f,
};

// Every format the app can name is listed, including ones the Flutter decoder
// cannot render: those still appear in the browser (with a placeholder tile)
// and can be selected, downloaded, moved or deleted like any other image.
const Map<String, String> _imageMimesByExtension = {
  // decoded by the engine
  '.jpg': MimeTypes.jpeg,
  '.jpeg': MimeTypes.jpeg,
  '.jpe': MimeTypes.jpeg,
  '.jfif': MimeTypes.jpeg,
  '.jif': MimeTypes.jpeg,
  '.pjpeg': MimeTypes.jpeg,
  '.pjp': MimeTypes.jpeg,
  '.mpo': MimeTypes.jpeg,
  '.jps': MimeTypes.jpeg,
  '.thm': MimeTypes.jpeg,
  '.png': MimeTypes.png,
  '.apng': MimeTypes.png,
  '.gif': MimeTypes.gif,
  '.webp': MimeTypes.webp,
  '.bmp': MimeTypes.bmp,
  '.dib': MimeTypes.bmp,
  '.heic': MimeTypes.heic,
  '.heif': MimeTypes.heic,
  '.hif': MimeTypes.heic,
  '.avif': MimeTypes.avif,
  '.ico': MimeTypes.icoX,
  '.wbmp': MimeTypes.wbmp,
  // listed, but decoded only by external tools
  '.svg': MimeTypes.svg,
  '.svgz': MimeTypes.svg,
  '.tif': MimeTypes.tiff,
  '.tiff': MimeTypes.tiff,
  '.jxl': MimeTypes.jxl,
  '.jp2': MimeTypes.jpeg2000,
  '.j2k': MimeTypes.jpeg2000,
  '.jpf': MimeTypes.jpeg2000,
  '.jpm': MimeTypes.jpeg2000,
  '.jpx': MimeTypes.jpx,
  '.mj2': MimeTypes.jpeg2000,
  '.psd': MimeTypes.psdVnd,
  '.psb': MimeTypes.psdVnd,
  '.cur': MimeTypes.cur,
  '.tga': MimeTypes.tga,
  '.dds': MimeTypes.dds,
  '.exr': MimeTypes.exr,
  '.hdr': MimeTypes.rgbe,
  '.rgbe': MimeTypes.rgbe,
  '.qoi': MimeTypes.qoi,
  '.bpg': MimeTypes.bpg,
  '.icns': MimeTypes.icns,
  '.xcf': MimeTypes.xcf,
  '.flif': MimeTypes.flif,
  '.pcx': MimeTypes.pcx,
  '.pbm': MimeTypes.pbm,
  '.pgm': MimeTypes.pgm,
  '.pnm': MimeTypes.pnm,
  '.ppm': MimeTypes.ppm,
  '.xbm': MimeTypes.xbm,
  '.xpm': MimeTypes.xpm,
  '.xwd': MimeTypes.xwd,
  '.fits': MimeTypes.fits,
  '.fit': MimeTypes.fits,
  '.fts': MimeTypes.fits,
  '.djvu': MimeTypes.djvu,
  '.djv': MimeTypes.djvu,
  '.emf': MimeTypes.emf,
  '.wmf': MimeTypes.wmf,
  '.dwg': MimeTypes.dwg,
  '.dxf': MimeTypes.dxf,
  '.art': MimeTypes.art,
  '.pat': MimeTypes.pat,
  '.cpt': MimeTypes.cpt,
  '.cdr': MimeTypes.cdr,
  '.cdrt': MimeTypes.cdrt,
  '.jng': MimeTypes.jng,
  '.aces': MimeTypes.aces,
  '.sgif': MimeTypes.sgif,
  '.tap': MimeTypes.tap,
  '.vtf': MimeTypes.vtf,
  '.ras': MimeTypes.ras,
  '.rgb': MimeTypes.rgb,
};

// libmpv handles every container ffmpeg does; the scraper falls back to the
// same set, so new extensions here and in the scraper's VIDEO_EXT_MIME should
// stay in sync.
const Map<String, String> _videoMimesByExtension = {
  '.mp4': MimeTypes.mp4,
  '.m4v': MimeTypes.mp4,
  '.m4s': MimeTypes.m4s,
  '.f4v': MimeTypes.f4v,
  '.mkv': MimeTypes.mkvX,
  '.mk3d': MimeTypes.mkvX,
  '.webm': MimeTypes.webm,
  '.mov': MimeTypes.mov,
  '.qt': MimeTypes.mov,
  '.avi': MimeTypes.aviXMSVideo,
  '.divx': MimeTypes.aviXMSVideo,
  '.xvid': MimeTypes.aviXMSVideo,
  '.wmv': MimeTypes.wmv,
  '.asf': MimeTypes.asf,
  '.wm': MimeTypes.wm,
  '.wtv': MimeTypes.wtv,
  '.dvr-ms': MimeTypes.dvrMs,
  '.flv': MimeTypes.flvX,
  '.ts': MimeTypes.mp2t,
  '.m2ts': MimeTypes.mp2t,
  '.mts': MimeTypes.mp2t,
  '.m2t': MimeTypes.mp2t,
  '.mpg': MimeTypes.mpeg,
  '.mpeg': MimeTypes.mpeg,
  '.mpe': MimeTypes.mpeg,
  '.m1v': MimeTypes.mpeg,
  '.m2v': MimeTypes.mpeg,
  '.mpv': MimeTypes.mpeg,
  '.m2p': MimeTypes.mpeg,
  '.mpg2': MimeTypes.mpeg,
  '.vob': MimeTypes.mpeg,
  '.vro': MimeTypes.mpeg,
  '.3gp': MimeTypes.v3gpp,
  '.3gpp': MimeTypes.v3gpp,
  '.3g2': MimeTypes.v3gpp2,
  '.3gp2': MimeTypes.v3gpp2,
  '.ogv': MimeTypes.ogv,
  '.ogm': MimeTypes.ogv,
  '.rm': MimeTypes.realVideo,
  '.rmvb': MimeTypes.realVideo,
  '.dv': MimeTypes.dv,
  '.mxf': MimeTypes.mxf,
  '.nut': MimeTypes.nut,
  '.amv': MimeTypes.amv,
  '.h264': MimeTypes.h264,
  '.264': MimeTypes.h264,
  '.avc': MimeTypes.avc,
  '.h265': MimeTypes.h265,
  '.265': MimeTypes.h265,
  '.hevc': MimeTypes.h265,
  '.ivf': MimeTypes.ivf,
  '.y4m': MimeTypes.y4m,
  '.bik': MimeTypes.bik,
  '.bk2': MimeTypes.bik,
  '.smk': MimeTypes.smk,
  '.fli': MimeTypes.flic,
  '.flc': MimeTypes.flic,
  '.roq': MimeTypes.roq,
  '.gxf': MimeTypes.gxf,
  '.m3u8': MimeTypes.hls,
};

String cloudMimeForName(String name) {
  final lower = name.toLowerCase();
  final dot = lower.lastIndexOf('.');
  if (dot >= 0) {
    final extension = lower.substring(dot);
    final video = _videoMimesByExtension[extension];
    if (video != null) return video;
    final image = _imageMimesByExtension[extension];
    if (image != null) return image;
    final raw = _rawMimesByExtension[extension];
    if (raw != null) return raw;
  }
  return 'application/octet-stream';
}
