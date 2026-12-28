import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/utils/desktop_input.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';

// The pure desktop input rules: the wheel steps of the column count, the
// player volume / speed steps, the seek steps, the shortcut binding format,
// the conflict rules and the key-scope stack that decides which page receives
// a key.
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

    test('seek steps: plain 5s, Shift 1s, large 30s', () {
      expect(desktopSeekDeltaMs(fine: false, large: false), 5000);
      expect(desktopSeekDeltaMs(fine: true, large: false), 1000);
      expect(desktopSeekDeltaMs(fine: false, large: true), 30000);
    });
  });

  group('shortcut bindings', () {
    test('the defaults parse and round-trip', () {
      for (final action in DesktopAction.values) {
        final binding = parseShortcutBinding(action.defaultBinding);
        expect(binding, isNotNull, reason: 'default of ${action.id}');
        expect(binding!.toStorage(), action.defaultBinding);
      }
    });

    test('modifiers and named keys round-trip', () {
      final binding = parseShortcutBinding('ctrl+alt+shift+keyA')!;
      expect(binding.control, isTrue);
      expect(binding.alt, isTrue);
      expect(binding.shift, isTrue);
      expect(binding.key, LogicalKeyboardKey.keyA);
      expect(binding.toStorage(), 'ctrl+alt+shift+keyA');
      expect(binding.toLabel(), 'Ctrl+Alt+Shift+A');
    });

    test('labels of the special keys stay readable', () {
      expect(parseShortcutBinding('escape')!.toLabel(), 'Esc');
      expect(parseShortcutBinding('alt+arrowLeft')!.toLabel(), 'Alt+←');
      expect(parseShortcutBinding('f5')!.toLabel(), 'F5');
      expect(parseShortcutBinding('space')!.toLabel(), 'Space');
      expect(parseShortcutBinding('bracketLeft')!.toLabel(), '[');
    });

    test('an unknown key id round-trips in hex', () {
      const id = 0x00100000999;
      final binding = ShortcutBinding(LogicalKeyboardKey(id), control: true);
      final stored = binding.toStorage();
      expect(stored, 'ctrl+0x100000999');
      expect(parseShortcutBinding(stored), binding);
    });

    test('malformed values are rejected', () {
      expect(parseShortcutBinding(null), isNull);
      expect(parseShortcutBinding(''), isNull);
      expect(parseShortcutBinding('ctrl'), isNull);
      expect(parseShortcutBinding('ctrl+alt'), isNull);
      expect(parseShortcutBinding('ctrl+keyA+keyB'), isNull);
      expect(parseShortcutBinding('noSuchKey'), isNull);
      expect(parseShortcutBinding('0xzz'), isNull);
    });

    test('the shift-ignoring binding matches with or without Shift', () {
      final binding = parseShortcutBinding('arrowLeft')!;
      // a bare HardwareKeyboard has no keys pressed
      final keyboard = HardwareKeyboard();
      expect(binding.matches(const KeyDownEvent(physicalKey: PhysicalKeyboardKey.arrowLeft, logicalKey: LogicalKeyboardKey.arrowLeft, timeStamp: Duration.zero), keyboard, ignoreShift: true), isTrue);
      // with Shift the default match fails, the step-match still accepts it
      keyboard.handleKeyEvent(const KeyDownEvent(physicalKey: PhysicalKeyboardKey.shiftLeft, logicalKey: LogicalKeyboardKey.shiftLeft, timeStamp: Duration.zero));
      final event = const KeyDownEvent(physicalKey: PhysicalKeyboardKey.arrowLeft, logicalKey: LogicalKeyboardKey.arrowLeft, timeStamp: Duration.zero);
      expect(binding.matches(event, keyboard), isFalse);
      expect(binding.matches(event, keyboard, ignoreShift: true), isTrue);
    });

    test('only the video seek actions ignore Shift', () {
      expect(DesktopAction.videoSeekBack.ignoresShift, isTrue);
      expect(DesktopAction.videoSeekForward.ignoresShift, isTrue);
      expect(DesktopAction.open.ignoresShift, isFalse);
    });

    test('overrides are layered over the defaults and only differences are stored', () {
      final defaults = resolveShortcutBindings(null);
      expect(defaults[DesktopAction.fullScreen]!.toStorage(), 'f11');

      final changed = {...defaults, DesktopAction.fullScreen: parseShortcutBinding('ctrl+alt+keyF')!};
      final json = encodeShortcutBindings(changed);
      expect(json, contains('fullScreen'));
      expect(json, isNot(contains('shortcutsHelp')));

      final resolved = resolveShortcutBindings(json);
      expect(resolved[DesktopAction.fullScreen]!.toStorage(), 'ctrl+alt+keyF');
      expect(resolved[DesktopAction.shortcutsHelp]!.toStorage(), 'f1');

      // garbage falls back to the defaults instead of throwing
      expect(resolveShortcutBindings('not json')[DesktopAction.fullScreen]!.toStorage(), 'f11');
      expect(resolveShortcutBindings('{"fullScreen": "bogus"}')[DesktopAction.fullScreen]!.toStorage(), 'f11');
    });

    test('a conflict is a global clash or a same-page duplicate', () {
      final bindings = resolveShortcutBindings(null);
      // rebinding open to Space collides with the browser's select toggle
      expect(shortcutConflict(DesktopAction.open, parseShortcutBinding('space')!, bindings), DesktopAction.selectToggle);
      // the same key on another page does not collide: Space is open (browser)
      // and play/pause (video), which is how the defaults are set up
      expect(shortcutConflict(DesktopAction.viewerAutoFlip, parseShortcutBinding('space')!, bindings), isNull);
      // a global action collides with anything on any page
      expect(shortcutConflict(DesktopAction.fullScreen, parseShortcutBinding('space')!, bindings), isNotNull);
      expect(shortcutConflict(DesktopAction.open, parseShortcutBinding('f11')!, bindings), DesktopAction.fullScreen);
      // an unused combination has no conflict
      expect(shortcutConflict(DesktopAction.open, parseShortcutBinding('ctrl+alt+shift+keyQ')!, bindings), isNull);
    });
  });

  group('desktop key scope stack', () {
    tearDown(DesktopKeyScope.clearForTest);

    DesktopKeyScope scope(bool current) => DesktopKeyScope(isCurrent: () => current, onAction: (_, _) => false);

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
      final viewer = DesktopKeyScope(isCurrent: () => viewerCurrent, onAction: (_, _) => false);
      page.attach();
      viewer.attach();
      expect(DesktopKeyScope.current, same(viewer));
      viewerCurrent = false; // a dialog / sheet is on top: neither page handles keys
      page.detach();
      expect(DesktopKeyScope.current, isNull);
    });
  });
}
