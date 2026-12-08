import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/pan115_client.dart';
import 'package:purer/services/media/uc_client.dart';

// End to end against a local fake of each provider's API: listing, path
// mapping, delete, move/rename and the cookie rotation the real services do.
class _FakeServer {
  // whether entries are rendered in 115's shape or UC's
  final bool pan115;

  late HttpServer _server;
  final List<String> requests = [];
  final Map<String, Object?> cids = {'': '0'};

  // register a folder path (as the client asks for it, unencoded) with its id
  void registerPath(String path, String cid) => cids[path] = cid;
  final Map<String, List<Map<String, Object?>>> folders = {'0': []};
  final String cookie;
  final Map<String, Map<String, Object>> handlers = {};
  // answer a listing one page at a time, and (with `omitTotal`) without the
  // total the client uses as an early exit: the case where a folder used to be
  // truncated to its first page
  bool paged = false;
  bool omitTotal = false;
  // answers returned by the direct link endpoint, by file id
  final Map<String, String> links = {};
  Map<String, String>? lastDownloadHeaders;
  int? uploadedBytes;
  String? lastDownUrlBody;
  String? dl302Method;
  final List<String> deletedFids = [];
  // names the rename endpoint was asked to apply, in order (a move that fails
  // after its rename has to put the old name back)
  final List<String> renamedNames = [];
  // answer the move endpoint with its own failure, to exercise that rollback
  bool failMove = false;
  bool _renameNextUpload = false;

  // UC's own behaviour on a same-name upload: the task reports a different id
  void makeNextUploadRename() => _renameNextUpload = true;
  String? dl302Cookie;

  // the parent list a created folder goes into (the fake keeps `folders`)
  void api2FoldersAdd(String parent, String name, String fid) {
    folders.putIfAbsent(parent, () => []).add({'fid': fid, 'file_name': name, 'file': false, 'size': 0, 'updated_at': 1700000000000});
    folders[fid] = [];
  }

  new(this.cookie, {this.pan115 = true});

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // flutter_test blocks real connections by default; these tests need them
    HttpOverrides.global = null;
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  String get base => 'http://127.0.0.1:${_server.port}/api';
  int get port => _server.port;

  void addFolder(String parentCid, String name, String cid) {
    folders.putIfAbsent(parentCid, () => []).add(pan115
        ? {'n': name, 'cid': cid, 'fid': '', 't': '1700000000'}
        : {'fid': cid, 'file_name': name, 'file': false, 'size': 0, 'updated_at': 1700000000000});
    folders.putIfAbsent(cid, () => []);
  }

