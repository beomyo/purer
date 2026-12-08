import 'dart:async';
import 'dart:io';

import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/media/cloud_client.dart';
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
// The direct link is resolved here, not handed in already resolved: it is only
// valid for a short while, and a video played for longer than that keeps asking
// for more of it (seeks, reconnects). The link is therefore cached for a couple
// of minutes and re-resolved when the provider rejects it, so a long video does
// not die halfway through.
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

  // How long a resolved direct link is trusted. A player opening a file sends a
  // burst of requests (a HEAD for the size, then Range requests while it
  // buffers and seeks); resolving per request would ask the provider's API for
  // every chunk. The link can still expire mid-playback, so it is only reused
  // for a few minutes and dropped as soon as the provider refuses it.
  static const _linkTtl = Duration(minutes: 2);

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

  // URL to hand to the player for the video identified by `key` (its storage
  // URL). `resolve` asks the provider for a current direct link and the headers
  // it needs; it is called again whenever the cached link has gone stale or the
  // provider rejects it.
  //
  // `initial` seeds the cache with a link the caller already resolved (a caller
  // that wants to fail early can still pass one); when it is omitted the link
  // is resolved lazily, the moment the player first requests the stream.
  //
  // The port is opened lazily, so a WebDAV-only setup never starts a server.
  // The token itself is a short opaque id: the storage URL contains slashes and
  // percent-escapes, which would become extra path segments of the local URL.
  Future<String> urlFor(String key, Future<CloudPlaybackSource> Function() resolve, {CloudPlaybackSource? initial}) async {
    final server = await (_starting ??= _start());
    final token = _tokens[key] ??= '${_nextId++}';
    final target = _ProxyTarget(resolve);
    if (initial != null) target.seed(initial);
    _targets[token] = target;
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
      // body; both are the same target, so the provider's link is resolved (or
      // taken from the short cache) inside `_open`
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
      purerLog.warn(PurerLogCategory.video, '视频代理请求失败 ${PurerLog.redactUrl(target.lastUrl ?? request.uri.path)} error=$error');
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } catch (_) {
        // the client is already gone
      }
    }
  }

  // Opens the remote file with a link that is still valid. A provider that
  // rejects the cached link (an expired 115/UC session, a link that timed out
  // during a long video) gets one more chance with a freshly resolved one, so
  // the player's seek or reconnect continues instead of failing the video.
  Future<http.StreamedResponse> _open(_ProxyTarget target, {String? range, bool head = false}) async {
    final response = await _send(await target.link(_linkTtl), range: range, head: head);
    if (!const {401, 403, 410}.contains(response.statusCode)) return response;
    unawaited(response.stream.drain<void>().catchError((Object _) {}));
    return _send(await target.link(_linkTtl, force: true), range: range, head: head);
  }

  // Opens the remote file, following the provider's redirect by hand so the
  // request headers stay on every hop. A `Range` request is forwarded as is.
  Future<http.StreamedResponse> _send(CloudPlaybackSource source, {String? range, bool head = false}) async {
    var uri = Uri.parse(source.url);
    // `dart:io` replaces a `User-Agent` set on the request with its own, so the
    // one the link was issued for is set on the connection instead (a
    // pre-request hook); this is what the provider's CDN validates
    final headers = Map<String, String>.from(source.headers);
    if (range != null) headers[HttpHeaders.rangeHeader] = range;
    for (var hop = 0; hop < 5; hop++) {
      final request = head ? http.Request('HEAD', uri) : http.Request('GET', uri);
      request.headers.addAll(headers);
      _pendingUserAgent = source.headers['User-Agent'];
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

  // Starts resolving this video's link in the background, so the player's
  // first byte does not wait for the provider's paced API calls. A no-op when
  // the link is already resolved or being resolved, or (WebDAV) when the URL
  // needs no resolution.
  void prefetch(String key, {bool needed = true}) {
    if (!needed) return;
    _targets[_tokens[key]]?.prefetch();
  }

  // Why resolving this video's link last failed, or null. The page has no link
  // to resolve itself any more (the proxy does it lazily), so this is what lets
  // a player error report the provider's real reason instead of a bare
  // "failed to open".
  String? lastResolveError(String key) {
    final token = _tokens[key];
    if (token == null) return null;
    return _targets[token]?.lastError;
  }

  // The service was removed: its videos must not keep answering through the
  // local port from a resolver that can no longer reach it.
  void forgetServer(String serverId) {
    _tokens.removeWhere((key, token) {
      final server = cloudRegistry.serverForUrl(key);
      final drop = server?.id == serverId;
      if (drop) _targets.remove(token);
      return drop;
    });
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

// One video's token: holds the resolver and the direct link it produced. The
// link is reused for `_linkTtl` so a burst of Range requests asks the provider
// once, and re-resolved on demand when it has expired.
class _ProxyTarget {
  final Future<CloudPlaybackSource> Function() resolve;
  CloudPlaybackSource? _link;
  DateTime? _resolvedAt;
  Future<CloudPlaybackSource>? _resolving;
  // the last resolve failure, for the page's error text
  String? lastError;

  new(this.resolve);

  // the last resolved URL, for the failure log
  String? get lastUrl => _link?.url;

  void seed(CloudPlaybackSource source) {
    _link = source;
    _resolvedAt = DateTime.now();
  }

  // Starts resolving now, so the link is ready by the time the player first
  // asks for bytes. Called when the page opens; a failure is kept in
  // `lastError` and shown if the player then fails, so it is not lost.
  void prefetch() {
    if (_link != null && _resolvedAt != null) return;
    // Nobody awaits this one, so its failure must not surface as an unhandled
    // error: it is kept in `lastError` (for the page's error text) and the next
    // `link()` call starts a fresh resolve.
    _resolving ??= _resolveNow();
    _resolving?.ignore();
  }

  Future<CloudPlaybackSource> link(Duration ttl, {bool force = false}) {
    final cached = _link;
    final resolvedAt = _resolvedAt;
    if (!force && cached != null && resolvedAt != null && DateTime.now().difference(resolvedAt) < ttl) {
      return Future.value(cached);
    }
    if (force) {
      // The provider rejected the link: whatever resolve is in flight was
      // started from the same stale state, so joining it would hand back a link
      // that was just refused. Wait for it (it may be the one that failed), then
      // resolve again. A prefetch that merely *failed* must not block this: it
      // only leaves `_resolving` null, and the next line starts a fresh one.
      final running = _resolving;
      if (running == null) return _resolving = _resolveNow();
      return running.then((_) => _resolving = _resolveNow(), onError: (_) => _resolving = _resolveNow());
    }
    // one resolve at a time: when a link expires the player may already have
    // several requests in flight, and each of them would ask the provider.
    // A prefetch already in flight is shared.
    return _resolving ??= _resolveNow();
  }

  Future<CloudPlaybackSource> _resolveNow() async {
    try {
      final source = await resolve();
      _link = source;
      _resolvedAt = DateTime.now();
      lastError = null;
      return source;
    } catch (error) {
      // the page shows this under the player's error, so it keeps the
      // provider's own wording ("登录失效" etc.) instead of a generic failure
      lastError = cloudErrorText(error);
      rethrow;
    } finally {
      _resolving = null;
    }
  }
}

// one proxy for the whole app: a page and its prefetch share the port
final cloudStreamProxy = CloudStreamProxy();
