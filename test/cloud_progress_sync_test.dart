import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await settings.init();
  });

  test('a shared record merges additively and never lowers progress', () {
    settings.recordCloudFolder('http://host/dav/a/', imageCount: 4, folderCount: 0);
    settings.markCloudImageLoaded('http://host/dav/a/1.jpg');
    settings.markCloudFolderVisited('http://host/dav/b/');
    settings.setCloudVideoProgress('http://host/dav/a/clip.mp4', 1000, 5000);

    final changed = settings.importCloudBrowsingState({
      'updatedAt': 1000,
      'lastLocationAt': 1000,
      'lastLocation': {'serverId': 's2', 'url': 'http://host/dav/other/'},
      'folderStats': {
        'version': 1,
        'folders': {
          'http://host/dav/a/': {
            'images': 2,
            'folders': 0,
            'visited': 0,
            'loaded': ['deadbeef'],
          },
          'http://host/dav/c/': {
            'images': 6,
            'folders': 0,
            'visited': 0,
            'loaded': [],
          },
        },
      },
      'visited': ['http://host/dav/b/', 'http://host/dav/c/'],
      'scrolls': ['http://host/dav/a/\t123.4', 'http://host/dav/c/\t50.0'],
      'videoPositions': ['http://host/dav/a/other.mp4\t2500\t9000'],
      'imageDimensions': ['http://host/dav/c/x.jpg\t4000\t3000'],
      'layouts': ['http://host/dav/c/\tgrid'],
    });

    expect(changed, isTrue);
    // the local position survives, the other device's video is added
    expect(settings.cloudVideoPosition('http://host/dav/a/clip.mp4'), 1000);
    expect(settings.cloudVideoPosition('http://host/dav/a/other.mp4'), 2500);
    // a folder only the other device knows keeps its own total
    expect(settings.cloudFolderProgressText('http://host/dav/c/'), '0/6');
    // the folder that was already partly seen here keeps its count
    expect(settings.cloudFolderProgressText('http://host/dav/a/'), '2/4');
    expect(settings.cloudImageDimensions('http://host/dav/c/x.jpg'), (4000, 3000));
    expect(settings.cloudFolderScroll('http://host/dav/a/'), 123.4);
    expect(settings.cloudFolderScroll('http://host/dav/c/'), 50.0);
    // the last location of the shared record is newer than the local one
    expect(settings.cloudLastUrl, 'http://host/dav/other/');
    expect(settings.isCloudVisited('http://host/dav/c/'), isTrue);
  });

  test('an older shared last location does not move this device back', () {
    settings.setCloudLastLocation('s1', 'http://host/dav/here/');
    final localAt = settings.cloudLastLocationChangedAt;
    expect(localAt, greaterThan(0));

    settings.importCloudBrowsingState({
      'updatedAt': localAt - 1,
      'lastLocationAt': localAt - 1,
      'lastLocation': {'serverId': 's1', 'url': 'http://host/dav/older/'},
    });
    expect(settings.cloudLastUrl, 'http://host/dav/here/');
  });

  test('the picture a folder was left at is part of the record', () {
    settings.setCloudFolderImageIndex('http://host/dav/p/', 12);
    settings.flushCloudFolderImageIndices();
    expect(settings.cloudFolderImageIndex('http://host/dav/p/'), 12);
    final record = settings.exportCloudBrowsingState();
    expect(record['imageIndices'], contains(endsWith('\t12')));

    settings.clearCloudFolderImageIndices();
    expect(settings.cloudFolderImageIndex('http://host/dav/p/'), isNull);
    expect(settings.importCloudBrowsingState(record), isTrue);
    expect(settings.cloudFolderImageIndex('http://host/dav/p/'), 12);
  });

  test('an exported record can be merged back on a second device', () {
    settings.recordCloudFolder('http://host/dav/p/', imageCount: 3, folderCount: 1);
    settings.markCloudFolderVisited('http://host/dav/p/sub/');
    final exported = settings.exportCloudBrowsingState();

    // a second device starts empty and reads the first one's record
    settings.cloudVisited = const [];
    settings.clearCloudFolderProgress();
    settings.applyCloudLastLocation(null, null, changedAt: 0);

    expect(settings.importCloudBrowsingState(exported), isTrue);
    expect(settings.cloudFolderProgressText('http://host/dav/p/'), '0/3');
  });
}