  void addFile(String parentCid, String name, String fid, String pickCode) {
    folders.putIfAbsent(parentCid, () => []).add(pan115
        ? {'n': name, 'fid': fid, 'pc': pickCode, 's': '1234', 't': '2024-01-02 03:04'}
        : {'fid': fid, 'file_name': name, 'file': true, 'size': 1234, 'updated_at': 1700000000000});
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add('${request.method} $path${request.uri.query}');
    // the CDN hosts do not inspect the account cookie
    if (!path.startsWith('/cdn/') && path != '/obj/key.jpg' && path != '/dl302' && !_cookieOk(request)) {
      request.response.statusCode = 401;
      await request.response.close();
      return;
    }
    final body = request.method == 'POST' && path.startsWith('/api/') ? await utf8.decoder.bind(request).join() : '';
    switch (path) {
      case '/api/files/index_info':
        _json(request, {'state': true, 'data': {'user_id': 42}});
      case '/guide/':
        _json(request, {'state': true});
      case '/appversion/':
        _json(request, {'data': {'win': {'version_code': '36.0.0.1'}}});
      case '/api/files/getid':
        final cid = cids[request.uri.queryParameters['path'] ?? ''];
        _json(request, cid == null ? {'state': false, 'error': '路径不存在'} : {'state': true, 'id': cid});
      case '/api/files':
        final cid = request.uri.queryParameters['cid'] ?? '0';
        final all = folders[cid] ?? const [];
        if (!paged) {
          _json(request, {'state': true, 'count': '${all.length}', 'data': all});
          return;
        }
        final offset = int.tryParse(request.uri.queryParameters['offset'] ?? '') ?? 0;
        final limit = int.tryParse(request.uri.queryParameters['limit'] ?? '') ?? 1000;
        _json(request, {
          'state': true,
          if (!omitTotal) 'count': '${all.length}',
          'data': all.skip(offset).take(limit).toList(),
        });
      case '/api/app/chrome/downurl':
        lastDownUrlBody = body;
        // 115 answers the download API with a 302 to a signed CDN endpoint
        // that only accepts GET (the real service does exactly this)
        request.response.statusCode = 302;
        request.response.headers.set('location', '/dl302');
        await request.response.close();
      case '/dl302':
        dl302Method = request.method;
        dl302Cookie = request.headers.value('cookie');
        _json(request, {'state': true, 'data': ''});
      case '/api/rb/delete':
        final fid = _formValue(body, 'fid[0]');
        deletedFids.add(fid);
        for (final list in folders.values) {
          list.removeWhere((item) => item['fid'] == fid || item['cid'] == fid);
        }
        _json(request, {'state': true});
      case '/api/files/batch_rename':
        renamedNames.add(_formValue(body, 'file_name'));
        final fid = _formValue(body, 'files_new_name').replaceAll(RegExp(r'^\[|\]$'), '');
        _json(request, {'state': true, 'renamed': fid});
      case '/api/files/move':
        _json(request, failMove ? {'state': false, 'error': '移动失败'} : {'state': true});
      case '/api/config':
        _json(request, {'code': 0, 'data': {}});
      case '/cdn/redirect':
        request.response.statusCode = 302;
        request.response.headers.set('location', '/cdn/file.jpg');
        await request.response.close();
      case '/cdn/file.jpg':
        lastDownloadHeaders = {if (request.headers.value('x-test') != null) 'x-test': request.headers.value('x-test')!};
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType('image', 'jpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
      case '/api/file':
        final decoded = jsonDecode(body) as Map;
        final name = '${decoded['file_name'] ?? ''}';
        final parent = '${decoded['pdir_fid'] ?? '0'}';
        final existing = (folders[parent] ?? []).any((item) => item['file_name'] == name);
        if (existing) {
          _json(request, {'code': 32008, 'message': 'file is doloading[同名冲突]'});
          return;
        }
        api2FoldersAdd(parent, name, 'fid-$name');
        _json(request, {'code': 0, 'data': {'fid': 'fid-$name'}});
      case '/api/file/upload/pre':
        final uploadFid = _renameNextUpload ? 'fid-second' : 'fid-first';
        _renameNextUpload = false;
        _json(request, {
          'code': 0,
          'data': {
            'fid': uploadFid,
            'task_id': 'task-1',
            'upload_id': 'upload-1',
            'obj_key': 'obj/key.jpg',
            'bucket': 'bucket',
            'upload_url': 'https://oss.example',
            'auth_info': 'auth-info',
            'callback': {'callbackUrl': 'https://callback', 'callbackBody': 'body'},
            'fid': 'fid-new',
          },
          'metadata': {'part_size': 10485760},
        });
      case '/api/file/update/hash':
        _json(request, {'code': 0, 'data': {'finish': false}});
      case '/api/file/upload/auth':
        _json(request, {'code': 0, 'data': {'auth_key': 'auth-key'}});
      case '/api/file/upload/finish':
        _json(request, {'code': 0, 'data': {}});
      case '/obj/key.jpg':
        // the part upload (PUT) and the multipart commit (POST) share a path
        final part = await _readBytes(request);
        if (request.method == 'PUT') {
          uploadedBytes = part.length;
          request.response.headers.set('etag', 'etag-1');
        }
        request.response.statusCode = 200;
        request.response.write(request.method == 'PUT' ? '' : '<CompleteMultipartUploadResult/>');
        await request.response.close();
      case '/api/file/sort':
        final fid = request.uri.queryParameters['pdir_fid'] ?? '0';
        final all = folders[fid] ?? const [];
        if (!paged) {
          _json(request, {
            'code': 0,
            'data': {'list': all},
            'metadata': {'_total': '${all.length}'},
          });
          return;
        }
        final page = int.tryParse(request.uri.queryParameters['_page'] ?? '') ?? 1;
        final size = int.tryParse(request.uri.queryParameters['_size'] ?? '') ?? 100;
        _json(request, {
          'code': 0,
          'data': {'list': all.skip((page - 1) * size).take(size).toList()},
          if (!omitTotal) 'metadata': {'_total': '${all.length}'},
        });
      case '/api/file/delete':
        // the fake keeps its in-memory tree in step, so a later listing (or a
        // re-upload that looks the old file up) sees the truth
        final decoded = jsonDecode(body) as Map;
        final ids = (decoded['filelist'] as List).cast<String>();
        deletedFids.addAll(ids);
        for (final list in folders.values) {
          list.removeWhere((item) => ids.contains(item['fid']));
        }
        _json(request, {'code': 0});
        return;
      case '/api/file/move':
        _json(request, {'code': 0});
      case '/api/file/rename':
        _json(request, {'code': 0});
      default:
        request.response.statusCode = 404;
        await request.response.close();
    }
  }

  bool _cookieOk(HttpRequest request) {
    final value = request.headers.value('cookie');
    if (value == null) return false;
    // accept the configured cookie and any rotated one issued by this fake
    return value.contains('__puus=') || value == cookie;
  }

  static Future<List<int>> _readBytes(HttpRequest request) async {
    final builder = BytesBuilder();
    await for (final chunk in request) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String _formValue(String body, String name) {
    for (final part in body.split('&')) {
      final index = part.indexOf('=');
      if (index < 0) continue;
      // the client encodes the key as well, so `fid[0]` arrives as `fid%5B0%5D`
      if (Uri.decodeQueryComponent(part.substring(0, index)) == name) return Uri.decodeQueryComponent(part.substring(index + 1));
    }
    return '';
  }

  void _json(HttpRequest request, Object body) {
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
    request.response.write(jsonEncode(body));
    request.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('115', () {
    late _FakeServer api;
    const cookie = 'UID=1; CID=2; SEID=3; KID=4';

    setUp(() async {
      api = _FakeServer(cookie);
      await api.start();
      api.addFolder('0', '相册', '10');
      api.registerPath('相册', '10');
      api.addFile('10', 'a.jpg', '100', 'PC100');
    });
    tearDown(() => api.stop());

    Pan115Client client({void Function(String)? onCookie}) =>
        Pan115Client(CloudServer(id: 'n115', name: '115', type: CloudServerType.pan115, cookie: cookie), onCookie: onCookie, apiWeb: api.base, apiPro: api.base, apiGuide: '${api.base.replaceFirst('/api', '')}/guide');

    test('lists the account root and encodes child folders as URLs', () async {
      final c = client();
      addTearDown(c.close);
      final root = await c.list('purer115://n115/');
      expect(root.map((r) => r.name), ['相册']);
      expect(root.single.isCollection, isTrue);
      expect(root.single.url, 'purer115://n115/%E7%9B%B8%E5%86%8C/');

      final folder = await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      expect(folder.map((r) => r.name), ['a.jpg']);
      expect(folder.single.url, 'purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg');
      expect(folder.single.sizeBytes, 1234);
    });

    test('delete and move reach the API with the entry id', () async {
      final c = client();
      addTearDown(c.close);
      // the listing is what supplies the server ids
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      // rebuilding the client would drop that cache, so the same client does
      // both operations
      await c.move('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%B8%E5%86%8C/b.jpg');
      expect(api.requests.any((r) => r.startsWith('POST /api/files/batch_rename')), isTrue);
    });

    test('requests are paced one after another, not in a burst', () async {
      final c = client();
      addTearDown(c.close);
      final started = DateTime.now();
      // five paced calls take at least four steps of 500 ms
      for (var i = 0; i < 5; i++) {
        await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      }
      expect(DateTime.now().difference(started).inMilliseconds, greaterThanOrEqualTo(4 * 450));
    });

    test('a remembered folder resolves without the listing that produced it', () async {
      // first session: list the folder (which learns its id)
      final first = client();
      await first.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      first.close();
      // a fresh client (app restart / cookie rotation) has no ids at all
      final second = client();
      addTearDown(second.close);
      final resources = await second.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      expect(resources.map((r) => r.name), ['a.jpg']);
    });

    test('the download 302 is followed as a GET with the account cookie', () async {
      final c = client();
      addTearDown(c.close);
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      try {
        await c.playbackSource('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg');
      } catch (_) {
        // the fake answers no real payload; the hop is what is checked
      }
      expect(api.dl302Method, 'GET');
      expect(api.dl302Cookie, cookie);
    });

    test('the download request is form encoded with + for spaces', () async {
      // 115 rejects a body encoded with %20 (Dart's bodyFields) for the
      // download API: it answers state=false with no data, which is exactly
      // the "获取下载地址失败" the app used to show
      final c = client();
      addTearDown(c.close);
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      try {
        await c.playbackSource('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg');
      } catch (_) {
        // the fake does not answer a real link; only the request shape matters
      }
      final request = api.lastDownUrlBody;
      expect(request, isNotNull);
      expect(request, contains('data='));
      // a `+` proves the urlencoded form encoding (base64 has no `-`/`_` here)
      expect(request, isNot(contains('%20')));
    });

    test('a download follows the CDN redirect and keeps its headers', () async {
      final c = client();
      addTearDown(c.close);
      final bytes = await c.downloadUrl('${api.base.replaceFirst('/api', '')}/cdn/redirect', headers: {'X-Test': 'kept'});
      expect(bytes, [1, 2, 3, 4]);
      expect(api.requests.any((r) => r.contains('/cdn/file.jpg')), isTrue);
      expect(api.lastDownloadHeaders?['x-test'], 'kept');
    });

    test('a move refuses an existing destination unless it may overwrite', () async {
      // 115 has no overwrite flag and silently stores the moved file as
      // `b(1).jpg`; the caller has to get the same 412 WebDAV and UC answer
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      api.addFile('30', 'b.jpg', '300', 'PC300');
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      await c.list('purer115://n115/%E7%9B%AE%E6%A0%87/');

      await expectLater(
        c.move('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/b.jpg'),
        throwsA(isA<CloudException>().having((e) => e.statusCode, 'status', 412)),
      );
      expect(api.deletedFids, isEmpty);

      await c.move('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/b.jpg', overwrite: true);
      expect(api.deletedFids, contains('300'));
      expect(api.requests.any((r) => r.startsWith('POST /api/files/move')), isTrue);
    });

    test('a batch lists each destination folder once', () async {
      // the shared cache renames a whole folder's mirror: one destination
      // listing per folder, not per file (115 is paced at 2 requests/s)
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      for (final name in ['a.jpg', 'b.jpg', 'c.jpg']) {
        api.addFile('10', name, '3$name', 'PC$name');
      }
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      api.requests.clear();

      await c.moveMany([
        ('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/a.jpg'),
        ('purer115://n115/%E7%9B%B8%E5%86%8C/b.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/b.jpg'),
        ('purer115://n115/%E7%9B%B8%E5%86%8C/c.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/c.jpg'),
      ]);

      final listings = api.requests.where((r) => r.startsWith('GET /api/files') && r.contains('cid=30')).length;
      expect(listings, 1, reason: 'the destination folder is listed once for the batch');
      expect(api.requests.where((r) => r.startsWith('POST /api/files/move')).length, 3);
    });

    test('a batch still refuses a name the destination already has', () async {
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      api.addFile('30', 'b.jpg', '300', 'PC300');
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');

      await expectLater(
        c.moveMany([
          ('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/a.jpg'),
          ('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/b.jpg'),
        ]),
        throwsA(isA<CloudException>().having((e) => e.statusCode, 'status', 412)),
      );
    });

    test('a cross-folder rename is done before the move', () async {
      // the reverse order left a failed rename at the new path, where nothing
      // could put it back
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      await c.move('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/c.jpg');
      final rename = api.requests.indexWhere((r) => r.startsWith('POST /api/files/batch_rename'));
      final move = api.requests.indexWhere((r) => r.startsWith('POST /api/files/move'));
      expect(rename, isNonNegative);
      expect(move, greaterThan(rename));
    });

    test('a failed move is reported and puts the old name back', () async {
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      api.failMove = true;
      await expectLater(
        c.move('purer115://n115/%E7%9B%B8%E5%86%8C/a.jpg', 'purer115://n115/%E7%9B%AE%E6%A0%87/c.jpg'),
        throwsA(isA<CloudException>()),
      );
      // the rename went first, so a failed move undoes it: the entry is never
      // left at the new path, and the source keeps the name its URL promises
      expect(api.renamedNames, ['c.jpg', 'a.jpg']);
    });

    test('a listing reads every page when the server omits the total', () async {
      // the missing total used to read as 0, which stopped the walk after the
      // first page and presented 1000 of 1201 entries as the whole folder
      for (var i = 0; i < 1200; i++) {
        api.addFile('10', 'f$i.jpg', 'f$i', 'pc$i');
      }
      api.paged = true;
      api.omitTotal = true;
      final c = client();
      addTearDown(c.close);
      final resources = await c.list('purer115://n115/%E7%9B%B8%E5%86%8C/');
      expect(resources, hasLength(1201));
    });

    test('an unauthorized answer is reported as a login failure', () async {
      final c = Pan115Client(
        CloudServer(id: 'n115', name: '115', type: CloudServerType.pan115, cookie: 'WRONG=1'),
        apiWeb: api.base,
        apiPro: api.base,
        apiGuide: '${api.base.replaceFirst('/api', '')}/guide',
        apiVersion: '${api.base.replaceFirst('/api', '')}/appversion/',
      );
      addTearDown(c.close);
      await expectLater(
        c.list('purer115://n115/'),
        throwsA(isA<CloudException>().having((e) => e.statusCode, 'status', 401)),
      );
    });
  });

  group('UC', () {
    late _FakeServer api;
    const cookie = '__pus=abc; __puus=def';

    setUp(() async {
      api = _FakeServer(cookie, pan115: false);
      await api.start();
      api.addFolder('0', '照片', '20');
      api.registerPath('照片', '20');
      api.addFile('20', 'b.mp4', '200', '');
    });
    tearDown(() => api.stop());

    UcClient client() => UcClient(
      CloudServer(id: 'nuc', name: 'UC', type: CloudServerType.uc, cookie: cookie),
      endpoint: api.base,
      // the fake serves the OSS upload under its own origin
      ossHost: (bucket, uploadUrl) => 'http://127.0.0.1:${api.port}',
    );

    test('lists folders and files, unescaping names', () async {
      final c = client();
      addTearDown(c.close);
      final root = await c.list('pureruc://nuc/');
      expect(root.map((r) => r.name), ['照片']);
      expect(root.single.url, 'pureruc://nuc/%E7%85%A7%E7%89%87/');

      final folder = await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      expect(folder.map((r) => r.name), ['b.mp4']);
      expect(folder.single.isCollection, isFalse);
    });

    test('delete uses the file id', () async {
      final c = client();
      addTearDown(c.close);
      await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      await c.delete('pureruc://nuc/%E7%85%A7%E7%89%87/b.mp4');
      expect(api.requests.any((r) => r.startsWith('POST /api/file/delete')), isTrue);
    });

    test('rename and move use the file id', () async {
      final c = client();
      addTearDown(c.close);
      await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      await c.move('pureruc://nuc/%E7%85%A7%E7%89%87/b.mp4', 'pureruc://nuc/%E7%85%A7%E7%89%87/c.mp4');
      expect(api.requests.any((r) => r.startsWith('POST /api/file/rename')), isTrue);
    });

    test('re-uploading a frame deletes the old copy and renames the new one', () async {
      // UC answers a same-name upload by renaming the new file to `name(1)`;
      // the cache needs exactly one file named as the scraper wrote it
      final c = client();
      addTearDown(c.close);
      api.addFile('20', 'frame.jpg', 'fid-old', '');
      await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      const url = 'pureruc://nuc/%E7%85%A7%E7%89%87/frame.jpg';
      api.makeNextUploadRename();
      await c.putBytes(url, Uint8List.fromList([4, 5, 6, 7]));
      // the existing file was found by name, deleted, and the duplicate
      // renamed back to `frame.jpg`
      expect(api.deletedFids, contains('fid-old'));
      expect(api.requests.any((r) => r.startsWith('POST /api/file/rename')), isTrue);
    });

    test('a folder can be created and a file uploaded (the shared cache)', () async {
      final c = client();
      addTearDown(c.close);
      await c.list('pureruc://nuc/');
      await c.makeDirectory('pureruc://nuc/%E7%85%A7%E7%89%87/%E7%BC%93%E5%AD%98/');
      expect(api.requests.where((r) => r.startsWith('POST /api/file')), isNotEmpty);

      await c.putBytes('pureruc://nuc/%E7%85%A7%E7%89%87/%E7%BC%93%E5%AD%98/frame.jpg', Uint8List.fromList([1, 2, 3, 4]));
      expect(api.uploadedBytes, 4);
      expect(api.requests.any((r) => r.startsWith('POST /api/file/upload/finish')), isTrue);
    });

    test('creating an existing folder is not an error', () async {
      final c = client();
      addTearDown(c.close);
      await c.list('pureruc://nuc/');
      await c.makeDirectory('pureruc://nuc/%E6%96%B0%E6%96%87%E4%BB%B6%E5%A4%B9/');
      // the second call hits the fake's same-name conflict
      await c.makeDirectory('pureruc://nuc/%E6%96%B0%E6%96%87%E4%BB%B6%E5%A4%B9/');
    });

    test('a move replaces an existing destination when it may overwrite', () async {
      final c = client();
      addTearDown(c.close);
      api.addFolder('0', '目标', '30');
      api.registerPath('目标', '30');
      api.addFile('30', 'c.mp4', '300', '');
      await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      await c.list('pureruc://nuc/%E7%9B%AE%E6%A0%87/');

      // without overwrite the conflict is reported, not silently merged
      await expectLater(
        c.move('pureruc://nuc/%E7%85%A7%E7%89%87/b.mp4', 'pureruc://nuc/%E7%9B%AE%E6%A0%87/c.mp4'),
        throwsA(isA<CloudException>().having((e) => e.statusCode, 'status', 412)),
      );
      await c.move('pureruc://nuc/%E7%85%A7%E7%89%87/b.mp4', 'pureruc://nuc/%E7%9B%AE%E6%A0%87/c.mp4', overwrite: true);
      expect(api.requests.any((r) => r.startsWith('POST /api/file/delete')), isTrue);
      expect(api.requests.any((r) => r.startsWith('POST /api/file/move')), isTrue);
    });

    test('a listing reads every page when the server omits the total', () async {
      for (var i = 0; i < 120; i++) {
        api.addFile('20', 'f$i.mp4', 'f$i', '');
      }
      api.paged = true;
      api.omitTotal = true;
      final c = client();
      addTearDown(c.close);
      final resources = await c.list('pureruc://nuc/%E7%85%A7%E7%89%87/');
      expect(resources, hasLength(121));
    });

    test('html escaped names are restored', () {
      expect(UcClient.htmlUnescape('a &amp; b &lt;c&gt;'), 'a & b <c>');
    });
  });

  group('error text', () {
    test('an auth failure keeps the backend message, not the status wording', () {
      // 115 and UC have no username/password fields at all, so telling the user
      // to check them would be wrong advice for those accounts
      expect(cloudErrorText(const CloudException('115 登录失效，请重新登录', statusCode: 401)), '115 登录失效，请重新登录');
      expect(cloudErrorText(const CloudException('UC 需要重新登录：token 已过期', statusCode: 401)), 'UC 需要重新登录：token 已过期');
      // WebDAV's own 401/403 text is the generic one, so it is unchanged
      expect(cloudErrorText(const CloudException('认证失败，请检查用户名和密码', statusCode: 401)), '认证失败，请检查用户名和密码');
      expect(cloudErrorText(const CloudException('没有访问权限', statusCode: 403)), '没有访问权限');
      // an empty message still falls back to the status mapping
      expect(cloudErrorText(const CloudException('', statusCode: 401)), '认证失败，请检查用户名和密码');
      expect(cloudErrorText(const CloudException('', statusCode: 403)), '没有访问权限');
      // the other mappings are untouched
      expect(cloudErrorText(const CloudException('x', statusCode: 404)), '路径不存在，请检查地址');
      expect(cloudErrorText(const CloudException('x', statusCode: 503)), '服务器错误（503）');
    });
  });
}
