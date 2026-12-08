import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_traffic.dart';
import 'package:purer/services/media/pan115_crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

// Native 115 backend.
//
// The app used to reach 115 through OpenList's WebDAV; this talks to 115's own
// web API instead, so browsing, thumbnails and playback work without a middle
// layer. It is a Dart port of the driver OpenList uses (`drivers/115` plus the
// `115driver` SDK), including the request rate limit that driver configures
// (`limit_rate: 2`, at most two API calls per second with a burst of one): 115
// blocks accounts whose API traffic gets too bursty, so this client keeps the
// same budget and never fires a folder's calls in parallel.
//
// Only what the app needs is implemented: listing, direct links (through 115's
// obfuscated download API), delete and move/rename. No upload: the optional
// shared thumbnail cache is a WebDAV feature (see `CloudMediaCache`), so a 115
// account is browse-only.
class Pan115Client implements CloudClient {
  // the account "root" every URL below this service is relative to
  static const String _rootId = '0';
  // fallback browser version. The reference client asks `appversion.115.com`
  // for the current 115Browser version on startup and falls back to a pinned
  // one; a stale version in the UA is one of the things 115 answers with a
  // download error, so the live value is used when it can be read.
  static const String fallbackVersion = '35.6.0.3';
  static const String apiAppVersion = 'https://appversion.115.com/1/web/1.0/api/chrome';
  // resolved once per process (like the reference's `sync.Once`)
  static String? _resolvedVersion;
  static Future<void>? _resolvingVersion;

  // the UA used for every 115 API call and handed to the CDN
  static String get userAgent => 'Mozilla/5.0 115Browser/${_resolvedVersion ?? fallbackVersion}';

  static const String apiWeb = 'https://webapi.115.com';
  static const String apiPro = 'https://proapi.115.com';
  // the passport/guide host, used only by the session probe
  static const String apiGuide = 'https://my.115.com';

  // same budget as OpenList's `drivers/115`: [limit] requests per second
  static const double _limitRatePerSecond = 2;
  // Process-wide pacing per account, because the budget is per account and not
  // per client instance. A plain "last slot" timestamp plus a lock is enough:
  // chaining futures (`previous.then`) instead made every request extend a
  // chain that only ever grew.
  static final Map<String, DateTime> _nextAllowed = {};
  static final Map<String, Future<void>> _tail = {};

  // a resolved direct link is reused briefly; 115's links are short lived, and
  // asking again for the same file is exactly what its WAF reacts to
  static const Duration _linkLifetime = Duration(minutes: 3);
  final Map<String, _ResolvedLink> _links = {};

  final CloudServer server;
  // kept separately: `dart:io` only sends a Cookie header it manages itself
  // (`HttpClient.addCookie`); one set through the request headers is dropped
  late final HttpClient _ioClient;
  late final http.Client _client;
  // the cookie can be rotated by the server; the registry persists the new one
  late String _cookie;
  // called whenever the provider rotates the session cookie, so the registry
  // can store the newest value
  final void Function(String cookie)? onCookie;
  // the API hosts, injectable so the tests can point the client at a local
  // fake and so a blocked host can be swapped without a rebuild
  final String _web;
  final String _pro;
  final String _guide;
  final String _versionUrl;

  // identity (file id, pick code, is folder) of listed entries, so playback,
  // delete and move do not have to look a file up again
  final Map<String, _Entry> _entries = {};
  // folder path (relative to the account root) -> category id
  final Map<String, String> _cids = {};

  Future<void>? _login;

