import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_traffic.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

// Native UC backend.
//
// Ported from OpenList's `drivers/quark_uc` driver (the UC half of it): the
// app used to reach UC through OpenList's WebDAV, this talks to UC's
// `pc-api.uc.cn` cloud drive directly. Only what the browser needs is
// implemented (listing, direct links, delete, move/rename and folder creation);
// uploads are not, because the shared thumbnail cache is a WebDAV feature.
//
// Unlike 115, UC answers direct links from its download API as a plain URL, and
// the CDN request only needs the account cookie plus the browser-like Referer
// and User-Agent that the driver sends.
class UcClient implements CloudClient {
  static const String apiBase = 'https://pc-api.uc.cn/1/clouddrive';
  static const String referer = 'https://drive.uc.cn';
  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';

  // UC "personal" (pr) parameter its web client always sends
  static const String _pr = 'UCBrowser';

  // a resolved direct link is reused for a short while: the download API is
  // rate limited, and a tile/preview burst must not ask once per file
  static const Duration _linkLifetime = Duration(minutes: 10);
  static const Duration _requestTimeout = Duration(seconds: 45);

  final CloudServer server;
  late final http.Client _client;
  late String _cookie;
  // called whenever the provider rotates the session cookie, so the registry
  // can store the newest value
  final void Function(String cookie)? onCookie;

  // identity (fid) of listed entries
  final Map<String, _UcEntry> _entries = {};
  // folder path below the account root -> fid
  final Map<String, String> _fids = {};
  final Map<String, _UcLink> _links = {};
  // the API host, injectable so the tests can point the client at a local fake
  final String _endpoint;

