import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The desktop key router: the page scope receives keys while its route is on
// top, the global shortcuts (F11 / F5 / Esc) work below it, and a text field
// keeps its own keys.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await settings.init();
  });

  setUp(DesktopKeyScope.clearForTest);
  tearDown(DesktopKeyScope.clearForTest);

  Future<void> pumpHost(WidgetTester tester, {bool Function()? onRefresh, int Function()? onBack}) async {
    final scope = DesktopKeyScope(isCurrent: () => true, onKey: (event) => false);
    scope.onRefresh = onRefresh;
    scope.onBack = onBack == null ? null : () {
      onBack();
      return true;
    };
    scope.attach();
    await tester.pumpWidget(
      DesktopShortcuts(
        child: MaterialApp(
          home: Scaffold(body: Builder(builder: (context) => const TextField())),
        ),
      ),
    );
  }

  testWidgets('F5 calls the page refresh, Esc the page back first', (tester) async {
    if (!isDesktopPlatform) return;
    var refreshed = 0;
    var backed = 0;
    await pumpHost(tester, onRefresh: () {
      refreshed++;
      return true;
    }, onBack: () => backed++);
    // move focus to the text field so the root Focus sees the keys
    await tester.tap(find.byType(TextField));
    await tester.pump();
    // unfocus the text field's editable: a text field owns its keys, so the
    // shortcuts must not fire while it is focused
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 0);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(refreshed, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(backed, 1);
  });

  testWidgets('a page key handler consumes its key before the globals', (tester) async {
    if (!isDesktopPlatform) return;
    var pageKeys = 0;
    var refreshed = 0;
    final scope = DesktopKeyScope(
      isCurrent: () => true,
      onKey: (event) {
        if (event.logicalKey == LogicalKeyboardKey.keyK) {
          pageKeys++;
          return true;
        }
        return false;
      },
    );
    scope.onRefresh = () {
      refreshed++;
      return true;
    };
    scope.attach();
    await tester.pumpWidget(
      DesktopShortcuts(
        child: MaterialApp(
          home: Scaffold(body: Builder(builder: (context) => const Text('body'))),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.pump();
    expect(pageKeys, 1);
    expect(refreshed, 0);
  });
}
