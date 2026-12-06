import 'package:flutter_test/flutter_test.dart';
import 'package:purer/utils/cloud_url.dart';

void main() {
  test('native account URLs count as cloud entries', () {
    expect(isCloudUri('purer115://abc/'), isTrue);
    expect(isCloudUri('purer115://abc/folder/a.jpg'), isTrue);
    expect(isCloudUri('pureruc://abc/folder/'), isTrue);
    expect(isCloudUri('https://host/dav/a.jpg'), isTrue);
  });

  test('local paths are still not cloud entries', () {
    expect(isCloudUri('/sdcard/DCIM/a.jpg'), isFalse);
    expect(isCloudUri('content://media/external/images/media/1'), isFalse);
    expect(isCloudUri('file:///sdcard/a.jpg'), isFalse);
  });

  test('display decoding leaves the synthetic scheme intact', () {
    expect(decodeCloudUrl('purer115://abc/%E7%9B%B8%E5%86%8C/a.jpg'), 'purer115://abc/相册/a.jpg');
  });
}
