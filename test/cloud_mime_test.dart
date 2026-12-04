import 'package:purer/ref/mime_types.dart';
import 'package:purer/services/media/cloud_mime.dart';
import 'package:flutter_test/flutter_test.dart';

// Every extension the browser should list is detected by name, even when the
// WebDAV server reports a generic content type.
void main() {
  test('HLS playlists are treated as video', () {
    expect(cloudMimeForName('show.m3u8'), MimeTypes.hls);
    expect(cloudMimeForName('SHOW.M3U8'), MimeTypes.hls);
    expect(cloudMimeForName('show.chinese.name.m3u8'), MimeTypes.hls);
    expect(MimeTypes.isVideo(MimeTypes.hls), isTrue);
    expect(MimeTypes.isVideo(MimeTypes.hlsVnd), isTrue);
  });

  test('video extensions map to their containers', () {
    expect(cloudMimeForName('a.rmvb'), MimeTypes.realVideo);
    expect(cloudMimeForName('a.mk3d'), MimeTypes.mkvX);
    expect(cloudMimeForName('a.divx'), MimeTypes.aviXMSVideo);
    expect(cloudMimeForName('a.m4s'), MimeTypes.m4s);
    expect(cloudMimeForName('a.hevc'), MimeTypes.h265);
    expect(cloudMimeForName('a.m2t'), MimeTypes.mp2t);
  });

  test('image extensions map to their formats', () {
    expect(cloudMimeForName('a.jxl'), MimeTypes.jxl);
    expect(cloudMimeForName('a.jp2'), MimeTypes.jpeg2000);
    expect(cloudMimeForName('a.psb'), MimeTypes.psdVnd);
    expect(cloudMimeForName('a.hdr'), MimeTypes.rgbe);
    expect(cloudMimeForName('a.qoi'), MimeTypes.qoi);
    expect(cloudMimeForName('a.apng'), MimeTypes.png);
    expect(cloudMimeForName('a.nef'), MimeTypes.nef);
  });

  test('unknown or extension-less names stay generic', () {
    expect(cloudMimeForName('notes.txt'), 'application/octet-stream');
    expect(cloudMimeForName('README'), 'application/octet-stream');
    expect(cloudMimeForName('trailing.'), 'application/octet-stream');
  });
}
