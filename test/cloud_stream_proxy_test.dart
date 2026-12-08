import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_stream_proxy.dart';

// The loopback proxy the player is pointed at for a native service: it has to
// resolve the provider's direct link itself (it expires), forward the provider's
// headers, keep Range (seeking), and follow a redirect while carrying those
// headers across it.
class _FakeCdn {
  late HttpServer _server;
  final List<Map<String, String?>> requests = [];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    HttpOverrides.global = null;
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  String get base => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    requests.add({
      'path': request.uri.path,
      'ua': request.headers.value('user-agent'),
      'referer': request.headers.value('referer'),
      'cookie': request.headers.value('cookie'),
      'range': request.headers.value('range'),
    });
    switch (request.uri.path) {
      case '/redirect':
        request.response.statusCode = 302;
        request.response.headers.set('location', '/file.mp4');
        await request.response.close();
      // what an expired CDN link answers: the proxy must ask for a new one
      case '/stale.mp4':
        request.response.statusCode = 403;
        await request.response.close();
      case '/file.mp4':
        final payload = List<int>.generate(100, (i) => i);
        final range = request.headers.value('range');
        if (range != null) {
          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
          final start = int.parse(match.group(1)!);
          final end = match.group(2)!.isEmpty ? payload.length - 1 : int.parse(match.group(2)!);
          final slice = payload.sublist(start, end + 1);
          request.response.statusCode = 206;
          request.response.headers.set('content-range', 'bytes $start-$end/${payload.length}');
          request.response.headers.set('accept-ranges', 'bytes');
          request.response.headers.contentType = ContentType('video', 'mp4');
          request.response.add(slice);
        } else {
          request.response.statusCode = 200;
          request.response.headers.set('accept-ranges', 'bytes');
          request.response.headers.contentType = ContentType('video', 'mp4');
          request.response.add(payload);
        }
        await request.response.close();
      default:
        request.response.statusCode = 404;
        await request.response.close();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeCdn cdn;
  late CloudStreamProxy proxy;

  setUp(() async {
    cdn = _FakeCdn();
    await cdn.start();
    proxy = CloudStreamProxy();
  });

  tearDown(() async {
    await proxy.dispose();
    await cdn.stop();
  });

  Future<HttpClientResponse> get(String url, {String? range}) async {
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(url));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    return response;
  }

  test('the provider headers reach the CDN through the proxy', () async {
    final url = await proxy.urlFor(
      'purer115://headers',
      () async => CloudPlaybackSource(
        '${cdn.base}/redirect',
        headers: {
          'User-Agent': 'Mozilla/5.0 115Browser/x',
          'Referer': 'https://115.com/',
          'Cookie': 'UID=1; CID=2',
        },
      ),
    );
    final response = await get(url);
    final body = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    expect(response.statusCode, 200);
    expect(body.length, 100);
    // the redirect was followed by the proxy, and every hop carried the headers
    expect(cdn.requests.map((r) => r['path']), containsAll(['/redirect', '/file.mp4']));
    expect(cdn.requests.last['ua'], 'Mozilla/5.0 115Browser/x');
    expect(cdn.requests.last['referer'], 'https://115.com/');
    expect(cdn.requests.last['cookie'], 'UID=1; CID=2');
  });

  test('a Range request is forwarded and answered as a partial response', () async {
    final url = await proxy.urlFor('purer115://range', () async => CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'}));
    final response = await get(url, range: 'bytes=10-19');
    final body = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    expect(response.statusCode, 206);
    expect(body, List<int>.generate(10, (i) => 10 + i));
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 10-19/100');
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(cdn.requests.single['range'], 'bytes=10-19');
  });

  test('an unknown token is a 404, not an open proxy', () async {
    final known = Uri.parse(await proxy.urlFor('purer115://known', () async => CloudPlaybackSource('${cdn.base}/file.mp4')));
    final response = await get('http://127.0.0.1:${known.port}/nope');
    await response.drain<void>();
    expect(response.statusCode, 404);
  });

  test('a storage URL as key still yields a usable local URL', () async {
    // the key (a purer115:// URL) contains slashes and escapes: it must not
    // leak into the local path, or the player asks for a different route
    final url = await proxy.urlFor(
      'purer115://abc/%E7%9B%B8%E5%86%8C/vid.mp4',
      () async => CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'}),
    );
    expect(Uri.parse(url).pathSegments, hasLength(1));
    final response = await get(url);
    await response.drain<void>();
    expect(response.statusCode, 200);
  });

  test('a HEAD request does not download the body', () async {
    final url = await proxy.urlFor('purer115://head', () async => CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'}));
    final client = HttpClient();
    final request = await client.headUrl(Uri.parse(url));
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(response.headers.contentType?.mimeType, 'video/mp4');
  });

  test('a burst of requests resolves the link once', () async {
    var resolves = 0;
    final url = await proxy.urlFor('purer115://burst', () async {
      resolves++;
      return CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'});
    });
    for (var i = 0; i < 3; i++) {
      final response = await get(url, range: 'bytes=0-9');
      await response.drain<void>();
      expect(response.statusCode, 206);
    }
    expect(resolves, 1);
  });

  test('an expired link is re-resolved and the request retried once', () async {
    var resolves = 0;
    final url = await proxy.urlFor('purer115://expired', () async {
      resolves++;
      // the first link has expired by the time the player asks for bytes
      return CloudPlaybackSource('${cdn.base}/${resolves == 1 ? 'stale.mp4' : 'file.mp4'}', headers: {'User-Agent': 'ua'});
    });
    final response = await get(url, range: 'bytes=0-9');
    final body = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    expect(resolves, 2);
    expect(response.statusCode, 206);
    expect(body, List<int>.generate(10, (i) => i));
    // the stale answer was dropped and the request retried against the new link
    expect(cdn.requests.map((r) => r['path']), ['/stale.mp4', '/file.mp4']);
  });

  test('a prefetch is shared with the player\'s first request', () async {
    var resolves = 0;
    final url = await proxy.urlFor('purer115://prefetch', () async {
      resolves++;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      return CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'});
    });
    // the page starts the resolve before the player asks for bytes
    proxy.prefetch('purer115://prefetch');
    final response = await get(url, range: 'bytes=0-9');
    await response.drain<void>();
    expect(response.statusCode, 206);
    // the player's request joined the prefetch instead of resolving again
    expect(resolves, 1);
  });

  test('a prefetch that fails is retried when the player asks', () async {
    var resolves = 0;
    final url = await proxy.urlFor('purer115://prefetch-fail', () async {
      resolves++;
      if (resolves == 1) throw const CloudException('登录失效', statusCode: 401);
      return CloudPlaybackSource('${cdn.base}/file.mp4', headers: {'User-Agent': 'ua'});
    });
    proxy.prefetch('purer115://prefetch-fail');
    // let the failing prefetch settle before the player asks
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final response = await get(url);
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(resolves, 2);
    expect(proxy.lastResolveError('purer115://prefetch-fail'), isNull);
  });

  test('an initial link is used instead of resolving again', () async {
    var resolves = 0;
    final url = await proxy.urlFor(
      'purer115://seeded',
      () async {
        resolves++;
        return CloudPlaybackSource('${cdn.base}/stale.mp4');
      },
      initial: CloudPlaybackSource('${cdn.base}/file.mp4'),
    );
    final response = await get(url);
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(resolves, 0);
  });
}