  new(this.server, {this.onCookie, String? apiWeb, String? apiPro, String? apiGuide, String? apiVersion})
    : _cookie = server.cookie,
      _web = apiWeb ?? Pan115Client.apiWeb,
      _pro = apiPro ?? Pan115Client.apiPro,
      _guide = apiGuide ?? Pan115Client.apiGuide,
      _versionUrl = apiVersion ?? Pan115Client.apiAppVersion {
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 8);
    if (server.ignoreTlsErrors) {
      httpClient.badCertificateCallback = ((cert, host, port) => true);
    }
    _ioClient = httpClient;
    _client = IOClient(httpClient);
  }

  @override
  void close() => _client.close();

  // a direct link is tied to the path it was resolved for: a move or rename
  // makes it stale, and so does deleting the file
  @override
  void invalidatePlaybackLink(String url) {
    _links.remove(url);
  }

  @override
  void invalidate(String url) {
    final folder = url.endsWith('/') ? url : '$url/';
    _links.removeWhere((key, _) => key == url || key.startsWith(folder));
    _entries.removeWhere((key, _) => key == url || key.startsWith(folder));
    final path = _pathOf(url);
    _cids.removeWhere((key, _) => key == path || key.startsWith(path.endsWith('/') ? path : '$path/'));
  }

  @override
  Map<String, String> get requestHeaders => const {};

  // ---- pacing ----

  // every API call goes through this: the next one is released a fixed step
  // after the previous, so a folder listing that pages ten times does not turn
  // into a burst
  Future<void> _waitLimit() async {
    final key = server.id;
    final previous = _tail[key];
    final completer = Completer<void>();
    // the last caller releases the next one: one request at a time per account,
    // with the fixed step measured from when this slot actually started
    final slot = completer.future;
    _tail[key] = slot;
    try {
      if (previous != null) await previous;
      final allowed = _nextAllowed[key];
      if (allowed != null) {
        final wait = allowed.difference(DateTime.now());
        if (wait > Duration.zero) await Future<void>.delayed(wait);
      }
      _nextAllowed[key] = DateTime.now().add(Duration(microseconds: (1000000 / _limitRatePerSecond).round()));
    } finally {
      if (identical(_tail[key], slot)) _tail.remove(key)?.ignore();
      if (!completer.isCompleted) completer.complete();
    }
  }

  // ---- paths ----

  String get _base => server.url.endsWith('/') ? server.url : '${server.url}/';

  // decoded path below the account root; the empty string is the root
  String _pathOf(String url) {
    if (url == server.url || url == _base) return '';
    if (!url.startsWith(_base)) throw const CloudException('该地址不属于此 115 账号', statusCode: 400);
    var path = url.substring(_base.length).split('/').map(Uri.decodeComponent).join('/');
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return path;
  }

  // a folder path becomes a URL with one percent-encoded segment per level,
  // exactly the shape the browser itself builds for a child entry
  String _urlForPath(String path) => path.isEmpty ? _base : '$_base${path.split('/').map(Uri.encodeComponent).join('/')}';

  static String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? '' : path.substring(0, slash);
  }

  static String _nameOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(slash + 1);
  }

  // Reads the current 115Browser version, once per process. A failure keeps
  // the pinned fallback: an unreachable version endpoint must not block login.
  Future<void> _ensureVersion() {
    if (_resolvedVersion != null) return Future.value();
    // one shared future for every caller: clearing it in `finally` while
    // another caller was awaiting it lost that await, and storing the fallback
    // early meant a slow real answer could never replace it
    return _resolvingVersion ??= () async {
      try {
        final response = await _client
            .get(Uri.parse(_versionUrl), headers: {'User-Agent': userAgent})
            .timeout(const Duration(seconds: 15));
        final decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final data = decoded is Map ? decoded['data'] : null;
        final win = data is Map ? data['win'] : null;
        final code = win is Map ? '${win['version_code'] ?? ''}' : '';
        if (code.isNotEmpty) {
          _resolvedVersion = code;
          purerLog.debug(PurerLogCategory.network, '115 客户端版本 $code');
          return;
        }
      } catch (error) {
        purerLog.debug(PurerLogCategory.network, '读取 115 版本失败，使用 $fallbackVersion error=$error');
      }
      _resolvedVersion = fallbackVersion;
    }().whenComplete(() => _resolvingVersion = null);
  }

  // ---- session ----

  // `dart:io` drops a Cookie header set on a request, so the session cookie
  // goes into `HttpClientRequest.cookies` (built by `_ioRequest`) on every call
  List<Cookie> get _jarCookies {
    if (_cookie.isEmpty) return const [];
    final cookies = <Cookie>[];
    for (final part in _cookie.split(';')) {
      final index = part.indexOf('=');
      if (index <= 0) continue;
      final name = part.substring(0, index).trim();
      final value = part.substring(index + 1).trim();
      if (name.isEmpty) continue;
      cookies.add(Cookie(name, value));
    }
    return cookies;
  }

  static Map<String, String> _headersOf(HttpHeaders headers) {
    final map = <String, String>{};
    headers.forEach((name, values) {
      map[name] = values.join(',');
    });
    return map;
  }

  // builds a `dart:io` request with the session cookie attached, then hands the
  // response back through the `http` style the rest of the client uses
  Future<http.StreamedResponse> _send(http.BaseRequest request) async {
    final ioRequest = await _ioClient.openUrl(request.method, request.url);
    ioRequest.followRedirects = false;
    for (final entry in request.headers.entries) {
      ioRequest.headers.set(entry.key, entry.value);
    }
    for (final cookie in _jarCookies) {
      ioRequest.cookies.add(cookie);
    }
    final body = await request.finalize().toBytes();
    ioRequest.contentLength = body.length;
    ioRequest.add(body);
    final response = await ioRequest.close();
    return http.StreamedResponse(
      response,
      response.statusCode,
      contentLength: response.contentLength >= 0 ? response.contentLength : null,
      request: request,
      // `HttpHeaders` has no map view; fold it into a plain map for `http`
      headers: _headersOf(response.headers),
      isRedirect: response.isRedirect,
      reasonPhrase: response.reasonPhrase,
    );
  }

  // A cheap probe of the session. `/files/index_info` carries space and device
  // info, not a login flag: the reference client validates its cookie with
  // `my.115.com/?ct=guide&ac=status` (`CookieCheck`), which answers
  // `state: true` for a valid session. The download API itself needs nothing
  // beyond the cookie, so a missing/expired cookie is reported by that call.
  Future<void> _ensureLogin() {
    return _login ??= () async {
      await _ensureVersion();
      final status = await _requestJson('GET', '$_guide/', query: {'ct': 'guide', 'ac': 'status'}, checkLogin: false);
      if (status is! Map || status['state'] != true) {
        throw const CloudException('115 登录状态无效，请重新登录', statusCode: 401);
      }
    }().catchError((Object error) {
      // a failed probe must not poison the client: a later call may succeed
      _login = null;
      throw error;
    });
  }

  // ---- transport ----

  Future<dynamic> _requestJson(String method, String url, {Map<String, String>? query, Map<String, String>? form, bool checkLogin = true, String? accept}) async {
    // the probe is itself a request: it takes its pacing slot first, then the
    // caller's own slot follows, so the very first call of a session is spaced
    // from the probe like any other pair
    if (checkLogin) await _ensureLogin();
    await _waitLimit();
    final transfer = cloudTraffic.begin('115', PurerLog.redactUrl(url));
    try {
      final uri = Uri.parse(url).replace(queryParameters: {...Uri.parse(url).queryParameters, ...?query});
      int status;
      Uint8List bytes;
      if (method == 'GET') {
        final response = await _send(http.Request('GET', uri)..headers.addAll({'User-Agent': userAgent})).timeout(const Duration(seconds: 45));
        status = response.statusCode;
        bytes = await response.stream.toBytes();
        _absorbCookies(response.statusCode, response.headers);
      } else {
        // 115's download API rejects a form body encoded with `%20` for spaces
        // (Dart's `bodyFields`), answering `state: false` with no data; the
        // reference sends `application/x-www-form-urlencoded` with `+`, so the
        // body is encoded the same way here.
        final request = http.Request('POST', uri)
          ..headers.addAll({
            'User-Agent': userAgent,
            'Content-Type': 'application/x-www-form-urlencoded',
            'Accept': ?accept,
          })
          ..body = (form ?? const {}).entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&');
        final response = await _sendFollowingRedirects(request).timeout(const Duration(seconds: 45));
        status = response.statusCode;
        bytes = response.bodyBytes;
        _absorbCookies(response.statusCode, response.headers);
      }
      return _decode(status, bytes);
    } on SocketException catch (error) {
      throw CloudException('连接失败：${error.message}');
    } on TimeoutException {
      throw const CloudException('服务器响应超时', statusCode: 408);
    } finally {
      cloudTraffic.finish(transfer);
    }
  }

  // Some 115 endpoints answer `302` to a signed CDN address that then carries
  // the real answer (the download API does this). `package:http` follows a
  // GET's redirects on its own, but a POST's redirect is not followed, so the
  // hop is done here; cookies and the UA travel with it.
  Future<http.Response> _sendFollowingRedirects(http.Request request) async {
    var current = request;
    for (var hop = 0; hop < 5; hop++) {
      final streamed = await _send(current);
      final location = streamed.headers['location'];
      final body = await streamed.stream.toBytes();
      final response = http.Response.bytes(body, streamed.statusCode, headers: streamed.headers, request: current);
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) || location == null || location.isEmpty) {
        return response;
      }
      final target = current.url.resolve(location);
      // `http.Request.headers` keeps the values set on it; the cookie was set
      // there when the original request was built
      // `http.Request.headers` normalises names differently from the map we
      // built, so the cookie is looked up case-insensitively
      final headers = <String, String>{for (final entry in current.headers.entries) entry.key.toLowerCase(): entry.value};
      if (!_isProviderHost(target.host)) headers.remove('cookie');
      // `dl302` is a download endpoint that only accepts GET; the signed URL
      // carries its authorization in the query, so the hop becomes a plain GET
      current = http.Request('GET', target)..headers.addAll(headers);
    }
    throw const CloudException('115 重定向次数过多');
  }

  static bool _isProviderHost(String host) {
    return host == '115.com' || host.endsWith('.115.com') || host == '115cdn.net' || host.endsWith('.115cdn.net');
  }

  // 115 rotates the session cookie occasionally; keeping the newest one means a
  // long session does not suddenly start answering 401
  void _absorbCookies(int status, Map<String, String> headers) {
    final values = headers['set-cookie'];
    if (values == null || values.isEmpty) return;
    final jar = <String, String>{
      for (final part in _cookie.split(';'))
        if (part.contains('=')) part.substring(0, part.indexOf('=')).trim(): part.substring(part.indexOf('=') + 1).trim(),
    };
    var changed = false;
    for (final header in values.split(RegExp(r',(?=[^;]+=)'))) {
      final first = header.split(';').first;
      final index = first.indexOf('=');
      if (index <= 0) continue;
      final name = first.substring(0, index).trim();
      final value = first.substring(index + 1).trim();
      if (name.isEmpty || value.isEmpty) continue;
      if (jar[name] != value) {
        jar[name] = value;
        changed = true;
      }
    }
    if (!changed) return;
    _cookie = jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
    onCookie?.call(_cookie);
  }

  dynamic _decode(int status, Uint8List bytes) {
    if (status == 401 || status == 403) throw CloudException('115 登录失效，请重新登录', statusCode: status);
    if (status >= 400) throw CloudException('115 请求失败', statusCode: status);
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.isEmpty) return null;
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      throw const CloudException('115 返回了无法解析的数据');
    }
    if (decoded is Map) {
      // 115's own client decides success on `state` alone: some successful
      // answers still carry a non-zero `errno` on a sub-resource, and a check
      // on both would turn a working listing into an error. `state` is a
      // boolean on most endpoints and 1/0 on a few older ones.
      final state = decoded['state'];
      final failed = state == false || state == 0 || _errnoOf(decoded) != 0 && state == null;
      if (failed) {
        final errno = _errnoOf(decoded);
        final message = '${decoded['error'] ?? decoded['msg'] ?? decoded['message'] ?? ''}';
        if (message.contains('登录') || message.contains('验证')) {
          throw CloudException('115 需要重新登录或验证账号：$message', statusCode: 401);
        }
        if (errno == 990001 || errno == 99) {
          throw const CloudException('115 登录已失效，请重新登录', statusCode: 401);
        }
        throw CloudException(message.isEmpty ? '115 返回了错误（$errno）' : message);
      }
    }
    return decoded;
  }

  static int _errnoOf(Map body) => int.tryParse('${body['errno'] ?? body['errNo'] ?? ''}') ?? 0;

  // 115's upload is a separate protocol (an encrypted init call, a signed
  // Aliyun OSS upload and a commit), which this client does not implement: the
  // shared cache cannot live on a 115 account.
  @override
  bool get canWrite => false;

  @override
  Future<void> makeDirectory(String url) async => throw const CloudException('115 暂不支持用作缩略图缓存', statusCode: 501);

  @override
  Future<void> putBytes(String url, Uint8List bytes, {String contentType = 'application/octet-stream'}) async =>
      throw const CloudException('115 暂不支持用作缩略图缓存', statusCode: 501);

  // ---- contract ----

  @override
  Future<void> testConnection() async {
    purerLog.info(PurerLogCategory.network, '测试连接 ${PurerLog.redactUrl(server.url)} (115)');
    await _ensureLogin();
    await _cidForPath('');
    purerLog.info(PurerLogCategory.network, '115 连接成功');
  }

  // ---- listing pages ----

  // How many pages one listing may walk. A server that always answers a full
  // page would otherwise be asked forever; 200 pages of 1000 entries is far
  // more than any folder the gallery can show.
  static const int _maxListPages = 200;

  // Whether a listing has another page.
  //
  // A page shorter than the requested size is the signal that the folder is
  // exhausted, and unlike `count` it is always present. The server's own total
  // is used as an early exit only when it reported a positive one: a missing
  // total used to be read as 0, which stopped the walk after the first page and
  // presented half a folder as if it were complete.
  static bool _hasMorePages({required int offset, required int limit, required int returned, required int total}) {
    if (returned < limit) return false;
    if (total > 0 && offset + returned >= total) return false;
    return offset ~/ limit + 1 < _maxListPages;
  }

  @override
  Future<List<CloudResource>> list(String url) async {
    final path = _pathOf(url);
    final cid = await _cidForPath(path);
    final resources = <CloudResource>[];
    var offset = 0;
    const limit = 1000;
    final started = DateTime.now();
    while (true) {
      final body = await _requestJson(
        'GET',
        '$_web/files',
        query: {
          'aid': '1',
          'cid': cid,
          'o': 'user_ptime',
          'asc': '1',
          'offset': '$offset',
          'show_dir': '1',
          'limit': '$limit',
          'snap': '0',
          'natsort': '0',
          'record_open_time': '1',
          'format': 'json',
          'fc_mix': '0',
        },
      );
      if (body is! Map) throw const CloudException('115 读取文件夹失败');
      final data = body['data'];
      final list = data is List ? data : const [];
      for (final raw in list) {
        if (raw is! Map) continue;
        final name = '${raw['n'] ?? ''}';
        if (name.isEmpty) continue;
        final fid = '${raw['fid'] ?? ''}';
        final isFolder = fid.isEmpty || fid == '0';
        final id = isFolder ? '${raw['cid'] ?? ''}' : fid;
        if (id.isEmpty) continue;
        final childPath = path.isEmpty ? name : '$path/$name';
        final childUrl = isFolder ? '${_urlForPath(childPath)}/' : _urlForPath(childPath);
        _entries[childUrl] = _Entry(id: id, pickCode: isFolder ? '' : '${raw['pc'] ?? ''}', isFolder: isFolder);
        if (isFolder) _cids[childPath] = id;
        resources.add(
          CloudResource(
            url: childUrl,
            name: name,
            isCollection: isFolder,
            sizeBytes: isFolder ? null : int.tryParse('${raw['s'] ?? ''}'),
            dateModifiedMillis: _modifiedOf(raw),
          ),
        );
      }
      final total = int.tryParse('${body['count'] ?? ''}') ?? 0;
      if (!_hasMorePages(offset: offset, limit: limit, returned: list.length, total: total)) break;
      offset += limit;
    }
    _cids[path] = cid;
    purerLog.info(PurerLogCategory.network, '115 LIST ${PurerLog.redactUrl(url)} count=${resources.length} ${DateTime.now().difference(started).inMilliseconds}ms');
    // folders first, then by name: the browser's own sort overrides this, but
    // a folder must never be mixed into the files
    resources.sort((a, b) {
      if (a.isCollection != b.isCollection) return a.isCollection ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return resources;
  }

  // files carry a display time (`t` = "yyyy-MM-dd HH:mm"), folders a unix
  // timestamp (both as strings)
  static int? _modifiedOf(Map raw) {
    final value = '${raw['t'] ?? ''}';
    if (value.isEmpty) return null;
    final unix = int.tryParse(value);
    if (unix != null) return unix > 0 ? unix * 1000 : null;
    final parsed = DateTime.tryParse(value);
    return parsed?.millisecondsSinceEpoch;
  }

  // category id of a folder path (the empty path is the account root)
  Future<String> _cidForPath(String path) async {
    if (path.isEmpty) {
      _cids[path] = _rootId;
      return _rootId;
    }
    final cached = _cids[path];
    if (cached != null) return cached;
    final body = await _requestJson('GET', '$_web/files/getid', query: {'path': path});
    final id = body is Map ? '${body['id'] ?? ''}' : '';
    if (id.isEmpty || id == 'null') throw const CloudException('115 路径不存在', statusCode: 404);
    _cids[path] = id;
    return id;
  }

  // ---- direct links ----

  @override
  Future<CloudPlaybackSource> playbackSource(String url) async {
    final cached = _links[url];
    if (cached != null && DateTime.now().isBefore(cached.expiresAt)) {
      return CloudPlaybackSource(cached.url, headers: cached.headers);
    }
    await _ensureLogin();
    final entry = await _entryFor(url);
    if (entry.isFolder) throw const CloudException('不能下载文件夹', statusCode: 400);
    if (entry.pickCode.isEmpty) throw const CloudException('115 未返回该文件的 pickcode', statusCode: 404);
    final payload = jsonEncode({'pickcode': entry.pickCode});
    final (encoded, key) = Pan115Crypto.encode(payload);
    final body = await _requestJson(
      'POST',
      '$_pro/app/chrome/downurl',
      query: {'t': '${DateTime.now().millisecondsSinceEpoch ~/ 1000}'},
      form: {'data': encoded},
      checkLogin: false,
      // the reference asks for a JSON answer; without it the API may answer
      // with an empty body
      accept: 'application/json',
    );
    final encodedData = body is Map ? '${body['data'] ?? ''}' : '';
    if (encodedData.isEmpty) {
      // the API's own reason matters here (an expired session, a stale client
      // version, a restricted file): without it the UI can only say "failed"
      final state = body is Map ? body['state'] : null;
      final errno = body is Map ? body['errno'] : null;
      final message = body is Map ? '${body['error'] ?? body['msg'] ?? ''}' : '';
      purerLog.warn(PurerLogCategory.network, '115 下载接口未返回数据 pickcode=${entry.pickCode} state=$state errno=$errno message=$message');
      throw CloudException(message.isEmpty ? '115 获取下载地址失败（state=$state errno=$errno）' : '115 获取下载地址失败：$message');
    }
    final decodedBytes = Pan115Crypto.decode(encodedData, key);
    final decoded = utf8.decode(decodedBytes, allowMalformed: true);
    Map<String, dynamic> info;
    try {
      final parsed = jsonDecode(decoded);
      if (parsed is! Map) throw const FormatException();
      info = parsed.cast<String, dynamic>();
    } catch (_) {
      purerLog.warn(
        PurerLogCategory.network,
        '115 下载地址解密失败 pickcode=${entry.pickCode} cipher=${encodedData.length} plain=${decodedBytes.length} head=${decodedBytes.take(8).map((b) => b.toRadixString(16)).join()}',
      );
      throw const CloudException('115 下载地址解析失败');
    }
    final raw = info[entry.id] ?? (info.isEmpty ? null : info.values.first);
    if (raw is! Map) throw const CloudException('115 下载地址解析失败');
    final size = raw['file_size'];
    final linkUrl = raw['url'] is Map ? '${(raw['url'] as Map)['url'] ?? ''}' : '';
    if (linkUrl.isEmpty || linkUrl == 'null') {
      if (size is num && size < 0) throw const CloudException('115 拒绝提供下载地址', statusCode: 403);
      throw const CloudException('115 未返回下载地址');
    }
    // The decoded answer carries the headers the CDN request needs
    // (`download_token` among them); the reference client hands them to the
    // downloader as they are. They are used first, with our UA/Referer/cookie
    // as the fallback for an answer that omits them.
    final headers = <String, String>{};
    final returned = raw['header'];
    if (returned is Map) {
      for (final item in returned.entries) {
        final value = item.value;
        if (value is String && value.isNotEmpty) headers['${item.key}'] = value;
        if (value is List) {
          final joined = value.whereType<String>().where((v) => v.isNotEmpty).join(', ');
          if (joined.isNotEmpty) headers['${item.key}'] = joined;
        }
      }
    }
    headers.putIfAbsent('User-Agent', () => userAgent);
    headers.putIfAbsent('Referer', () => 'https://115.com/');
    if (!headers.containsKey('Cookie') && _cookie.isNotEmpty) headers['Cookie'] = _cookie;
    _links[url] = _ResolvedLink(linkUrl, headers, DateTime.now().add(_linkLifetime));
    purerLog.debug(PurerLogCategory.network, '115 直链 ${PurerLog.redactUrl(url)}');
    return CloudPlaybackSource(linkUrl, headers: headers);
  }

  // identity of a file/folder URL. A listing supplies it; otherwise the parent
  // folder is listed (which also fills the entry cache for its neighbors).
  Future<_Entry> _entryFor(String url) async {
    final known = _entries[url];
    if (known != null) return known;
    final path = _pathOf(url);
    final parent = _parentOf(path);
    final name = _nameOf(path);
    final cid = await _cidForPath(parent);
    var offset = 0;
    const limit = 1000;
    while (true) {
      final body = await _requestJson(
        'GET',
        '$_web/files',
        query: {'aid': '1', 'cid': cid, 'offset': '$offset', 'show_dir': '1', 'limit': '$limit', 'format': 'json'},
      );
      final list = body is Map && body['data'] is List ? body['data'] as List : const [];
      for (final raw in list) {
        if (raw is! Map || '${raw['n'] ?? ''}' != name) continue;
        final fid = '${raw['fid'] ?? ''}';
        final isFolder = fid.isEmpty || fid == '0';
        final id = isFolder ? '${raw['cid'] ?? ''}' : fid;
        if (id.isEmpty) continue;
        final entry = _Entry(id: id, pickCode: isFolder ? '' : '${raw['pc'] ?? ''}', isFolder: isFolder);
        final childPath = parent.isEmpty ? name : '$parent/$name';
        _entries[isFolder ? '${_urlForPath(childPath)}/' : _urlForPath(childPath)] = entry;
        return entry;
      }
      final total = int.tryParse('${body is Map ? body['count'] : ''}') ?? 0;
      if (!_hasMorePages(offset: offset, limit: limit, returned: list.length, total: total)) break;
      offset += limit;
    }
    throw const CloudException('115 中找不到该文件', statusCode: 404);
  }

  // Rebuilds the path of a folder from its parent's id, for a client that was
  // rebuilt after a cookie rotation or an app restart: a remembered folder
  // path then still resolves (the parent's listing reveals the folder's own
  // name), instead of failing because the id map was in memory only.
  @override
  Future<void> primeFolder(String url) async {
    final path = _pathOf(url);
    if (path.isEmpty || _cids.containsKey(path)) return;
    final parentPath = _parentOf(path);
    final name = _nameOf(path);
    final parentCid = await _cidForPath(parentPath);
    var offset = 0;
    const limit = 1000;
    while (true) {
      final body = await _requestJson(
        'GET',
        '$_web/files',
        query: {'aid': '1', 'cid': parentCid, 'offset': '$offset', 'show_dir': '1', 'limit': '$limit', 'format': 'json'},
      );
      final list = body is Map && body['data'] is List ? body['data'] as List : const [];
      for (final raw in list) {
        if (raw is! Map || '${raw['n'] ?? ''}' != name) continue;
        final cid = '${raw['cid'] ?? ''}';
        if (cid.isNotEmpty && cid != 'null') {
          _cids[path] = cid;
          return;
        }
      }
      final total = int.tryParse('${body is Map ? body['count'] : ''}') ?? 0;
      if (!_hasMorePages(offset: offset, limit: limit, returned: list.length, total: total)) break;
      offset += limit;
    }
  }

  @override
  Future<Uint8List> getBytes(
    String url, {
    CloudAbort? abort,
    void Function(int cumulativeBytes, int? totalBytes)? onProgress,
  }) async {
    final source = await playbackSource(url);
    return downloadUrl(source.url, headers: source.headers, abort: abort, onProgress: onProgress);
  }

  // downloads an already resolved link (the shared cache fetches a stored frame
  // by its URL through this)
  @override
  Future<Uint8List> downloadUrl(
    String url, {
    Map<String, String> headers = const {},
    CloudAbort? abort,
    void Function(int cumulativeBytes, int? totalBytes)? onProgress,
  }) async {
    final source = CloudPlaybackSource(url, headers: headers);
    final transfer = cloudTraffic.begin('GET', PurerLog.redactUrl(url));
    try {
      final response = await _followRedirects(source);
      if (response.statusCode >= 400) {
        unawaited(response.stream.drain<void>().catchError((Object _) {}));
        throw CloudException('115 下载失败', statusCode: response.statusCode);
      }
      final builder = BytesBuilder(copy: false);
      final total = response.contentLength;
      await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
        if (abort?.aborted ?? false) throw const CloudAbortException();
        builder.add(chunk);
        cloudTraffic.addBytes(transfer, chunk.length);
        onProgress?.call(builder.length, total);
      }
      return builder.takeBytes();
    } on TimeoutException {
      throw const CloudException('服务器响应超时', statusCode: 408);
    } on SocketException catch (error) {
      throw CloudException('连接失败：${error.message}');
    } finally {
      cloudTraffic.finish(transfer);
    }
  }

  // The link 115 hands out is a redirect to its CDN. The `http` client follows
  // a GET's redirects without our Cookie/Referer headers (the CDN does not
  // need the account cookie, but it does want the same user agent), so the
  // hop is followed here with the headers carried over, like the reference
  // client's own HTTP stack does.
  Future<http.StreamedResponse> _followRedirects(CloudPlaybackSource source) async {
    var uri = Uri.parse(source.url);
    final headers = Map<String, String>.from(source.headers);
    for (var hop = 0; hop < 5; hop++) {
      // follow the hop explicitly, carrying the headers: `package:http`'s own
      // follow-up request does not keep them, and the CDN link needs them
      final request = http.Request('GET', uri)..headers.addAll(headers);
      final response = await _client.send(request).timeout(const Duration(seconds: 120));
      final location = response.headers['location'];
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) || location == null || location.isEmpty) {
        return response;
      }
      unawaited(response.stream.drain<void>().catchError((Object _) {}));
      uri = uri.resolve(location);
    }
    throw const CloudException('115 下载地址重定向次数过多');
  }

  @override
  Future<void> delete(String url) async {
    final entry = await _entryFor(url);
    final body = await _requestJson('POST', '$_web/rb/delete', form: {'fid[0]': entry.id});
    _checkState(body, '删除失败');
    invalidate(url);
    purerLog.info(PurerLogCategory.network, '115 DELETE ${PurerLog.redactUrl(url)}');
  }

  // Moves (or renames) a file or a whole folder. 115 moves server-side with the
  // entry id, so a folder and its thumbnail mirror can never fall out of sync
  // by downloading anything.
  //
  // 115 has neither an overwrite flag nor a "destination exists" answer: on a
  // name collision it quietly renames the moved entry to `name(1)`, and the
  // caller (which only ever sees the URL it asked for) would read that as a
  // successful move. WebDAV and UC report 412 instead, so the destination is
  // checked here before anything is touched and the same answer is produced.
  @override
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false}) => moveMany([(fromUrl, toUrl)], overwrite: overwrite);

  // Moves several entries, checking each destination folder with ONE listing.
  //
  // The check itself cannot be skipped: 115 renames a colliding move to
  // `name(1)` without saying so, so the caller has to be told 412 instead. But
  // the shared cache renames a whole folder's mirror file by file, and listing
  // the destination for each of them is what made a rename of a few hundred
  // cached frames take minutes. The listing is therefore taken once per
  // destination folder and reused; the entries moved into it are added as they
  // go, so a second file colliding with a just-moved one is still caught.
  @override
  Future<void> moveMany(List<(String, String)> moves, {bool overwrite = false}) async {
    // destination folders (their ids) and the names already in them
    final folders = <String, _DestinationListing>{};
    for (final (fromUrl, toUrl) in moves) {
      final fromPath = _pathOf(fromUrl);
      final toPath = _pathOf(toUrl);
      if (fromPath == toPath) continue;
      final fromName = _nameOf(fromPath);
      final toName = _nameOf(toPath);
      final sameFolder = _parentOf(fromPath) == _parentOf(toPath);
      final entry = await _entryFor(fromUrl);

      // the destination folder is resolved first: a path that does not exist
      // must fail without having renamed the source already
      final targetCid = sameFolder ? null : await _cidForPath(_parentOf(toPath));

      final destination = folders[_parentOf(toPath)] ??= await _listDestination(_parentOf(toPath));
      final conflicting = destination.find(toName, entry.id);
      if (conflicting != null) {
        if (!overwrite) throw const CloudException('目标位置已存在同名文件', statusCode: 412);
        // 115 has no overwrite option on move, so the existing entry has to go
        // before the move. Its delete endpoint is the recycle bin one
        // (`/rb/…`, the call `delete` uses), so an entry removed for an
        // overwrite that then fails at a later step is still recoverable.
        await _retryWhilePending(() async {
          final body = await _requestJson('POST', '$_web/rb/delete', form: {'fid[0]': conflicting});
          _checkState(body, '删除失败');
        });
        destination.remove(toName);
        invalidate(_urlForPath(toPath));
      }

      // The rename goes before the move: a rename failure then still leaves the
      // entry where the caller's tree expects it. The other order left a failed
      // rename at the new path under the old name, and nothing could put it
      // back.
      final renamed = fromName != toName;
      if (renamed) {
        await _retryWhilePending(() async {
          final body = await _requestJson(
            'POST',
            '$_web/files/batch_rename',
            form: {'fid': entry.id, 'file_name': toName, 'files_new_name[${entry.id}]': toName},
          );
          _checkState(body, '重命名失败');
        });
      }
      if (targetCid != null) {
        // the source leaves its old folder either way
        folders.remove(_parentOf(fromPath));
        try {
          await _retryWhilePending(() async {
            final body = await _requestJson('POST', '$_web/files/move', form: {'pid': targetCid, 'fid[0]': entry.id});
            _checkState(body, '移动失败');
          });
        } catch (error) {
          // the rename already went through, so undo it: the source is then
          // exactly where and as it was. The failure is still reported, because
          // a move that did not happen must never come back as success.
          if (renamed) await _restoreName(entry.id, fromName);
          invalidate(fromUrl);
          rethrow;
        }
      }
      // a same-folder rename frees the old name for a later entry in the batch
      if (renamed && sameFolder) destination.remove(fromName);
      destination.add(toName, entry.id);

      // the moved subtree now answers at the new path
      final movedPrefix = toUrl.endsWith('/') ? toUrl.substring(0, toUrl.length - 1) : toUrl;
      invalidate(fromUrl);
      _entries[movedPrefix] = entry;
      if (entry.isFolder) _cids[toPath] = entry.id;
      purerLog.info(PurerLogCategory.network, '115 MOVE ${PurerLog.redactUrl(fromUrl)} -> ${PurerLog.redactUrl(toUrl)}');
    }
  }

  // Every entry of a destination folder, by name. This is the check 115 does
  // not offer, built from the same listing `list` uses. An unreadable folder
  // answers empty, and the move call itself reports the real failure.
  Future<_DestinationListing> _listDestination(String path) async {
    final listing = _DestinationListing();
    try {
      final parentCid = await _cidForPath(path);
      var offset = 0;
      const limit = 1000;
      while (true) {
        final body = await _requestJson(
          'GET',
          '$_web/files',
          query: {'aid': '1', 'cid': parentCid, 'offset': '$offset', 'show_dir': '1', 'limit': '$limit', 'format': 'json'},
        );
        final list = body is Map && body['data'] is List ? body['data'] as List : const [];
        for (final raw in list) {
          if (raw is! Map) continue;
          final name = '${raw['n'] ?? ''}';
          final fid = '${raw['fid'] ?? ''}';
          final isFolder = fid.isEmpty || fid == '0';
          final id = isFolder ? '${raw['cid'] ?? ''}' : fid;
          if (name.isEmpty || id.isEmpty) continue;
          listing.add(name, id);
        }
        final total = int.tryParse('${body is Map ? body['count'] : ''}') ?? 0;
        if (!_hasMorePages(offset: offset, limit: limit, returned: list.length, total: total)) break;
        offset += limit;
      }
    } catch (error) {
      purerLog.debug(PurerLogCategory.network, '115 读取目标目录失败 ${PurerLog.redactUrl(path)} error=$error');
    }
    return listing;
  }

  // Best effort undo of the rename that preceded a failed move. A failure here
  // is only logged: the move error is the real reason the user has to be told.
  Future<void> _restoreName(String id, String name) async {
    try {
      await _retryWhilePending(() async {
        final body = await _requestJson(
          'POST',
          '$_web/files/batch_rename',
          form: {'fid': id, 'file_name': name, 'files_new_name[$id]': name},
        );
        _checkState(body, '恢复文件名失败');
      });
    } catch (error) {
      purerLog.debug(PurerLogCategory.network, '115 恢复文件名失败 id=$id error=$error');
    }
  }

  // 115 runs file operations asynchronously and answers errno 990009 while one
  // on the same directory is still finishing; a delete right after a move used
  // to fail with exactly that
  static final RegExp _operationPending = RegExp(r'990009|操作尚未执行完成');

  Future<void> _retryWhilePending(Future<void> Function() action) async {
    Object? last;
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await action();
        return;
      } catch (error) {
        last = error;
        if (!_operationPending.hasMatch('$error')) rethrow;
        await Future<void>.delayed(Duration(milliseconds: (attempt + 1) * 300));
      }
    }
    throw last ?? const CloudException('115 操作失败');
  }

  void _checkState(dynamic body, String failure) {
    if (body is Map && body['state'] == false) {
      final message = '${body['error'] ?? body['msg'] ?? ''}';
      throw CloudException(message.isEmpty ? failure : message);
    }
  }
}

// names of a destination folder, for the collision check `moveMany` performs
class _DestinationListing {
  final Map<String, String> _ids = {};

  void add(String name, String id) => _ids[name] = id;

  void remove(String name) => _ids.remove(name);

  // the id of the entry under `name`, unless it is the source itself
  String? find(String name, String sourceId) {
    final id = _ids[name];
    if (id == null || id == sourceId) return null;
    return id;
  }
}

class _Entry {
  final String id;
  final String pickCode;
  final bool isFolder;

  const new({required this.id, required this.pickCode, required this.isFolder});
}

class _ResolvedLink {
  final String url;
  final Map<String, String> headers;
  final DateTime expiresAt;

  const new(this.url, this.headers, this.expiresAt);
}
