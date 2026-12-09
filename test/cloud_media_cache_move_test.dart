import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A minimal WebDAV server that keeps an in-memory tree: enough of PROPFIND,
// MOVE, MKCOL and PUT for the shared cache's move code to run end to end.
class _FakeDav {
  final Map<String, List<String>> dirs = {};
  final Set<String> files = {};
  final List<String> received = [];
  late HttpServer _server;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // flutter_test blocks real connections by default, and this test needs them
    HttpOverrides.global = null;
    _server.listen((request) => _handle(request));
  }

  Future<void> stop() => _server.close(force: true);

  String get root => 'http://127.0.0.1:${_server.port}/dav/';

  void addDir(String path) => dirs.putIfAbsent(_key(path), () => []);

  void addFile(String path) {
    final file = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    files.add(file);
    addDir(file.substring(0, file.lastIndexOf('/') + 1));
  }

  // collection keys always end with a slash; file paths never do
  static String _key(String path) => path.endsWith('/') ? path : '$path/';
  // a real server answers with the path it was asked for, percent-encoded
  static String _href(String path) => Uri(path: path).toString();

  Future<void> _handle(HttpRequest request) async {
    final path = Uri.decodeComponent(request.uri.path);
    received.add('${request.method} $path');
    switch (request.method) {
      case 'PROPFIND':
        final dir = _key(path);
        final children = [
          for (final d in dirs.keys)
            if (d != dir && d.startsWith(dir) && !d.substring(dir.length, d.length - 1).contains('/')) d,
          for (final f in files)
            if (f.startsWith(dir) && !f.substring(dir.length).contains('/')) f,
        ];
        _xml(request, [
          '<D:response><D:href>${_href(dir)}</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
          for (final child in children)
            '<D:response><D:href>${_href(child)}</D:href><D:propstat><D:prop><D:resourcetype>${child.endsWith('/') ? '<D:collection/>' : ''}</D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
        ]);
      case 'MOVE':
        final destination = Uri.decodeComponent(Uri.parse(request.headers.value('Destination')!).path);
        if (files.remove(path)) {
          files.add(destination);
        } else {
          final from = _key(path);
          final to = _key(destination);
          for (final d in dirs.keys.toList()) {
            if (d.startsWith(from)) dirs[to + d.substring(from.length)] = dirs.remove(d)!;
          }
          for (final f in files.toList()) {
            if (f.startsWith(from)) {
              files.remove(f);
              files.add(to + f.substring(from.length));
            }
          }
        }
        request.response.statusCode = 201;
        await request.response.close();
      case 'DELETE':
        // a collection is removed with everything below it, like a real server
        final key = _key(path);
        dirs.removeWhere((d, _) => d == key || d.startsWith(key));
        files.removeWhere((f) => f == path || f.startsWith(key));
        request.response.statusCode = 204;
        await request.response.close();
      case 'MKCOL':
        addDir(path);
        request.response.statusCode = 201;
        await request.response.close();
      case 'PUT':
        await request.drain<void>();
        addFile(path);
        request.response.statusCode = 201;
        await request.response.close();
      default:
        request.response.statusCode = 200;
        await request.response.close();
    }
  }

  static void _xml(HttpRequest request, List<String> responses) {
    request.response.statusCode = 207;
    request.response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
    request.response.write('<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">${responses.join()}</D:multistatus>');
    request.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeDav dav;
  final cacheFolder = 'UC/cache/';

  setUp(() async {
    dav = _FakeDav();
    await dav.start();
    SharedPreferences.setMockInitialValues({
      'cloud_servers': [
        jsonEncode({'id': 'test', 'name': 'test', 'url': dav.root, 'username': '', 'password': ''}),
      ],
      'cloud_thumbnail_cache_enabled': true,
      'cloud_thumbnail_cache_server_id': 'test',
      'cloud_thumbnail_cache_folder_url': '${dav.root}$cacheFolder',
    });
    await settings.init();
    // the settings singleton memoizes the server list across tests, so it is
    // set explicitly to this test's fake server
    settings.cloudServers = [CloudServer(id: 'test', name: 'test', url: dav.root)];
  });

  tearDown(() => dav.stop());

  test('moving a video to another folder carries its frame and sprite', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f2/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4~5x5.jpg');

    await cloudMediaCache.moveEntries({'${dav.root}115/f1/vid.mp4': '${dav.root}115/f2/vid.mp4'});

    expect(dav.files, containsAll(['/dav/UC/cache/115/f2/00.10.00_vid.mp4.jpg', '/dav/UC/cache/115/f2/00.10.00_vid.mp4~5x5.jpg']));
    expect(dav.files.where((f) => f.startsWith('/dav/UC/cache/115/f1/')), isEmpty);
  });

  test('renaming a video in place renames its frame and sprite', () async {
    dav.addDir('/dav/115/f1/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4~5x5.jpg');

    await cloudMediaCache.moveEntries({'${dav.root}115/f1/vid.mp4': '${dav.root}115/f1/renamed.mp4'});

    expect(dav.files, containsAll(['/dav/UC/cache/115/f1/00.10.00_renamed.mp4.jpg', '/dav/UC/cache/115/f1/00.10.00_renamed.mp4~5x5.jpg']));
    expect(dav.files.where((f) => f.contains('_vid.mp4')), isEmpty);
  });

  test('a move that keeps both folder and name touches no cache file', () async {
    dav.addDir('/dav/115/f1/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');

    await cloudMediaCache.moveEntries({'${dav.root}115/f1/vid.mp4': '${dav.root}115/f1/vid.mp4'});

    expect(dav.files, ['/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg']);
    expect(dav.received.where((line) => line.startsWith('MOVE')), isEmpty);
  });

  test('moving several videos mixes renames and folder moves', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f2/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4~5x5.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.02.00_other.mp4.jpg');

    await cloudMediaCache.moveEntries({
      // a move that also renames
      '${dav.root}115/f1/vid.mp4': '${dav.root}115/f2/renamed.mp4',
      // a move into a nested folder that has no mirror yet
      '${dav.root}115/f1/other.mp4': '${dav.root}115/f2/deep/er/other.mp4',
    });

    expect(dav.files, containsAll([
      '/dav/UC/cache/115/f2/00.10.00_renamed.mp4.jpg',
      '/dav/UC/cache/115/f2/00.10.00_renamed.mp4~5x5.jpg',
      '/dav/UC/cache/115/f2/deep/er/00.02.00_other.mp4.jpg',
    ]));
    expect(dav.files.where((f) => f.startsWith('/dav/UC/cache/115/f1/')), isEmpty);
  });

  test('names with spaces and non-ascii characters survive the move', () async {
    dav.addDir('/dav/115/獣会 子目录/');
    dav.addDir('/dav/115/目标 文件夹/');
    dav.addFile('/dav/UC/cache/115/獣会 子目录/00.10.00_视频 一.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/獣会 子目录/00.10.00_视频 一.mp4~4x4.jpg');

    await cloudMediaCache.moveEntries({
      '${dav.root}115/%E7%8D%A3%E4%BC%9A%20%E5%AD%90%E7%9B%AE%E5%BD%95/%E8%A7%86%E9%A2%91%20%E4%B8%80.mp4':
          '${dav.root}115/%E7%9B%AE%E6%A0%87%20%E6%96%87%E4%BB%B6%E5%A4%B9/%E8%A7%86%E9%A2%91%20%E4%B8%80.mp4',
    });

    expect(dav.files, containsAll([
      '/dav/UC/cache/115/目标 文件夹/00.10.00_视频 一.mp4.jpg',
      '/dav/UC/cache/115/目标 文件夹/00.10.00_视频 一.mp4~4x4.jpg',
    ]));
    expect(dav.files.where((f) => f.contains('獣会')), isEmpty);
  });

  test('a video without a frame moves nothing and does not throw', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f2/');

    await cloudMediaCache.moveEntries({'${dav.root}115/f1/none.mp4': '${dav.root}115/f2/none.mp4'});

    expect(dav.files, isEmpty);
  });

  test('a batch lists each destination folder once', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f2/');
    // three cached files moving into the same folder
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_a.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_b.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_c.mp4.jpg');
    dav.received.clear();

    await cloudMediaCache.moveEntries({
      '${dav.root}115/f1/a.mp4': '${dav.root}115/f2/a.mp4',
      '${dav.root}115/f1/b.mp4': '${dav.root}115/f2/b.mp4',
      '${dav.root}115/f1/c.mp4': '${dav.root}115/f2/c.mp4',
    });

    expect(dav.files, containsAll(['/dav/UC/cache/115/f2/00.10.00_a.mp4.jpg', '/dav/UC/cache/115/f2/00.10.00_b.mp4.jpg', '/dav/UC/cache/115/f2/00.10.00_c.mp4.jpg']));
    // WebDAV never lists a MOVE destination (115/UC do, and check it once per
    // folder — see the native client tests); the batch must not add one here
    final props = dav.received.where((line) => line == 'PROPFIND /dav/UC/cache/115/f2/').length;
    expect(props, 0, reason: 'the batch does not list the mirror destination per file');
  });

  test('a folder move carries the per-folder settings and progress with it', () {
    final from = '${dav.root}115/f1/';
    final to = '${dav.root}115/renamed/';
    settings.cloudLayoutPerFolder = true;
    settings.setCloudLayoutFor(from, 'list', video: false);
    settings.recordCloudFolder(from, imageCount: 3, folderCount: 0);
    settings.setCloudFolderScroll(from, 120);
    settings.cloudThumbnailRatePerFolder = true;
    settings.setCloudThumbnailRateForFolder(from, 7);
    settings.setCloudVideoProgress('${from}x.mp4', 4200, 90000);

    settings.moveCloudFolder(from, to);

    expect(settings.cloudLayoutFor(to, video: false), 'list');
    expect(settings.cloudLayoutFor(from, video: false), isNot('list'));
    expect(settings.cloudFolderScroll(to), 120);
    expect(settings.cloudFolderScroll(from), isNull);
    expect(settings.cloudThumbnailRateOverride(to), 7);
    expect(settings.cloudThumbnailRateOverride(from), isNull);
    expect(settings.cloudFolderProgressText(to), isNotNull);
    expect(settings.cloudFolderProgressText(from), isNull);
    expect(settings.cloudVideoPosition('${to}x.mp4'), 4200);
    expect(settings.cloudVideoPosition('${from}x.mp4'), isNull);
  });

  test('deleting a folder removes the whole mirrored subtree of its frames and sprites', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f1/sub/');
    dav.addDir('/dav/115/f2/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4~5x5.jpg');
    dav.addFile('/dav/UC/cache/115/f1/sub/00.20.00_deep.mp4.jpg');
    dav.addFile('/dav/UC/cache/115/f1/sub/00.20.00_deep.mp4.failed-server');
    // a sibling folder whose mirror must stay
    dav.addFile('/dav/UC/cache/115/f2/00.10.00_other.mp4.jpg');

    await cloudMediaCache.removeFolder('${dav.root}115/f1/');

    expect(dav.files, ['/dav/UC/cache/115/f2/00.10.00_other.mp4.jpg']);
    expect(dav.dirs.keys.where((d) => d.startsWith('/dav/UC/cache/115/f1')), isEmpty);
  });

  test('moving the same video again follows it instead of leaving a copy', () async {
    dav.addDir('/dav/115/f1/');
    dav.addDir('/dav/115/f2/');
    dav.addDir('/dav/115/f3/');
    dav.addFile('/dav/UC/cache/115/f1/00.10.00_vid.mp4.jpg');

    await cloudMediaCache.moveEntries({'${dav.root}115/f1/vid.mp4': '${dav.root}115/f2/vid.mp4'});
    await cloudMediaCache.moveEntries({'${dav.root}115/f2/vid.mp4': '${dav.root}115/f3/vid.mp4'});

    expect(dav.files, ['/dav/UC/cache/115/f3/00.10.00_vid.mp4.jpg']);
  });
}
