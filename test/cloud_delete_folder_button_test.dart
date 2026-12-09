import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:purer/l10n/l10n.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/common/services.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/media_fetch_service.dart';
import 'package:purer/widgets/cloud/cloud_browser_page.dart';
import 'package:purer/widgets/common/providers/durations_provider.dart';
import 'package:purer/widgets/common/providers/media_query_data_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A backend with a fixed tree: the browser page only needs listings and the
// delete call to exercise the address bar's delete action end to end.
class _TreeClient extends Fake implements CloudClient {
  _TreeClient(this.tree);

  final Map<String, List<CloudResource>> tree;
  final List<String> deleted = [];

  @override
  Map<String, String> get requestHeaders => const {};

  @override
  bool get canWrite => false;

  @override
  Future<List<CloudResource>> list(String url) async {
    final key = url.endsWith('/') ? url : '$url/';
    return tree[key] ?? const [];
  }

  @override
  Future<void> delete(String url) async {
    deleted.add(url);
    final key = url.endsWith('/') ? url : '$url/';
    tree.remove(key);
    // ... and from the parent's listing
    final parent = key.substring(0, key.lastIndexOf('/', key.length - 2) + 1);
    tree[parent]?.removeWhere((resource) => resource.url == url || resource.url == key);
  }

  @override
  Future<CloudPlaybackSource> playbackSource(String url) async => CloudPlaybackSource(url);

  @override
  Future<Uint8List> getBytes(String url, {CloudAbort? abort, void Function(int cumulativeBytes, int? totalBytes)? onProgress}) async => Uint8List(0);

  @override
  Future<Uint8List> downloadUrl(String url, {Map<String, String> headers = const {}, CloudAbort? abort}) async => Uint8List(0);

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

CloudResource _folder(String url, String name) => CloudResource(url: url, name: name, isCollection: true);

// the page's thumbnail bookkeeping is not under test here: every call answers
// empty
class FakeMediaFetchService extends Fake implements MediaFetchService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const root = 'https://dav.example/dav/';
  const first = '${root}A/';
  const second = '${root}B/';
  const last = '${root}C/';
  late _TreeClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'cloud_servers': ['{"id":"s","name":"S","url":"$root"}'],
      'cloud_show_thumbnails': false,
    });
    await settings.init();
    settings.cloudServers = [CloudServer(id: 's', name: 'S', url: root)];
    client = _TreeClient({
      root: [_folder(first, 'A'), _folder(second, 'B'), _folder(last, 'C')],
      first: [_folder('${first}sub/', 'sub')],
      second: [_folder('${second}sub/', 'sub')],
      last: const [],
    });
    cloudRegistry.setClientForTest('s', client);
    // the page stops the thumbnail work of the folder it leaves on dispose,
    // which reaches the platform fetch service through the service locator
    if (!getIt.isRegistered<MediaFetchService>()) {
      getIt.registerLazySingleton<MediaFetchService>(() => FakeMediaFetchService());
    }
  });

  tearDown(() => cloudRegistry.removeClientForTest('s'));

  Future<void> pumpPage(WidgetTester tester, {String? initialUrl}) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<Settings>.value(value: settings),
          DurationsProvider(),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: const [...AppLocalizations.localizationsDelegates, ...GlobalMaterialLocalizations.delegates],
          supportedLocales: const [Locale('zh')],
          builder: (context, child) => MediaQueryDataProvider(child: child!),
          home: CloudBrowserPage(server: settings.cloudServers.first, initialUrl: initialUrl ?? root),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('deleting the current folder opens the next sibling', (tester) async {
    await pumpPage(tester, initialUrl: first);

    await tester.tap(find.byTooltip('删除当前文件夹'));
    await tester.pumpAndSettle();
    // the confirmation names the folder it removes
    expect(find.textContaining('「A」'), findsOneWidget);

    // the dialog's title is the action's name too, so the button is the one
    // inside the dialog's action row
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();

    expect(client.deleted, [first]);
    // the deleted folder is gone and the next one is on screen: its own
    // subfolder is listed
    expect(find.text('B'), findsOneWidget);
    expect(find.text('sub'), findsOneWidget);
    // settings flushes and the feedback toast run on timers: let them fire
    // inside the test, or the binding reports them as pending
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('deleting the last folder goes back to the parent', (tester) async {
    await pumpPage(tester, initialUrl: last);

    await tester.tap(find.byTooltip('删除当前文件夹'));
    await tester.pumpAndSettle();
    // the dialog's title is the action's name too, so the button is the one
    // inside the dialog's action row
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();

    expect(client.deleted, [last]);
    // the parent's listing, without the folder that was deleted
    expect(find.text('A'), findsOneWidget);
    expect(find.text('C'), findsNothing);
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('the service root has no delete button', (tester) async {
    await pumpPage(tester);
    expect(find.byTooltip('删除当前文件夹'), findsNothing);
    await tester.pump(const Duration(seconds: 20));
  });
}