  new(this.server, {this.onCookie, String? endpoint})
    : _cookie = server.cookie,
      _endpoint = endpoint ?? UcClient.apiBase {
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 8);
    if (server.ignoreTlsErrors) {
      httpClient.badCertificateCallback = ((cert, host, port) => true);
    }
    _client = IOClient(httpClient);
  }

  @override
  void close() => _client.close();

  @override
  void invalidate(String url) {
    final folder = url.endsWith('/') ? url : '$url/';
    _links.removeWhere((key, _) => key == url || key.startsWith(folder));
    _entries.removeWhere((key, _) => key == url || key.startsWith(folder));
    final path = _pathOf(url);
    _fids.removeWhere((key, _) => key == path || key.startsWith('$path/'));
  }

  // the CDN answers without our own headers, so consumers get the resolved
  // source instead; this is only used by callers that fetch the file themselves
  @override
  Map<String, String> get requestHeaders => const {};

  // ---- paths ----

  String get _base => server.url.endsWith('/') ? server.url : '${server.url}/';

  String _pathOf(String url) {
    if (url == server.url || url == _base) return '';
    if (!url.startsWith(_base)) throw const CloudException('该地址不属于此 UC 账号', statusCode: 400);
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

  // ---- transport ----

  // URI of one API call, including the query parameters every UC request needs
  Uri _apiUri(String pathname, [Map<String, String>? query]) {
    final uri = Uri.parse('$_endpoint$pathname');
    return uri.replace(
      queryParameters: {
        ...uri.queryParameters,
        'pr': _pr,
        'fr': 'pc',
        ...?query,
      },
    );
  }

  Future<dynamic> _request(String pathname, {String method = 'GET', Map<String, String>? query, Object? body}) async {
    final transfer = cloudTraffic.begin('UC', PurerLog.redactUrl('$_endpoint$pathname'));
    try {
      final uri = _apiUri(pathname, query);
      final headers = {
        'Cookie': _cookie,
        'Accept': 'application/json, text/plain, */*',
        'Referer': referer,
        'User-Agent': userAgent,
      };
      int status;
      Uint8List bytes;
      if (method == 'GET') {
        final response = await _client.get(uri, headers: headers).timeout(_requestTimeout);
        status = response.statusCode;
        bytes = response.bodyBytes;
        _absorbCookies(response.headers);
      } else {
        final request = http.Request(method, uri)
          ..headers.addAll({...headers, 'Content-Type': 'application/json;charset=UTF-8'})
          ..body = jsonEncode(body ?? const {});
        final response = await _client.send(request).timeout(_requestTimeout);
        status = response.statusCode;
        bytes = await response.stream.toBytes();
        _absorbCookies(response.headers);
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

  // UC rotates `__puus` on almost every answer; keeping the newest value is
  // what keeps a long session from answering 401
  void _absorbCookies(Map<String, String> headers) {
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
    if (status == 401 || status == 403) throw CloudException('UC 登录失效，请重新登录', statusCode: status);
    if (status >= 400) throw CloudException('UC 请求失败', statusCode: status);
    final text = utf8.decode(bytes, allowMalformed: true);
    dynamic decoded;
    try {
      decoded = text.isEmpty ? null : jsonDecode(text);
    } catch (_) {
      throw const CloudException('UC 返回了无法解析的数据');
    }
    if (decoded is Map) {
      final code = int.tryParse('${decoded['code'] ?? 0}') ?? 0;
      if (code != 0) {
        final message = '${decoded['message'] ?? ''}';
        if (message.contains('登录') || message.contains('token')) {
          throw CloudException('UC 需要重新登录：$message', statusCode: 401);
        }
        throw CloudException(message.isEmpty ? 'UC 返回了错误（$code）' : message);
      }
    }
    return decoded;
  }

  // ---- contract ----

  @override
  Future<void> testConnection() async {
    purerLog.info(PurerLogCategory.network, '测试连接 ${PurerLog.redactUrl(server.url)} (UC)');
    // the config endpoint is the driver's own probe: it answers for any valid
    // session, without touching the user's files
    await _request('/config');
    purerLog.info(PurerLogCategory.network, 'UC 连接成功');
  }

  @override
  Future<List<CloudResource>> list(String url) async {
    final path = _pathOf(url);
    final fid = await _fidForPath(path);
    final resources = <CloudResource>[];
    var page = 1;
    const size = 100;
    final started = DateTime.now();
    while (true) {
      final body = await _request(
        '/file/sort',
        query: {
          'pdir_fid': fid,
          '_page': '$page',
          '_size': '$size',
          '_fetch_total': '1',
          'fetch_all_file': '1',
          'fetch_risk_file_name': '1',
        },
      );
      final data = body is Map ? body['data'] : null;
      final list = data is Map && data['list'] is List ? data['list'] as List : const [];
      for (final raw in list) {
        if (raw is! Map) continue;
        final name = htmlUnescape('${raw['file_name'] ?? ''}');
        final isFolder = _isFolder(raw);
        // a folder's own id is in `fid` too, but older answers put it in
        // `cid`; both are accepted
        final id = '${isFolder ? (raw['fid'] ?? raw['cid'] ?? '') : (raw['fid'] ?? '')}';
        if (name.isEmpty || id.isEmpty) continue;
        final childPath = path.isEmpty ? name : '$path/$name';
        final childUrl = isFolder ? '${_urlForPath(childPath)}/' : _urlForPath(childPath);
        _entries[childUrl] = _UcEntry(id: id, isFolder: isFolder);
        if (isFolder) _fids[childPath] = id;
        resources.add(
          CloudResource(
            url: childUrl,
            name: name,
            isCollection: isFolder,
            sizeBytes: isFolder ? null : int.tryParse('${raw['size'] ?? ''}'),
            dateModifiedMillis: _modifiedOf(raw),
          ),
        );
      }
      final metadata = body is Map ? body['metadata'] : null;
      final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? 0}') ?? 0 : 0;
      if (list.isEmpty || page * size >= total) break;
      page++;
    }
    _fids[path] = fid;
    purerLog.info(PurerLogCategory.network, 'UC LIST ${PurerLog.redactUrl(url)} count=${resources.length} ${DateTime.now().difference(started).inMilliseconds}ms');
    resources.sort((a, b) {
      if (a.isCollection != b.isCollection) return a.isCollection ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return resources;
  }

  // `file` is a real boolean in the API's own model; a few answers use 0/1
  static bool _isFolder(Map raw) {
    final file = raw['file'];
    if (file is bool) return !file;
    if (file is num) return file == 0;
    return '${file ?? ''}' == '0';
  }

  static int? _modifiedOf(Map raw) {
    for (final key in ['updated_at', 'l_updated_at']) {
      final value = int.tryParse('${raw[key] ?? ''}');
      if (value != null && value > 0) return value;
    }
    return null;
  }

  // the account root is fid "0"; every other path is resolved by walking the
  // parent folders the listing already knows, and by one lookup when unknown
  Future<String> _fidForPath(String path) async {
    if (path.isEmpty) {
      _fids[path] = '0';
      return '0';
    }
    final cached = _fids[path];
    if (cached != null) return cached;
    final parentPath = _parentOf(path);
    final parentFid = await _fidForPath(parentPath);
    final name = _nameOf(path);
    final entry = await _findEntry(parentFid, name);
    _fids[path] = entry;
    return entry;
  }

  // lists a parent enough to find one child (folders hold up to hundreds of
  // entries; the first page usually answers)
  Future<String> _findEntry(String parentFid, String name) async {
    var page = 1;
    const size = 100;
    while (true) {
      final body = await _request(
        '/file/sort',
        query: {'pdir_fid': parentFid, '_page': '$page', '_size': '$size', '_fetch_total': '1', 'fetch_all_file': '1', 'fetch_risk_file_name': '1'},
      );
      final data = body is Map ? body['data'] : null;
      final list = data is Map && data['list'] is List ? data['list'] as List : const [];
      for (final raw in list) {
        if (raw is! Map) continue;
        if (htmlUnescape('${raw['file_name'] ?? ''}') != name) continue;
        final id = '${raw['fid'] ?? raw['cid'] ?? ''}';
        if (id.isNotEmpty) return id;
      }
      final metadata = body is Map ? body['metadata'] : null;
      final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? 0}') ?? 0 : 0;
      if (list.isEmpty || page * size >= total) break;
      page++;
    }
    throw CloudException('UC 中找不到“$name”', statusCode: 404);
  }

  Future<_UcEntry> _entryFor(String url) async {
    final known = _entries[url];
    if (known != null) return known;
    final path = _pathOf(url);
    final parentPath = _parentOf(path);
    final parentFid = await _fidForPath(parentPath);
    final fid = await _findEntry(parentFid, _nameOf(path));
    final entry = _UcEntry(id: fid, isFolder: url.endsWith('/'));
    _entries[url] = entry;
    return entry;
  }

  // ---- direct links ----

  @override
  Future<CloudPlaybackSource> playbackSource(String url) async {
    final cached = _links[url];
    if (cached != null && DateTime.now().isBefore(cached.expiresAt)) {
      return CloudPlaybackSource(cached.url, headers: cached.headers);
    }
    final entry = await _entryFor(url);
    if (entry.isFolder) throw const CloudException('不能下载文件夹', statusCode: 400);
    final body = await _request('/file/download', method: 'POST', body: {'fids': [entry.id]});
    final data = body is Map ? body['data'] : null;
    final first = data is List && data.isNotEmpty ? data.first : null;
    final linkUrl = first is Map ? '${first['download_url'] ?? ''}' : '';
    if (linkUrl.isEmpty) throw const CloudException('UC 未返回下载地址');
    // the CDN link needs the account cookie and the browser headers the driver
    // sends along
    final headers = <String, String>{'Cookie': _cookie, 'Referer': referer, 'User-Agent': userAgent};
    _links[url] = _UcLink(linkUrl, headers, DateTime.now().add(_linkLifetime));
    purerLog.debug(PurerLogCategory.network, 'UC 直链 ${PurerLog.redactUrl(url)}');
    return CloudPlaybackSource(linkUrl, headers: headers);
  }

  @override
  // see `Pan115Client.primeFolder`: a folder id that was only in memory is
  // recovered by listing its parent
  @override
  Future<void> primeFolder(String url) async {
    final path = _pathOf(url);
    if (path.isEmpty) return;
    await _fidForPath(path);
  }

  @override
  Future<Uint8List> getBytes(String url, {CloudAbort? abort}) async {
    final source = await playbackSource(url);
    return downloadUrl(source.url, headers: source.headers, abort: abort);
  }

  @override
  Future<Uint8List> downloadUrl(String url, {Map<String, String> headers = const {}, CloudAbort? abort}) async {
    final source = CloudPlaybackSource(url, headers: headers);
    final transfer = cloudTraffic.begin('GET', PurerLog.redactUrl(url));
    try {
      final response = await _followRedirects(source);
      if (response.statusCode >= 400) {
        unawaited(response.stream.drain<void>().catchError((Object _) {}));
        throw CloudException('UC 下载失败', statusCode: response.statusCode);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
        if (abort?.aborted ?? false) throw const CloudAbortException();
        builder.add(chunk);
        cloudTraffic.addBytes(transfer, chunk.length);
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

  // UC's download URL redirects to its CDN; the headers the link was issued
  // for (cookie, referer, user agent) are carried across the hops here.
  Future<http.StreamedResponse> _followRedirects(CloudPlaybackSource source) async {
    var uri = Uri.parse(source.url);
    final headers = Map<String, String>.from(source.headers);
    for (var hop = 0; hop < 5; hop++) {
      // follow the hop ourselves: dart:io's automatic redirect drops the
      // caller's headers, and the CDN link needs them
      final request = http.Request('GET', uri)..headers.addAll(headers);
      final response = await _client.send(request).timeout(const Duration(seconds: 120));
      final location = response.headers['location'];
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) || location == null || location.isEmpty) {
        return response;
      }
      unawaited(response.stream.drain<void>().catchError((Object _) {}));
      uri = uri.resolve(location);
    }
    throw const CloudException('UC 下载地址重定向次数过多');
  }

  @override
  Future<void> delete(String url) async {
    final entry = await _entryFor(url);
    await _request('/file/delete', method: 'POST', body: {
      'action_type': 1,
      'exclude_fids': <String>[],
      'filelist': [entry.id],
    });
    invalidate(url);
    purerLog.info(PurerLogCategory.network, 'UC DELETE ${PurerLog.redactUrl(url)}');
  }

  @override
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false}) async {
    final fromPath = _pathOf(fromUrl);
    final toPath = _pathOf(toUrl);
    if (fromPath == toPath) return;
    final fromName = _nameOf(fromPath);
    final toName = _nameOf(toPath);
    final sameFolder = _parentOf(fromPath) == _parentOf(toPath);
    final entry = await _entryFor(fromUrl);

    if (!sameFolder) {
      final targetFid = await _fidForPath(_parentOf(toPath));
      await _request('/file/move', method: 'POST', body: {
        'action_type': 1,
        'exclude_fids': <String>[],
        'filelist': [entry.id],
        'to_pdir_fid': targetFid,
      });
    }
    if (fromName != toName) {
      await _request('/file/rename', method: 'POST', body: {'fid': entry.id, 'file_name': toName});
    }

    final movedUrl = toUrl.endsWith('/') ? toUrl.substring(0, toUrl.length - 1) : toUrl;
    invalidate(fromUrl);
    _entries[movedUrl] = entry;
    if (entry.isFolder) _fids[toPath] = entry.id;
    purerLog.info(PurerLogCategory.network, 'UC MOVE ${PurerLog.redactUrl(fromUrl)} -> ${PurerLog.redactUrl(toUrl)}');
  }

  // UC escapes `&`, `<` and the like in names; the bytes are valid UTF-8
  static String htmlUnescape(String value) {
    if (!value.contains('&')) return value;
    return value
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&amp;', '&');
  }
}

class _UcEntry {
  final String id;
  final bool isFolder;

  const new({required this.id, required this.isFolder});
}

class _UcLink {
  final String url;
  final Map<String, String> headers;
  final DateTime expiresAt;

  const new(this.url, this.headers, this.expiresAt);
}
