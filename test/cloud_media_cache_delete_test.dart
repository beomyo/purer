import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A backend that only records what it is asked to delete: the shared cache's
// cleanup is about which mirror directories a deleted source folder takes with
// it, not about the protocol underneath.
class _RecordingClient extends Fake implements CloudClient {
  final Set<String> deleted = <String>{};
  final List<String> listed = [];

  @override
  Map<String, String> get requestHeaders => const {};

  @override
  bool get canWrite => true;

  @override
  Future<CloudPlaybackSource> playbackSource(String url) async => CloudPlaybackSource(url);

  @override
  Future<List<CloudResource>> list(String url) async {
    listed.add(url);
    return const [];
  }

  @override
  Future<Uint8List> getBytes(String url, {CloudAbort? abort, void Function(int cumulativeBytes, int? totalBytes)? onProgress}) async => Uint8List(0);

  @override
  Future<Uint8List> downloadUrl(String url, {Map<String, String> headers = const {}, CloudAbort? abort}) async => Uint8List(0);

  @override
  Future<void> delete(String url) async => deleted.add(url);

  @override
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false}) async {}

  @override
  Future<void> makeDirectory(String url) async {}

  @override
  Future<void> putBytes(String url, Uint8List bytes, {String contentType = 'application/octet-stream'}) async {}

  @override
  Future<void> testConnection() async {}

  @override
  void invalidate(String url) {}

  @override
  Future<void> primeFolder(String url) async {}

  @override
  void close() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _RecordingClient client;
  final cacheServer = CloudServer(id: 'cache', name: 'Cache', url: 'https://dav.example/dav/');

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'cloud_servers': [
        '{"id":"cache","name":"Cache","url":"https://dav.example/dav/"}',
        // an unnamed native account: its mirror used to be rooted at the kind
        // name plus the account id
        '{"id":"n115","name":"","type":"115"}',
      ],
      'cloud_thumbnail_cache_enabled': true,
      'cloud_thumbnail_cache_server_id': 'cache',
      'cloud_thumbnail_cache_folder_url': 'https://dav.example/dav/thumbnails/',
    });
    await settings.init();
    settings.cloudServers = [
      cacheServer,
      CloudServer(id: 'n115', name: '', type: CloudServerType.pan115),
    ];
    client = _RecordingClient();
    cloudRegistry.setClientForTest('cache', client);
    cloudMediaCache.reset();
  });

  tearDown(() => cloudRegistry.removeClientForTest('cache'));

  test('deleting a source folder removes its mirror, under both mirror roots', () async {
    const source = 'purer115://n115/相册/';
    final current = cloudMediaCache.mirrorDirForTest(source)!;
    final legacy = cloudMediaCache.legacyMirrorDirForTest(source)!;
    // the two names really differ here, so both DELETEs are meaningful
    expect(legacy, isNot(current));

    await cloudMediaCache.removeFolder(source);

    expect(client.deleted, containsAll([current, legacy]));
  });

  test('a WebDAV source folder only has one mirror to delete', () async {
    const source = 'https://dav.example/dav/相册/';
    expect(cloudMediaCache.legacyMirrorDirForTest(source), isNull);
    final current = cloudMediaCache.mirrorDirForTest(source)!;

    await cloudMediaCache.removeFolder(source);

    expect(client.deleted, [current]);
  });
}
