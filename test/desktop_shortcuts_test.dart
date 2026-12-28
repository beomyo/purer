import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The desktop key router: the page scope receives its own actions while its
// route is on top, the global actions (back / refresh / full screen / help)
// work below it, bindings come from the stored overrides, and a text field
// keeps its own keys.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await settings.init();
  });

  setUp(() {
    DesktopKeyScope.clearForTest();
    settings.desktopShortcutsJson = null;
    invalidateDesktopShortcutBindings();
    desktopKeyCaptureActive = false;
  });
  tearDown(() => DesktopKeyScope.clearForTest());

  // attaches a page scope that records every action it is asked to handle
  List<DesktopAction> attachScope({Set<DesktopAction> actions = const {}, bool Function(DesktopAction)? onAction}) {
    final fired = <DesktopAction>[];
    DesktopKeyScope(
      isCurrent: () => true,
      actions: actions,
      onAction: (action, event) {
        fired.add(action);
        return onAction?.call(action) ?? true;
      },
    ).attach();
    return fired;
  }

  // Mirrors the app: `DesktopShortcuts` sits below the WidgetsApp Shortcuts
  // (installed by `MaterialApp.builder`), so the router sees arrow keys and
  // Space before Flutter's focus traversal does.
  Future<void> pumpHost(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => DesktopShortcuts(child: child!),
        home: const Scaffold(body: Center(child: Text('body'))),
      ),
    );
    await tester.pump();
  }

  testWidgets('a page action fires on its bound key', (tester) async {
    if (!isDesktopPlatform) return;
    final fired = attachScope(actions: {DesktopAction.focusDown});
    await pumpHost(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(fired, [DesktopAction.focusDown]);
  });

  testWidgets('the global refresh key reaches the page handler, and works while a page scope is absent', (tester) async {
    if (!isDesktopPlatform) return;
    await pumpHost(tester);
    // no page scope: F5 has nothing to refresh, so it is not consumed
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();

    var refreshed = 0;
    DesktopKeyScope(
      isCurrent: () => true,
      onAction: (action, event) {
        if (action == DesktopAction.refresh) refreshed++;
        return action == DesktopAction.refresh;
      },
    ).attach();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(refreshed, 2);
  });

  testWidgets('Esc asks the page first, then falls back to popping the route', (tester) async {
    if (!isDesktopPlatform) return;
    final fired = <DesktopAction>[];
    var popRequested = 0;
    DesktopKeyScope(
      isCurrent: () => true,
      onAction: (action, event) {
        fired.add(action);
        return false; // the page has nothing to leave: let the navigator pop
      },
    ).attach();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: DesktopKeyScope.navigatorKey,
        builder: (context, child) => DesktopShortcuts(child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: Text('second')),
                ),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('second'), findsOneWidget);
    // the page scope returns false, so the root pops the pushed route
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(fired, contains(DesktopAction.back));
    expect(find.text('second'), findsNothing);
    expect(find.text('go'), findsOneWidget);
    expect(popRequested, 0);
  });

  testWidgets('a rebound global key replaces the default', (tester) async {
    if (!isDesktopPlatform) return;
    var refreshed = 0;
    DesktopKeyScope(
      isCurrent: () => true,
      onAction: (action, event) {
        if (action == DesktopAction.refresh) refreshed++;
        return action == DesktopAction.refresh;
      },
    ).attach();
    await pumpHost(tester);

    // move refresh to Ctrl+Alt+Shift+P (and its Ctrl+R alternate to Ctrl+Alt+Shift+Q)
    final bindings = {
      ...resolveShortcutBindings(null),
      DesktopAction.refresh: parseShortcutBinding('ctrl+alt+shift+keyP')!,
      DesktopAction.refreshAlt: parseShortcutBinding('ctrl+alt+shift+keyQ')!,
    };
    settings.desktopShortcutsJson = encodeShortcutBindings(bindings);
    invalidateDesktopShortcutBindings();

    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 0);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(refreshed, 1);
  });

  testWidgets('a focused text field owns its keys (F5 does not refresh)', (tester) async {
    if (!isDesktopPlatform) return;
    var refreshed = 0;
    DesktopKeyScope(
      isCurrent: () => true,
      onAction: (action, event) {
        if (action == DesktopAction.refresh) refreshed++;
        return action == DesktopAction.refresh;
      },
    ).attach();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => DesktopShortcuts(child: child!),
        home: const Scaffold(body: TextField()),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 0);
  });

  testWidgets('while the shortcut capture dialog is open the router stays silent', (tester) async {
    if (!isDesktopPlatform) return;
    var refreshed = 0;
    DesktopKeyScope(
      isCurrent: () => true,
      onAction: (action, event) {
        if (action == DesktopAction.refresh) refreshed++;
        return action == DesktopAction.refresh;
      },
    ).attach();
    await pumpHost(tester);
    desktopKeyCaptureActive = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 0);
    desktopKeyCaptureActive = false;
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 1);
  });
}
