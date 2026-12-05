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

  test('a MOVE that leaves the source in place is reported as failed', () async {
    var sourceExists = true;
    var loggingIn = false;
    var moveStatus = 201;
    server.listen((request) async {
      await request.drain<void>();
      if (request.method == 'MOVE') {
        // a driver that copies but cannot delete: success status, no effect
        request.response.statusCode = moveStatus;
      } else if (request.uri.path == '/dav/api/auth/login') {
        loggingIn = true;
        request.response.statusCode = 404;
      } else if (request.method == 'PROPFIND') {
        request.response.statusCode = sourceExists ? 207 : 404;
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await expectLater(
      client.move('http://127.0.0.1:$port/dav/a.jpg', 'http://127.0.0.1:$port/dav/b/a.jpg'),
      throwsA(
        isA<CloudException>()
            .having((e) => e.message, 'message', contains('没有真正移动'))
            .having((e) => e.detail, 'detail', isNotNull),
      ),
    );
    // the fallback is probed before giving up
    expect(loggingIn, isTrue);

    // a move that did take effect is accepted
    sourceExists = false;
    moveStatus = 201;
    await client.move('http://127.0.0.1:$port/dav/c.jpg', 'http://127.0.0.1:$port/dav/b/c.jpg');
  });

  test('a failing MOVE is retried through the OpenList API', () async {
    var moved = false;
    String? moveBody;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      if (request.method == 'MOVE') {
        request.response.statusCode = 500;
      } else if (request.uri.path == '/dav/api/auth/login') {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200,"message":"success","data":{"token":"tok"}}');
      } else if (request.uri.path == '/dav/api/fs/move') {
        moveBody = body;
        moved = true;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200,"message":"success","data":{"message":"Move operations completed immediately"}}');
      } else if (request.uri.path == '/dav/src/f.mp4' && request.method == 'PROPFIND') {
        request.response.statusCode = moved ? 404 : 207;
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await client.move('http://127.0.0.1:$port/dav/src/f.mp4', 'http://127.0.0.1:$port/dav/dst/f.mp4');
    expect(moved, isTrue);
    // the API lives beside the WebDAV mount, and its paths are relative to the
    // service root: the `/dav` segment is not part of them
    expect(moveBody, contains('"src_dir":"/src"'));
    expect(moveBody, contains('"dst_dir":"/dst"'));
    expect(moveBody, contains('"f.mp4"'));
  });

  test('a MOVE that copied the file but left the source is completed by deleting it', () async {
    var sourceExists = true;
    var deleted = false;
    String? moveBody;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      if (request.method == 'MOVE') {
        // the 115 driver behind WebDAV answers 500 after copying the file
        request.response.statusCode = 500;
      } else if (request.uri.path == '/dav/api/auth/login') {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200,"data":{"token":"tok"}}');
      } else if (request.uri.path == '/dav/api/fs/move') {
        moveBody = body;
        // the drive copied the file but could not remove the source
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":403,"message":"file [f.mp4] exists"}');
      } else if (request.uri.path == '/dav/api/fs/list') {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200,"data":{"content":[{"name":"f.mp4"},{"name":".openlist-backup-6f1c9d2e-1111-2222-3333-444455556666"}]}}');
      } else if (request.uri.path == '/dav/api/fs/remove') {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200}');
      } else if (request.uri.path == '/dav/src/f.mp4' && request.method == 'PROPFIND') {
        // the destination existing is what makes the source deletable
        request.response.statusCode = sourceExists ? 207 : 404;
      } else if (request.uri.path == '/dav/dst/f.mp4' && request.method == 'PROPFIND') {
        request.response.statusCode = 207;
      } else if (request.method == 'DELETE') {
        deleted = true;
        sourceExists = false;
        request.response.statusCode = 204;
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await client.move('http://127.0.0.1:$port/dav/src/f.mp4', 'http://127.0.0.1:$port/dav/dst/f.mp4');
    expect(moveBody, contains('"src_dir":"/src"'));
    expect(deleted, isTrue);
    expect(sourceExists, isFalse);
  });

  test('a destination that holds nothing is not read as a finished move', () async {
    var deleted = false;
    server.listen((request) async {
      if (request.method == 'MOVE') {
        request.response.statusCode = 500;
      } else if (request.uri.path == '/dav/api/auth/login') {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":200,"data":{"token":"tok"}}');
      } else if (request.uri.path == '/dav/api/fs/move') {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":403,"message":"file [f.mp4] exists"}');
      } else if (request.method == 'PROPFIND') {
        // neither side holds the file: the destination was not written by us
        request.response.statusCode = 404;
      } else if (request.method == 'DELETE') {
        deleted = true;
        request.response.statusCode = 204;
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });

    final client = WebDavClient(serverOf(port));
    addTearDown(client.close);
    await expectLater(
      client.move('http://127.0.0.1:$port/dav/src/f.mp4', 'http://127.0.0.1:$port/dav/dst/f.mp4'),
      throwsA(isA<CloudException>().having((e) => e.statusCode, 'statusCode', 500)),
    );
    expect(deleted, isFalse);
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
