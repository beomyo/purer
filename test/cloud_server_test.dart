import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';

void main() {
  test('a native service addresses its account root with a synthetic URL', () {
    final server = CloudServer(id: 'abc', name: '我的 115', type: CloudServerType.pan115);
    expect(server.url, 'purer115://abc/');
    expect(server.isWebDav, isFalse);
    expect(server.typeLabel, '115');

    final uc = CloudServer(id: 'u1', name: 'UC', type: CloudServerType.uc);
    expect(uc.url, 'pureruc://u1/');
  });

  test('a WebDAV service keeps its typed URL', () {
    final server = CloudServer(id: 'w', name: 'NAS', url: 'https://host/dav/');
    expect(server.url, 'https://host/dav/');
    expect(server.isWebDav, isTrue);
  });

  test('json round trip keeps the type and the cookie', () {
    final server = CloudServer(
      id: 'abc',
      name: '115',
      type: CloudServerType.pan115,
      cookie: 'UID=1; CID=2; SEID=3; KID=4',
    );
    final parsed = CloudServer.fromJsonString(server.toJsonString());
    expect(parsed, isNotNull);
    expect(parsed!.type, CloudServerType.pan115);
    expect(parsed.cookie, 'UID=1; CID=2; SEID=3; KID=4');
    expect(parsed.url, 'purer115://abc/');
  });

  test('a stored WebDAV entry without a type stays WebDAV', () {
    final parsed = CloudServer.fromJsonString('{"id":"old","name":"old","url":"https://host/dav/"}');
    expect(parsed, isNotNull);
    expect(parsed!.type, CloudServerType.webDav);
    expect(parsed.url, 'https://host/dav/');
  });

  test('a removed SMB entry is dropped', () {
    expect(CloudServer.fromJsonString('{"id":"s","type":"smb","url":"smb://host/share/"}'), isNull);
  });
}
