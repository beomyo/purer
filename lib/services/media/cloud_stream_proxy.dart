import 'dart:async';
import 'dart:io';

import 'package:purer/services/log/purer_log.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

// A tiny HTTP server on the loopback interface that streams one remote file at
// a time, adding the headers that file's provider requires.
//
// Why it exists: 115 and UC hand out CDN links that only answer with the exact
// `User-Agent`, `Referer` and cookie the request that issued them used. The mpv
// backend takes plain HTTP headers (`http-header-fields`), but a `User-Agent`
// there is not reliably the one on the wire, and a player that follows a
// redirect itself may drop the rest. Pointing the player at
// `http://127.0.0.1:<port>/<token>` makes the app the only client: this server
// resolves the real link, follows its redirect, and forwards `Range` (so seeking
// and the player's own caching keep working) while adding every header.
//
// It is deliberately minimal: one remote file per token, no uploads, no
// directory access, and it binds to the loopback address only, so nothing
// outside the device can reach it.
class CloudStreamProxy {
  HttpServer? _server;
  Future<HttpServer>? _starting;
  final Map<String, _ProxyTarget> _targets = {};
  // storage URL -> token, so the same video keeps one entry
  final Map<String, String> _tokens = {};
  // the client used to reach the provider's CDN (redirects followed by hand)
  late final http.Client _client;
  int _nextId = 1;

  new() {
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 8);
    // `HttpClientRequest.headers` cannot carry a `User-Agent` (dart:io always
    // writes its own); the connection level setting is the only place it is
    // honoured, so each request's provider UA is applied here
    httpClient.userAgent = null;
    _client = _UaPreservingClient(httpClient, () => _pendingUserAgent);
  }

  // the UA of the request being sent (see `_open`)
  String? _pendingUserAgent;

  // URL to hand to the player for `source`. The port is opened lazily, so a
  // WebDAV-only setup never starts a server.
  //
  // `key` identifies the video (its storage URL): the same video opened again
  // reuses its token, so a re-open or a retry does not leak entries. The token
  // itself is a short opaque id: the storage URL contains slashes and
  // percent-escapes, which would become extra path segments of the local URL.
  Future<String> urlFor(String sourceUrl, Map<String, String> headers, {String? key}) async {
    final server = await (_starting ??= _start());
    String token;
    if (key != null) {
      token = _tokens[key] ??= '${_nextId++}';
    } else {
      token = '${_nextId++}';
    }
    _targets[token] = _ProxyTarget(sourceUrl, headers);
    // keep a handful of past URLs alive for a re-open of the same video
    while (_targets.length > 8) {
      final dropped = _targets.keys.first;
      _targets.remove(dropped);
      _tokens.removeWhere((_, value) => value == dropped);
    }
    return 'http://127.0.0.1:${server.port}/$token';
  }

  Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle);
    purerLog.debug(PurerLogCategory.video, '视频本地代理已启动 ${server.port}');
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final token = request.uri.pathSegments.isEmpty ? '' : request.uri.pathSegments.first;
    final target = _targets[token];
    if (target == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    try {
      // the player may probe the size with a HEAD first, then range over the
      // body; both are the same target, so the provider's link is resolved on
      // every request instead of being cached (it may have expired)
      final response = await _open(target, range: range, head: request.method == 'HEAD');
      request.response.statusCode = response.statusCode;
      // copy the headers a player needs (length, ranges, type); the rest of the
      // provider's answer (cookies, security policy) is not useful locally
      for (final name in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.lastModifiedHeader,
        HttpHeaders.etagHeader,
      ]) {
        final value = response.headers[name];
        if (value != null) request.response.headers.set(name, value);
      }
      if (request.method == 'HEAD') {
        await request.response.close();
        unawaited(response.stream.drain<void>().catchError((Object _) {}));
        return;
      }
      // a large file arrives in many chunks; a client that cancels (the player
      // seeks or closes) must also stop the remote transfer
      try {
        await response.stream.pipe(request.response);
      } catch (_) {
        // the player hung up mid-stream: nothing to report
      }
    } catch (error) {
      purerLog.warn(PurerLogCategory.video, '视频代理请求失败 ${PurerLog.redactUrl(target.url)} error=$error');
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } catch (_) {
        // the client is already gone
      }
    }
  }

  // Opens the remote file, following the provider's redirect by hand so the
  // request headers stay on every hop. A `Range` request is forwarded as is.
  Future<http.StreamedResponse> _open(_ProxyTarget target, {String? range, bool head = false}) async {
    var uri = Uri.parse(target.url);
    // `dart:io` replaces a `User-Agent` set on the request with its own, so the
    // one the link was issued for is set on the connection instead (a
    // pre-request hook); this is what the provider's CDN validates
    final headers = Map<String, String>.from(target.headers);
    if (range != null) headers[HttpHeaders.rangeHeader] = range;
    for (var hop = 0; hop < 5; hop++) {
      final request = head ? http.Request('HEAD', uri) : http.Request('GET', uri);
      request.headers.addAll(headers);
      _pendingUserAgent = target.headers['User-Agent'];
      final response = await _client.send(request).timeout(const Duration(seconds: 60));
      final location = response.headers['location'];
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) || location == null || location.isEmpty) {
        return response;
      }
      unawaited(response.stream.drain<void>().catchError((Object _) {}));
      uri = uri.resolve(location);
    }
    throw const HttpException('too many redirects');
  }

  Future<void> dispose() async {
    _targets.clear();
    _tokens.clear();
    _client.close();
    await _server?.close(force: true);
    _server = null;
    _starting = null;
  }
}

// `IOClient` sends through `HttpClient.openUrl`, so a per-request UA has to be
// applied to the connection: this client sets it right before the request is
// written, and clears the header map's (ignored) copy.
class _UaPreservingClient extends IOClient {
  final HttpClient _inner;
  final String? Function() userAgentOf;

  new(this._inner, this.userAgentOf) : super(_inner);

  @override
  Future<IOStreamedResponse> send(http.BaseRequest request) async {
    request.headers.remove('User-Agent');
    _inner.userAgent = userAgentOf();
    return super.send(request);
  }
}

class _ProxyTarget {
  final String url;
  final Map<String, String> headers;

  const new(this.url, this.headers);
}

// one proxy for the whole app: a page and its prefetch share the port
final cloudStreamProxy = CloudStreamProxy();
