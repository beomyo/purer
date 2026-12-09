import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/media/cloud_progress_store.dart';
import 'package:purer_model/purer_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Deleting a folder on the server removes everything below it, so the values
// the app keeps per path have to go with it. Deleting only the folder's own
// entry used to leave its subfolders and files behind: a folder re-created at
// the same path then showed the progress of files that no longer existed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const root = 'https://host/dav/';
  const folder = 'https://host/dav/相册/';
  const child = 'https://host/dav/相册/子目录/';
  const sibling = 'https://host/dav/其他/';
  const video = 'https://host/dav/相册/v.mp4';
  const nested = 'https://host/dav/相册/子目录/n.mp4';
  // a name that only starts with the deleted folder's name: not inside it
  const lookalike = 'https://host/dav/相册备份/';

  setUp(() {
    // per-folder layout and rate still live in the preferences (they are small),
    // everything else in the bulk progress store
    SharedPreferences.setMockInitialValues({
      SettingKeys.cloudFolderLayoutsKey: ['$folder\tgrid', '$child\tlist', '$sibling\tmosaic'],
      SettingKeys.cloudThumbnailFolderRateKey: ['$folder\t5', '$child\t6', '$sibling\t7'],
    });
    cloudProgressStore.replaceRowsForTest({
      SettingKeys.cloudFolderStatsKey: [
        // key \t images \t folders \t visited \t hashes \t complete
        '$folder\t2\t0\t0\t\t0',
        '$child\t1\t0\t0\t\t0',
        '$sibling\t3\t0\t0\t\t0',
        '$lookalike\t1\t0\t0\t\t0',
      ],
      SettingKeys.cloudVisitedFoldersKey: [folder, child, sibling, lookalike],
      SettingKeys.cloudVideoPositionsKey: ['$video\t1000\t5000', '$nested\t2000\t6000', 'https://host/dav/其他/o.mp4\t3000\t7000'],
      SettingKeys.cloudImageDimensionsKey: ['$video.jpg\t100\t200', '$nested.jpg\t300\t400'],
      SettingKeys.cloudFolderScrollPositionsKey: ['$folder\t120.0', '$child\t30.0', '$sibling\t10.0'],
    });
  });

  test('the deleted folder and everything below it are forgotten', () async {
    await settings.init();
    settings.forgetCloudSubtree(folder);

    expect(settings.cloudFolderProgressText(folder), isNull);
    expect(settings.cloudFolderProgressText(child), isNull);
    // siblings and a name that merely starts with the deleted folder's survive
    expect(settings.cloudFolderProgressText(sibling), isNotNull);
    expect(settings.cloudFolderProgressText(lookalike), isNotNull);

    expect(settings.isCloudFolderVisited(folder), isFalse);
    expect(settings.isCloudFolderVisited(child), isFalse);
    expect(settings.isCloudFolderVisited(sibling), isTrue);
    expect(settings.isCloudFolderVisited(lookalike), isTrue);

    expect(settings.cloudVideoPosition(video), isNull);
    expect(settings.cloudVideoDuration(video), isNull);
    expect(settings.cloudVideoPosition(nested), isNull);
    expect(settings.cloudVideoPosition('https://host/dav/其他/o.mp4'), 3000);

    expect(settings.cloudImageDimensions('$video.jpg'), isNull);
    expect(settings.cloudImageDimensions('$nested.jpg'), isNull);

    expect(settings.cloudFolderScroll(folder), isNull);
    expect(settings.cloudFolderScroll(child), isNull);
    expect(settings.cloudFolderScroll(sibling), 10);

    expect(settings.cloudThumbnailRateOverride(folder), isNull);
    expect(settings.cloudThumbnailRateOverride(child), isNull);
    expect(settings.cloudThumbnailRateOverride(sibling), 7);

    expect(settings.cloudLayoutFor(folder, video: false), isNot('grid'));
    expect(settings.cloudLayoutFor(child, video: false), isNot('list'));
  });

  test('the bare URL is the same folder as its trailing-slash key', () async {
    await settings.init();
    settings.forgetCloudSubtree('https://host/dav/相册');
    expect(settings.cloudFolderProgressText(folder), isNull);
    expect(settings.cloudVideoPosition(video), isNull);
  });
}
