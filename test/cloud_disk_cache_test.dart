import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/media/cloud_disk_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await settings.init();
  });

  Future<Directory> tempDir() async {
    final dir = await Directory.systemTemp.createTemp('purer-disk-cache-test-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    return dir;
  }

  test('the initial scan includes files written before the first put', () async {
    final dir = await tempDir();
    // a cache filled by a previous session: the running total used to start at
    // the new write only, losing every earlier file
    await File('${dir.path}/old-a').writeAsBytes(Uint8List(4096));
    await File('${dir.path}/old-b').writeAsBytes(Uint8List(2048));

    final cache = CloudDiskCache(directory: dir);
    await cache.put('http://host/new.jpg', Uint8List(1024));

    expect(await cache.usageBytes(), greaterThanOrEqualTo(4096 + 2048 + 1024));
  });

  test('writes, reads and removals keep an exact running total', () async {
    final dir = await tempDir();
    final cache = CloudDiskCache(directory: dir);

    // settle the total before writing, so the accounting is exact
    expect(await cache.usageBytes(), 0);

    await cache.put('http://host/a.jpg', Uint8List(1500));
    await cache.put('http://host/b.jpg', Uint8List(500));
    expect(await cache.usageBytes(), 2000);

    expect(await cache.has('http://host/a.jpg'), isTrue);
    expect((await cache.get('http://host/a.jpg'))!.length, 1500);
    expect(await cache.get('http://host/missing.jpg'), isNull);

    await cache.remove('http://host/a.jpg');
    expect(await cache.usageBytes(), 500);
    expect(await cache.has('http://host/a.jpg'), isFalse);
  });

  test('a write is atomic: one payload file and no temporary left behind', () async {
    final dir = await tempDir();
    final cache = CloudDiskCache(directory: dir);
    await cache.put('http://host/a.jpg', Uint8List.fromList([1, 2, 3, 4, 5]));

    final files = dir.listSync().whereType<File>().toList();
    expect(files, hasLength(1));
    expect(files.single.path.endsWith('.tmp'), isFalse);
    expect(await files.single.readAsBytes(), [1, 2, 3, 4, 5]);
  });

  test('concurrent writes are serialized and all counted', () async {
    final dir = await tempDir();
    final cache = CloudDiskCache(directory: dir);
    expect(await cache.usageBytes(), 0);

    await Future.wait(List.generate(20, (i) => cache.put('http://host/$i.jpg', Uint8List(100))));
    expect(await cache.usageBytes(), 2000);
    expect(dir.listSync().whereType<File>().length, 20);
  });

  test('clearing drops the total and the directory', () async {
    final dir = await tempDir();
    final cache = CloudDiskCache(directory: dir);
    await cache.put('http://host/a.jpg', Uint8List(700));
    await cache.clear();
    expect(await cache.usageBytes(), 0);
    expect(dir.existsSync(), isFalse);
    // recreated lazily by the next write
    await cache.put('http://host/b.jpg', Uint8List(100));
    expect(dir.existsSync(), isTrue);
    expect(dir.listSync().whereType<File>(), hasLength(1));
  });
}
