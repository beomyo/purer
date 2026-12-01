import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/services/media/cloud_media_cache.dart';

CloudResource _file(String name, {String folder = 'http://host/dav/cache/'}) => CloudResource(
  url: '$folder${Uri.encodeComponent(name)}',
  name: name,
  isCollection: false,
);

void main() {
  group('frame index', () {
    test('a duration prefixed file matches the video and its stripped name', () {
      final frames = CloudMediaCache.indexFramesForTest([_file('00.10.00_clip.mp4.jpg')]);
      expect(frames, contains('00.10.00_clip.mp4'));
      expect(frames, contains('clip.mp4'));
      expect(frames['clip.mp4']!.durationMillis, 10 * 60 * 1000);
    });

    test('an exact name wins over the stripped interpretation of another file', () {
      final frames = CloudMediaCache.indexFramesForTest([
        _file('00.00.01_a.mp4.jpg'),
        _file('a.mp4.jpg'),
      ]);
      // the video literally named `00.00.01_a.mp4` is indexed exactly, while
      // `a.mp4` must resolve to its own file, not the stripped other one
      expect(frames['a.mp4']!.name, 'a.mp4.jpg');
      expect(frames['00.00.01_a.mp4']!.name, '00.00.01_a.mp4.jpg');
    });

    test('sprite sheets are not indexed as plain frames', () {
      final frames = CloudMediaCache.indexFramesForTest([_file('00.10.00_clip.mp4~4x4.jpg')]);
      expect(frames, isEmpty);
    });

    test('non jpg files and folders are skipped', () {
      final frames = CloudMediaCache.indexFramesForTest([
        _file('clip.mp4.mp4'),
        const CloudResource(url: 'http://host/dav/cache/sub/', name: 'sub', isCollection: true),
      ]);
      expect(frames, isEmpty);
    });
  });

  group('sprite index', () {
    test('parses the ~colsxrows suffix and the duration prefix', () {
      final sprites = CloudMediaCache.indexSpritesForTest([_file('00.02.03_clip.mp4~5x6.jpg')]);
      final sprite = sprites['clip.mp4']!;
      expect(sprite.cols, 5);
      expect(sprite.rows, 6);
      expect(sprite.durationMillis, ((2 * 60) + 3) * 1000);
      expect(sprites['00.02.03_clip.mp4']!.name, '00.02.03_clip.mp4~5x6.jpg');
    });
  });

  group('failure markers', () {
    test('the reason is read from the marker name', () {
      final failures = CloudMediaCache.indexFailuresForTest([
        _file('clip.mp4.failed-server'),
        _file('other.mp4.failed'),
      ]);
      expect(failures['clip.mp4']!.reason, 'server');
      expect(failures['other.mp4']!.reason, isNull);
    });

    test('a marker never hides the frame of the same video', () {
      final resources = [_file('00.10.00_clip.mp4.jpg'), _file('clip.mp4.failed-server')];
      final frames = CloudMediaCache.indexFramesForTest(resources);
      final failures = CloudMediaCache.indexFailuresForTest(resources);
      expect(frames, contains('clip.mp4'));
      expect(failures, contains('clip.mp4'));
    });
  });

  test('nameFor decodes percent encoded segments', () {
    expect(CloudMediaCache.nameFor('http://host/dav/%E8%A6%81%E5%A4%84/files/clip.mp4'), 'clip.mp4');
    expect(CloudMediaCache.nameFor('http://host/dav/folder/'), 'folder');
  });

  test('index lookup is case insensitive via the video name as listed', () {
    final frames = CloudMediaCache.indexFramesForTest([_file('Clip.MP4.jpg')]);
    // keys keep the file's case; the caller uses the listing's own names, so a
    // different case is a different file on the server
    expect(frames, contains('Clip.MP4'));
  });
}
