import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/utils/desktop_input.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';

// The pure desktop input rules: the wheel steps of the column count, the
// player volume / speed steps, the seek steps, and the key-scope stack that
// decides which page receives a key.
void main() {
  group('desktop columns (Ctrl + wheel)', () {
    test('one wheel notch moves a quarter column', () {
      expect(adjustDesktopColumns(3, 100), 3.25);
      expect(adjustDesktopColumns(3, -100), 2.75);
    });

    test('clamps to the mosaic bounds', () {
      expect(adjustDesktopColumns(1, -100), 1);
      expect(adjustDesktopColumns(16, 100), 16);
      expect(adjustDesktopColumns(1, 100, min: 1, max: 4), 1.25);
      expect(adjustDesktopColumns(4, 100, min: 1, max: 4), 4);
    });

    test('no wheel delta leaves the count unchanged', () {
      expect(adjustDesktopColumns(5, 0), 5);
      expect(adjustDesktopColumns(99, 0), 16);
      expect(adjustDesktopColumns(0, 0), 1);
    });
  });

  group('desktop video controls', () {
    test('volume steps are clamped to 0..100', () {
      expect(stepDesktopVolume(50, 5), 55);
      expect(stepDesktopVolume(50, -5), 45);
      expect(stepDesktopVolume(98, 5), 100);
      expect(stepDesktopVolume(2, -5), 0);
      expect(clampDesktopVolume(-10), 0);
      expect(clampDesktopVolume(150), 100);
    });

    test('speed steps walk the list and stop at its ends', () {
      const speeds = <double>[0.5, 0.75, 1, 1.25, 1.5, 2];
      expect(stepDesktopSpeed(1, speeds, up: true), 1.25);
      expect(stepDesktopSpeed(1, speeds, up: false), 0.75);
      expect(stepDesktopSpeed(0.5, speeds, up: false), 0.5);
      expect(stepDesktopSpeed(2, speeds, up: true), 2);
      // a rate between two entries moves to the next one above / below
      expect(stepDesktopSpeed(1.1, speeds, up: true), 1.25);
      expect(stepDesktopSpeed(1.1, speeds, up: false), 1);
    });

    test('seek steps: plain 5s, Shift 1s, Ctrl+Shift 30s', () {
      expect(desktopSeekDeltaMs(fine: false, large: false), 5000);
      expect(desktopSeekDeltaMs(fine: true, large: false), 1000);
      expect(desktopSeekDeltaMs(fine: false, large: true), 30000);
    });
  });

  group('desktop key scope stack', () {
    tearDown(DesktopKeyScope.clearForTest);

    DesktopKeyScope scope(bool current, {bool Function(KeyEvent)? onKey}) => DesktopKeyScope(
      isCurrent: () => current,
      onKey: onKey ?? (event) => false,
    );

    test('no scope gives no handler', () {
      expect(DesktopKeyScope.current, isNull);
    });

    test('the newest current scope wins over the covered one', () {
      final page = scope(true);
      final viewer = scope(true);
      page.attach();
      viewer.attach();
      expect(DesktopKeyScope.current, same(viewer));
      viewer.detach();
      expect(DesktopKeyScope.current, same(page));
    });

    test('a covered scope (route not current) is skipped', () {
      final page = scope(true);
      var viewerCurrent = true;
      final viewer = DesktopKeyScope(isCurrent: () => viewerCurrent, onKey: (_) => false);
      page.attach();
      viewer.attach();
      expect(DesktopKeyScope.current, same(viewer));
      viewerCurrent = false; // a dialog / sheet is on top: neither page handles keys
      page.detach();
      expect(DesktopKeyScope.current, isNull);
    });
  });
}
