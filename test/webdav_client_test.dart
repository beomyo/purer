import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/webdav_client.dart';

String _multistatus(List<String> responses) =>
    '<?xml version="1.0" encoding="utf-8"?>'
    '<D:multistatus xmlns:D="DAV:">${responses.join()}</D:multistatus>';

String _response(String href, {bool collection = false, String? contentType, int? length}) {
  final resourceType = collection ? '<D:collection/>' : '';
  final type = contentType == null ? '' : '<D:getcontenttype>$contentType</D:getcontenttype>';
  final size = length == null ? '' : '<D:getcontentlength>$length</D:getcontentlength>';
  return '<D:response><D:href>$href</D:href><D:propstat><D:prop>'
      '<D:resourcetype>$resourceType</D:resourcetype>$type$size'
      '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>';
}

void _sendXml(HttpRequest request, String body, {int status = 207}) {
  request.response.statusCode = status;
  request.response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
  request.response.write(body);
  request.response.close();
}

void main() {
  late HttpServer server;
  late int port;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
  });

  tearDown(() async {
    await server.close(force: true);
  });

  CloudServer serverOf(int port, {String path = 'dav'}) => CloudServer(
    id: 'test',
    name: 'test',
    url: 'http://127.0.0.1:$port/$path/',
    username: 'user',
    password: 'pass',
  );

  test('list parses a multistatus answer and resolves relative hrefs', () async {
    server.listen((request) async {
      _sendXml(
        request,
        _multistatus([
          _response('/dav/', collection: true),
          _response('/dav/sub%20folder/', collection: true),
          _response('/dav/pic.jpg', contentType: 'image/jpeg; charset=binary', length: 1234),
        ]),
      );
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    final resources = await client.list(client.baseUri.toString());

    expect(resources.map((r) => r.name), ['sub folder', 'pic.jpg']);
    expect(resources.first.isCollection, isTrue);
    expect(resources.last.sizeBytes, 1234);
    expect(resources.last.mimeType, 'image/jpeg');
    expect(resources.last.url, 'http://127.0.0.1:$port/dav/pic.jpg');
  });

  test('a 5xx listing is retried once', () async {
    var requests = 0;
    server.listen((request) async {
      requests++;
      if (requests == 1) {
        request.response.statusCode = 503;
        await request.response.close();
        return;
      }
      _sendXml(request, _multistatus([_response('/dav/a.jpg', length: 1)]));
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    final resources = await client.list(client.baseUri.toString());

    expect(requests, 2);
    expect(resources.single.name, 'a.jpg');
  });

  test('a relative redirect follows the request path and keeps the credentials', () async {
    final paths = <String>[];
    final authHeaders = <String?>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      authHeaders.add(request.headers.value(HttpHeaders.authorizationHeader));
      if (request.uri.path == '/dav/') {
        request.response.statusCode = 301;
        request.response.headers.set(HttpHeaders.locationHeader, '/dav2/');
        await request.response.close();
        return;
      }
      _sendXml(request, _multistatus([_response('/dav2/b.jpg', length: 2)]));
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    final resources = await client.list(client.baseUri.toString());

    expect(paths, ['/dav/', '/dav2/']);
    expect(resources.single.name, 'b.jpg');
    expect(authHeaders[1], isNotNull);
  });

  test('a redirect to another origin drops the Authorization header', () async {
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    String? redirectedAuth;
    other.listen((request) async {
      redirectedAuth = request.headers.value(HttpHeaders.authorizationHeader);
      _sendXml(request, _multistatus([_response('/dav3/c.jpg', length: 3)]));
    });
    server.listen((request) async {
      request.response.statusCode = 302;
      request.response.headers.set(HttpHeaders.locationHeader, 'http://127.0.0.1:${other.port}/dav3/');
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    final resources = await client.list(client.baseUri.toString());

    expect(resources.single.name, 'c.jpg');
    expect(redirectedAuth, isNull);
  });

  test('delete treats 404 as already deleted and retries 5xx', () async {
    var deletes = 0;
    var missing = false;
    server.listen((request) async {
      await request.drain<void>();
      deletes++;
      if (missing) {
        request.response.statusCode = 404;
      } else {
        request.response.statusCode = deletes == 1 ? 500 : 204;
      }
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await client.delete('http://127.0.0.1:$port/dav/a.jpg');
    expect(deletes, 2);

    // a missing resource is already in the desired state
    missing = true;
    await client.delete('http://127.0.0.1:$port/dav/gone.jpg');
  });

  test('basic auth header is built from the configured credentials', () {
    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    expect(client.requestHeaders['Authorization'], 'Basic ${base64Encode(utf8.encode('user:pass'))}');
  });

  test('a missing resource in list is reported, not returned as empty', () async {
    server.listen((request) async {
      request.response.statusCode = 404;
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await expectLater(
      client.list(client.baseUri.toString()),
      throwsA(isA<CloudException>().having((e) => e.statusCode, 'statusCode', 404)),
    );
  });
}
