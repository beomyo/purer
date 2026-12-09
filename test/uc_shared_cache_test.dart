import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/modules/cloud.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:purer/services/media/uc_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A UC-hosted shared thumbnail cache end to end: the mirror folders are
// created, a frame is uploaded, and listing the mirror reads it back. The fake
// speaks UC's API (folders as `file: false`, HTML escaped names, the multipart
// upload) and serves any `/api/*` path, plus the OSS part upload.
class _FakeUc {
  late HttpServer _server;
  final Map<String, List<Map<String, Object?>>> folders = {'0': []};
  final Map<String, Object?> cids = {'': '0'};
  final Map<String, Uint8List> files = {};
  final List<String> requests = [];
  // folder names in the order they were created (the mirror's levels)
  final List<String> createdFolders = [];



  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    HttpOverrides.global = null;
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  String get base => 'http://127.0.0.1:${_server.port}/api';
  int get port => _server.port;

  void registerPath(String path, String fid) => cids[path] = fid;

  void _addFolder(String parentFid, String name, String fid) {
    createdFolders.add(name);
    folders.putIfAbsent(parentFid, () => []).add({'fid': fid, 'file_name': name, 'file': false, 'size': 0, 'updated_at': 1700000000000});
    folders[fid] = [];
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add('${request.method} $path');
    if (path == '/obj/key.jpg') {
      files['uploaded'] = await _readBytes(request);
      request.response.headers.set('etag', 'etag-1');
      request.response.statusCode = 200;
      await request.response.close();
      return;
    }
    final body = request.method == 'POST' ? await utf8.decoder.bind(request).join() : '';
    switch (path) {
      case '/api/config':
        _json(request, {'code': 0, 'data': {}});
      case '/api/file':
        final decoded = jsonDecode(body) as Map;
        final name = '${decoded['file_name'] ?? ''}';
        final parent = '${decoded['pdir_fid'] ?? '0'}';
        if ((folders[parent] ?? []).any((item) => item['file_name'] == name)) {
          // the real service answers a bare 400 for an existing folder
          request.response.statusCode = 400;
          await request.response.close();
          return;
        }
        final fid = 'fid-$name';
        _addFolder(parent, name, fid);
        _json(request, {'code': 0, 'data': {'fid': fid}});
      case '/api/file/upload/pre':
        _json(request, {
          'code': 0,
          'data': {
            'task_id': 'task-1',
            'upload_id': 'upload-1',
            'obj_key': 'obj/key.jpg',
            'bucket': 'bucket',
            'upload_url': 'https://oss.example/',
            'auth_info': 'auth',
            'callback': {'callbackUrl': 'https://cb'},
            'fid': 'fid-new',
          },
          'metadata': {'part_size': 10485760},
        });
      case '/api/file/update/hash':
        _json(request, {'code': 0, 'data': {'finish': false}});
      case '/api/file/upload/auth':
        _json(request, {'code': 0, 'data': {'auth_key': 'key'}});
      case '/api/file/upload/finish':
        _json(request, {'code': 0, 'data': {}});
      case '/api/file/delete':
        // removes the given fids and everything below them, like the real
        // recycle-bin call
        final decoded = jsonDecode(body) as Map;
        final ids = (decoded['filelist'] as List?)?.map((v) => '$v').toSet() ?? const <String>{};
        final removed = <String>{};
        void drop(String fid) {
          for (final child in folders.remove(fid) ?? const <Map<String, Object?>>[]) {
            if (child['file'] == false) drop('${child['fid']}');
          }
          removed.add(fid);
        }

        for (final fid in ids) {
          drop(fid);
        }
        for (final children in folders.values) {
          children.removeWhere((item) => removed.contains('${item['fid']}'));
        }
        files.removeWhere((key, _) => removed.contains(key));
        _json(request, {'code': 0, 'data': {}});
      case '/api/file/sort':
        final fid = request.uri.queryParameters['pdir_fid'] ?? '0';
        _json(request, {
          'code': 0,
          'data': {'list': folders[fid] ?? []},
          'metadata': {'_total': '${folders[fid]?.length ?? 0}'},
        });
      default:
        request.response.statusCode = 404;
        await request.response.close();
    }
  }

  static Future<Uint8List> _readBytes(HttpRequest request) async {
    final builder = BytesBuilder();
    await for (final chunk in request) {
      builder.add(chunk);
    }
    return builder.takeBytes();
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

  late _FakeUc uc;
  late UcClient client;
  final server = CloudServer(id: 'nuc', name: 'UC', type: CloudServerType.uc, cookie: 'x=1');

  setUp(() async {
    uc = _FakeUc();
    await uc.start();
    SharedPreferences.setMockInitialValues({
      'cloud_servers': [jsonEncode({'id': 'nuc', 'name': 'UC', 'type': 'uc', 'cookie': 'x=1'})],
      'cloud_thumbnail_cache_enabled': true,
      'cloud_thumbnail_cache_server_id': 'nuc',
      'cloud_thumbnail_cache_folder_url': 'pureruc://nuc/%E7%BC%93%E5%AD%98/',
    });
    await settings.init();
    settings.cloudServers = [server];
    client = UcClient(server, endpoint: uc.base, ossHost: (bucket, url) => 'http://127.0.0.1:${uc.port}');
    cloudRegistry.setClientForTest('nuc', client);
    cloudMediaCache.reset();
  });

  tearDown(() async {
    cloudRegistry.removeClientForTest('nuc');
    await uc.stop();
  });

  test('creating an already existing folder is not an error', () async {
    // the cache calls makeDirectory on every write; UC answers 400 for an
    // existing name, which must be treated as the desired state
    await client.makeDirectory('pureruc://nuc/%E7%BC%93%E5%AD%98/');
    await client.makeDirectory('pureruc://nuc/%E7%BC%93%E5%AD%98/');
    expect(uc.createdFolders.where((n) => n == '缓存').length, 1);
  });

  test('two unnamed UC accounts keep their own mirror folder', () async {
    // `displayName` falls back to the kind ("UC"). A single unnamed account is
    // mirrored under that bare kind name (so the desktop scraper's folder is
    // reused), and the id comes back as a suffix only when several unnamed
    // accounts of the same kind would otherwise land in the same folder. Either
    // way the two accounts must never share one mirror.
    final unnamed = CloudServer(id: 'nuc2', name: '', type: CloudServerType.uc, cookie: 'x=1');
    expect(unnamed.displayName, 'UC');
    // the mirror path is built from the account, so the public check is that
    // the folder the cache maps a source folder to differs between accounts
    final a = CloudSettings.cloudFolderKey('pureruc://nuc/photo/');
    final b = CloudSettings.cloudFolderKey('pureruc://nuc2/photo/');
    expect(a, isNot(b));
  });

  test('a UC account can host the shared cache', () async {
    expect(settings.cloudThumbnailCacheConfigured, isTrue);
    expect(client.canWrite, isTrue);

    // the cache writes a frame for a video in a remembered folder
    final video = 'pureruc://nuc/%E7%9B%B8%E5%86%8C/vid.mp4';
    final ok = await cloudMediaCache.put(video, Uint8List.fromList([1, 2, 3]), durationMillis: 10000);
    expect(ok, isTrue);
    // the frame went up through the multipart upload
    expect(uc.files['uploaded'], isNotNull);
    expect(uc.requests, contains('POST /api/file/upload/pre'));
    expect(uc.requests, contains('POST /api/file/upload/finish'));

    // the mirror follows the scraper's layout: `<cache>/<service name>/<path>`
    expect(uc.createdFolders, containsAllInOrder(['缓存', 'UC', '相册']));
  });
}
