import 'dart:io';

import 'package:purer/ref/mime_types.dart';
import 'package:purer/services/windows/windows_services.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:flutter_test/flutter_test.dart';

// These tests exercise the platform-independent pieces of the Windows port that
// can run in a headless test VM (no Win32 window, no file dialogs). They guard
// the behaviour the Android build already has: the save name gets the right
// extension, and the platform detection is a pure function of the host.
void main() {
  group('Windows port: name/extension helpers', () {
    test('adds the mime extension when the name lacks it', () {
      expect(withExtension('photo', MimeTypes.jpeg), 'photo.jpg');
      expect(withExtension('clip', MimeTypes.mp4), 'clip.mp4');
      expect(withExtension('movie', MimeTypes.mkv), 'movie.mkv');
    });

    test('keeps an already-correct extension', () {
      expect(withExtension('photo.jpg', MimeTypes.jpeg), 'photo.jpg');
      expect(withExtension('photo.JPG', MimeTypes.jpeg), 'photo.JPG');
    });

    test('an unknown mime leaves the name untouched', () {
      expect(withExtension('data', 'application/x-unknown'), 'data');
    });

    test('type group carries the extension and a label', () {
      final group = typeGroupFor(MimeTypes.jpeg, 'photo.jpg');
      expect(group.label, '图片');
      expect(group.extensions, contains('jpg'));
      final json = typeGroupFor(MimeTypes.json, 'progress.json');
      expect(json.label, 'JSON');
      expect(json.extensions, contains('json'));
    });
  });

  group('Windows port: platform detection', () {
    test('isWindowsPlatform matches the host', () {
      expect(isWindowsPlatform, Platform.isWindows);
    });

    test('isDesktopPlatform covers the three desktop OSes', () {
      final expected = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
      expect(isDesktopPlatform, expected);
    });

    test('totalPhysicalMemoryBytes is null off Windows', () {
      if (!Platform.isWindows) {
        expect(totalPhysicalMemoryBytes(), isNull);
      }
    });
  });
}
