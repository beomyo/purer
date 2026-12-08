import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_traffic.dart';
import 'package:crypto/crypto.dart' as crypto;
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
  // the OSS host builder, overridable so the tests can reach a local fake
  // instead of Aliyun (the real one is `https://<bucket>.<upload host>`)
  final String Function(String bucket, String uploadUrl)? _ossHost;

  // kept on the field directly: the constructor only forwards it

  new(this.server, {this.onCookie, String? endpoint, this._ossHost})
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
  void invalidatePlaybackLink(String url) {
    _links.remove(url);
  }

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

  // ---- listing pages ----

  // How many pages one listing may walk. A server that always answers a full
  // page would otherwise be asked forever; 200 pages of 100 entries is far more
  // than any folder the gallery can show.
  static const int _maxListPages = 200;

  // Whether a listing has another page.
  //
  // A page shorter than the requested size is the signal that the folder is
  // exhausted, and unlike `_total` it is always present. The server's own total
  // is used as an early exit only when it reported a positive one: a missing
  // total used to be read as 0, which stopped the walk after the first page and
  // presented half a folder as if it were complete.
  static bool _hasMorePages({required int page, required int size, required int returned, required int total}) {
    if (returned < size) return false;
    if (total > 0 && (page - 1) * size + returned >= total) return false;
    return page < _maxListPages;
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
      final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? ''}') ?? 0 : 0;
      if (!_hasMorePages(page: page, size: size, returned: list.length, total: total)) break;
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
  // Resolves a child's folder id by name, one page at a time.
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
      final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? ''}') ?? 0 : 0;
      if (!_hasMorePages(page: page, size: size, returned: list.length, total: total)) break;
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
  // ---- writing (the shared thumbnail cache) ----

  @override
  bool get canWrite => true;

  // Creates a folder and its missing parents. UC answers a "same name"
  // conflict when the folder already exists, which is the desired state.
  @override
  Future<void> makeDirectory(String url) async {
    final path = _pathOf(url);
    if (path.isEmpty) return;
    final parentPath = _parentOf(path);
    final name = _nameOf(path);
    final cached = _fids[path];
    if (cached != null) return;
    final parentFid = await _fidForPath(parentPath);
    try {
      final body = await _request(
        '/file',
        method: 'POST',
        body: {'dir_init_lock': false, 'dir_path': '', 'file_name': name, 'pdir_fid': parentFid},
      );
      // the new folder's id, so the next upload does not have to list for it
      final data = body is Map ? body['data'] : null;
      final fid = data is Map ? '${data['fid'] ?? ''}' : '';
      if (fid.isNotEmpty) _fids[path] = fid;
    } on CloudException catch (error) {
      if (error.statusCode == 400 && (error.message.isEmpty || error.message == 'UC 请求失败')) {
        // UC answers 400 for a great many things, including "already exists":
        // only "exists" is fine, so verify by looking the folder up
        final existing = await _findFolderId(parentFid, name);
        if (existing != null) {
          _fids[path] = existing;
          return;
        }
      }
      // the folder already exists, which is the desired state (UC reports it
      // as a same-name conflict). Any other failure is real.
      if (error.message.contains('同名') || error.message.contains('already') || error.message.contains('已存在')) return;
      rethrow;
    }
  }

  // Uploads a whole file through UC's multipart flow, ported from the
  // reference driver (`drivers/quark_uc` `Put`/`upPre`/`upHash`/`upPart`/
  // `upCommit`): create an upload task, register its hash (which can also
  // finish instantly when the provider already has the content), PUT the part
  // to Aliyun OSS, complete it with the callback the provider supplied, then
  // finish the task. The cache only writes small files, so one part covers them.
  @override
  Future<void> putBytes(String url, Uint8List bytes, {String contentType = 'application/octet-stream'}) async {
    final path = _pathOf(url);
    final parentPath = _parentOf(path);
    final name = _nameOf(path);
    final parentFid = await _fidForPath(parentPath);

    // UC does not replace a file of the same name (it renames the new one to
    // `name(1)`). The cache wants exactly one file named as the scraper wrote
    // it, so an existing file of that name is located by listing the folder —
    // then removed *after* the new bytes are committed, never before: a
    // failed upload must not leave the folder without a frame.
    // The file to replace is whichever copy currently answers to this name:
    // `name` or, after an earlier interrupted replace, `name(1)`. UC's listing
    // lags a write by a moment, so the lookup is retried briefly; a miss is
    // not an error (the upload then simply adds the file).
    final existing = _entries[url] ?? await _findExistingFile(parentFid, name);

    final md5Hex = crypto.md5.convert(bytes).toString();
    final sha1Hex = crypto.sha1.convert(bytes).toString();
    // the part's Content-Type must be the same string the upload task was
    // created with: the provider signs the part with `format_type`
    final formatType = contentType.isEmpty ? 'application/octet-stream' : contentType;

    final now = DateTime.now();
    final pre = await _request('/file/upload/pre', method: 'POST', body: {
      'ccp_hash_update': true,
      'dir_name': '',
      'file_name': name,
      'format_type': formatType,
      'l_created_at': now.millisecondsSinceEpoch,
      'l_updated_at': now.millisecondsSinceEpoch,
      'pdir_fid': parentFid,
      'size': bytes.length,
    });
    final preData = pre is Map ? pre['data'] : null;
    final metadata = pre is Map ? pre['metadata'] : null;
    if (preData is! Map || metadata is! Map) {
      throw const CloudException('UC 上传初始化失败');
    }
    final taskId = '${preData['task_id'] ?? ''}';
    final uploadId = '${preData['upload_id'] ?? ''}';
    final objKey = '${preData['obj_key'] ?? ''}';
    final bucket = '${preData['bucket'] ?? ''}';
    final uploadUrl = '${preData['upload_url'] ?? ''}';
    final authInfo = '${preData['auth_info'] ?? ''}';
    final callback = preData['callback'];
    // the provider's own id for the file about to be created (it may rename
    // the upload to `name(1)` when a same-name file exists)
    final preFid = '${preData['fid'] ?? ''}';
    final partSize = int.tryParse('${metadata['part_size'] ?? '0'}') ?? 0;
    if (taskId.isEmpty || uploadId.isEmpty || objKey.isEmpty || bucket.isEmpty) {
      throw const CloudException('UC 上传初始化失败');
    }
    if (partSize > 0 && bytes.length > partSize) {
      throw const CloudException('UC 上传分片过大', statusCode: 413);
    }

    // register the hashes; the provider answers `finish` when it already has
    // this content (rapid upload), in which case no part has to be sent
    final finish = await _registerHash(taskId, md5Hex, sha1Hex);
    if (!finish) {
      // `upload_url` is the host root: `https://<bucket>.<upload host>`
      final host = _ossHost?.call(bucket, uploadUrl) ?? _defaultOssHost(bucket, uploadUrl);
      final etag = await _uploadPart(
        host: host,
        bucket: bucket,
        objKey: objKey,
        uploadId: uploadId,
        partNumber: 1,
        bytes: bytes,
        contentType: formatType,
        taskId: taskId,
        authInfo: authInfo,
      );
      await _commitMultipart(
        host: host,
        bucket: bucket,
        objKey: objKey,
        uploadId: uploadId,
        callback: callback,
        etag: etag,
        taskId: taskId,
        authInfo: authInfo,
        sha1OfBytes: sha1Hex,
        size: bytes.length,
        mimeType: formatType,
      );
    }
    await _request('/file/upload/finish', method: 'POST', body: {'obj_key': objKey, 'task_id': taskId});
    // a freshly uploaded file has no id in the listing yet, and the parent's
    // listing changed: forget both so the next call asks the provider
    invalidate(url);
    _fids.remove(parentPath);
    if (existing != null) {
      // the new upload was renamed to `name(1)` because this file existed:
      // drop the old copy and give the new one the canonical name back
      try {
        await _request('/file/delete', method: 'POST', body: {
          'action_type': 1,
          'exclude_fids': <String>[],
          'filelist': [existing.id],
        });
      } on CloudException catch (error) {
        purerLog.debug(PurerLogCategory.cache, 'UC 删除旧文件失败 ${PurerLog.redactUrl(url)} error=$error');
      }
      // the provider's own listing lags a rename/delete by a moment; give the
      // canonical name a few chances before reporting the upload done
      await _renameFid(preFid, name, url);
      await _settleName(parentFid, name);
    }
    _fids.remove(parentPath);
    purerLog.debug(PurerLogCategory.cache, 'UC 上传 ${PurerLog.redactUrl(url)} bytes=${bytes.length} rapid=$finish');
  }

  // `/file/update/hash`: registers the content hashes with the upload task.
  // Returns true when the provider already has the bytes (no part needed).
  Future<bool> _registerHash(String taskId, String md5, String sha1) async {
    final body = await _request('/file/update/hash', method: 'POST', body: {'md5': md5, 'sha1': sha1, 'task_id': taskId});
    final data = body is Map ? body['data'] : null;
    return data is Map && data['finish'] == true;
  }

  // UC renamed the upload to `name(1)` because a file of that name existed.
  // The old file is gone by now, so the surviving upload is renamed back to
  // the canonical name; the id from the upload task avoids a listing guess.
  Future<void> _renameFid(String fid, String name, String url) async {
    if (fid.isEmpty) return;
    try {
      await _request('/file/rename', method: 'POST', body: {'fid': fid, 'file_name': name});
      _entries.remove(url);
    } catch (error) {
      purerLog.debug(PurerLogCategory.cache, 'UC 恢复文件名失败 ${PurerLog.redactUrl(url)} error=$error');
    }
  }

  // Waits (briefly) until the canonical name is the only file with that name:
  // UC applies a delete and a rename asynchronously, and an immediate listing
  // may still show `name(1)` or miss the renamed file.
  Future<void> _settleName(String parentFid, String name) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await _listNames(parentFid);
      if (found != null && found.contains(name)) return;
      await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
    }
  }

  Future<List<String>?> _listNames(String parentFid) async {
    try {
      final body = await _request(
        '/file/sort',
        query: {'pdir_fid': parentFid, '_page': '1', '_size': '200', '_fetch_total': '1', 'fetch_all_file': '1', 'fetch_risk_file_name': '1'},
      );
      final data = body is Map ? body['data'] : null;
      final list = data is Map && data['list'] is List ? data['list'] as List : const [];
      return [for (final raw in list) if (raw is Map) htmlUnescape('${raw['file_name'] ?? ''}')];
    } catch (_) {
      return null;
    }
  }

  // Finds a file of `name` (or a `name(n)` copy) in a folder, retrying for a
  // moment: the provider's listing is eventually consistent with writes.
  Future<_UcEntry?> _findExistingFile(String parentFid, String name) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await _findFile(parentFid, name) ?? await _findFileLike(parentFid, name);
      if (found != null) return found;
      if (attempt < 3) await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
    }
    return null;
  }

  // looks a folder up by name in a parent, for a create that failed because it
  // already existed
  Future<String?> _findFolderId(String parentFid, String name) async {
    try {
      final body = await _request(
        '/file/sort',
        query: {'pdir_fid': parentFid, '_page': '1', '_size': '200', '_fetch_total': '1', 'fetch_all_file': '1', 'fetch_risk_file_name': '1'},
      );
      final data = body is Map ? body['data'] : null;
      final list = data is Map && data['list'] is List ? data['list'] as List : const [];
      for (final raw in list) {
        if (raw is! Map || !_isFolder(raw)) continue;
        if (htmlUnescape('${raw['file_name'] ?? ''}') != name) continue;
        final id = '${raw['fid'] ?? raw['cid'] ?? ''}';
        if (id.isNotEmpty) return id;
      }
    } catch (_) {
      // fall through: the caller reports the original failure
    }
    return null;
  }

  // finds a `name(n)` copy left behind by an earlier replace
  Future<_UcEntry?> _findFileLike(String parentFid, String name) async {
    final names = await _listNames(parentFid);
    if (names == null) return null;
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot) : '';
    final pattern = RegExp('^${RegExp.escape(base)}\\(\\d+\\)${RegExp.escape(extension)}\$');
    for (final candidate in names) {
      if (!pattern.hasMatch(candidate)) continue;
      final entry = await _findFile(parentFid, candidate);
      if (entry != null) return entry;
    }
    return null;
  }

  // finds a file by its exact name in a folder id, without the cached entry
  // (a file left by an earlier run is not in memory after a restart)
  Future<_UcEntry?> _findFile(String parentFid, String name) async {
    try {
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
          if (raw is! Map || _isFolder(raw)) continue;
          if (htmlUnescape('${raw['file_name'] ?? ''}') != name) continue;
          final fid = '${raw['fid'] ?? ''}';
          if (fid.isNotEmpty) return _UcEntry(id: fid, isFolder: false);
        }
        final metadata = body is Map ? body['metadata'] : null;
        final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? ''}') ?? 0 : 0;
        if (!_hasMorePages(page: page, size: size, returned: list.length, total: total)) break;
        page++;
      }
    } catch (error) {
      purerLog.debug(PurerLogCategory.cache, 'UC 查找同名文件失败 error=$error');
    }
    return null;
  }

  static const String _ossUserAgent = 'aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit';

  // The provider signs a canonical string per part; the signature is requested
  // from `/file/upload/auth` rather than computed locally
  Future<String> _uploadPart({
    required String host,
    required String bucket,
    required String objKey,
    required String uploadId,
    required int partNumber,
    required Uint8List bytes,
    required String contentType,
    required String taskId,
    required String authInfo,
  }) async {
    final timeStr = HttpDate.format(DateTime.now().toUtc());
    final authMeta =
        'PUT\n\n$contentType\n$timeStr\n'
        'x-oss-date:$timeStr\n'
        'x-oss-user-agent:$_ossUserAgent\n'
        '/$bucket/$objKey?partNumber=$partNumber&uploadId=$uploadId';
    final auth = await _request('/file/upload/auth', method: 'POST', body: {
      'auth_info': authInfo,
      'auth_meta': authMeta,
      'task_id': taskId,
    });
    final authKey = auth is Map && auth['data'] is Map ? '${(auth['data'] as Map)['auth_key'] ?? ''}' : '';
    if (authKey.isEmpty) throw const CloudException('UC 上传签名失败');
    final uri = Uri.parse('$host/$objKey').replace(queryParameters: {'partNumber': '$partNumber', 'uploadId': uploadId});
    final request = http.Request('PUT', uri)
      ..headers.addAll({
        'Authorization': authKey,
        'Content-Type': contentType,
        'Referer': 'https://pan.quark.cn/',
        'x-oss-date': timeStr,
        'x-oss-user-agent': _ossUserAgent,
      })
      ..bodyBytes = bytes;
    final response = await _client.send(request).timeout(const Duration(seconds: 120));
    await response.stream.drain<void>();
    if (response.statusCode != 200) {
      throw CloudException('UC 上传失败', statusCode: response.statusCode);
    }
    return response.headers['etag'] ?? '';
  }

  // Completes the multipart upload with the provider's callback attached, so
  // the file is committed into the account
  Future<void> _commitMultipart({
    required String host,
    required String bucket,
    required String objKey,
    required String uploadId,
    required Object? callback,
    required String etag,
    required String taskId,
    required String authInfo,
    required String sha1OfBytes,
    required int size,
    required String mimeType,
  }) async {
    final timeStr = HttpDate.format(DateTime.now().toUtc());
    final xml = '<?xml version="1.0" encoding="UTF-8"?>\n<CompleteMultipartUpload>\n'
        '<Part>\n<PartNumber>1</PartNumber>\n<ETag>$etag</ETag>\n</Part>\n'
        '</CompleteMultipartUpload>';
    final contentMd5 = base64Encode(crypto.md5.convert(utf8.encode(xml)).bytes);
    // The callback body the provider supplied is a template: OSS substitutes
    // `${bucket}`, `${object}`, `${etag}`, `${size}`, `${sha1}`, `${mimeType}`
    // and the `imageInfo` ones. The provider's callback URL then validates
    // them, so a body with literal placeholders is rejected (CallbackFailed).
    final expandedCallback = _expandCallback(callback, bucket: bucket, object: objKey, etag: etag, size: size, sha1: sha1OfBytes, mimeType: mimeType);
    final callbackJson = jsonEncode(expandedCallback);
    final callbackBase64 = base64Encode(utf8.encode(callbackJson));
    final authMeta =
        'POST\n$contentMd5\napplication/xml\n$timeStr\n'
        'x-oss-callback:$callbackBase64\n'
        'x-oss-date:$timeStr\n'
        'x-oss-user-agent:$_ossUserAgent\n'
        '/$bucket/$objKey?uploadId=$uploadId';
    final auth = await _request('/file/upload/auth', method: 'POST', body: {
      'auth_info': authInfo,
      'auth_meta': authMeta,
      'task_id': taskId,
    });
    final authKey = auth is Map && auth['data'] is Map ? '${(auth['data'] as Map)['auth_key'] ?? ''}' : '';
    if (authKey.isEmpty) throw const CloudException('UC 上传签名失败');
    // compare with the reference: resty json-marshals the callback struct; a
    // null field would be sent as null, omission changes the callback body
    final uri = Uri.parse('$host/$objKey').replace(queryParameters: {'uploadId': uploadId});
    // sent through `dart:io` directly: `package:http` rewrites the body length
    // header for a large request, which breaks the OSS signature (the part
    // upload above has the same constraint and is sent the same way)
    final io = HttpClient();
    final ioReq = await io.openUrl('POST', uri);
    ioReq.headers.set('Authorization', authKey);
    ioReq.headers.set('Content-MD5', contentMd5);
    ioReq.headers.set('Content-Type', 'application/xml');
    ioReq.headers.set('Referer', 'https://pan.quark.cn/');
    ioReq.headers.set('x-oss-callback', callbackBase64);
    ioReq.headers.set('x-oss-date', timeStr);
    ioReq.headers.set('x-oss-user-agent', _ossUserAgent);
    final xmlBytes = utf8.encode(xml);
    ioReq.contentLength = xmlBytes.length;
    ioReq.add(xmlBytes);
    final ioResp = await ioReq.close();
    final body = await utf8.decoder.bind(ioResp).join();
    io.close();
    if (ioResp.statusCode != 200) {
      throw CloudException('UC 上传提交失败：$body', statusCode: ioResp.statusCode);
    }
  }

  static Map<String, Object?> _expandCallback(
    Object? callback, {
    required String bucket,
    required String object,
    required String etag,
    required int size,
    required String sha1,
    required String mimeType,
  }) {
    if (callback is! Map) return const {};
    final url = '${callback['callbackUrl'] ?? ''}';
    var body = '${callback['callbackBody'] ?? ''}';
    // an image has no decoder info at upload time; the provider only needs the
    // fields present, and this asset came in as the mimeType's bytes
    final imageInfo = {'height': '0', 'width': '0', 'format': mimeType.split('/').last};
    final values = <String, String>{
      r'${bucket}': bucket,
      r'${object}': object,
      r'${etag}': etag,
      r'${size}': '$size',
      r'${sha1}': sha1,
      r'${mimeType}': mimeType,
      r'${imageInfo.height}': imageInfo['height']!,
      r'${imageInfo.width}': imageInfo['width']!,
      r'${imageInfo.format}': imageInfo['format']!,
    };
    for (final entry in values.entries) {
      body = body.replaceAll(entry.key, entry.value);
    }
    return {'callbackUrl': url, 'callbackBody': body};
  }

  static String _defaultOssHost(String bucket, String uploadUrl) {
    final rest = uploadUrl.replaceFirst(RegExp(r'^https?://'), '');
    final trimmed = rest.endsWith('/') ? rest.substring(0, rest.length - 1) : rest;
    return 'https://$bucket.$trimmed';
  }

  // see `Pan115Client.primeFolder`: a folder id that was only in memory is
  // recovered by listing its parent
  @override
  Future<void> primeFolder(String url) async {
    final path = _pathOf(url);
    if (path.isEmpty) return;
    await _fidForPath(path);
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
        throw CloudException('UC 下载失败', statusCode: response.statusCode);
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
    // the parent folder's children changed; the client caches folder ids and
    // entries only, but a stale file entry would hide a re-upload
    purerLog.info(PurerLogCategory.network, 'UC DELETE ${PurerLog.redactUrl(url)}');
  }

  @override
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false}) => moveMany([(fromUrl, toUrl)], overwrite: overwrite);

  // Moves several entries, checking each destination folder with ONE listing.
  //
  // UC never overwrites a name: a colliding move silently becomes `name(1)`,
  // which the caller would read as a successful move, so the destination has to
  // be checked first. The shared cache renames a whole folder's mirror file by
  // file, so the check is taken once per destination folder here instead of
  // once per file.
  @override
  Future<void> moveMany(List<(String, String)> moves, {bool overwrite = false}) async {
    final folders = <String, _DestinationListing>{};
    for (final (fromUrl, toUrl) in moves) {
      final fromPath = _pathOf(fromUrl);
      final toPath = _pathOf(toUrl);
      if (fromPath == toPath) continue;
      final fromName = _nameOf(fromPath);
      final toName = _nameOf(toPath);
      final sameFolder = _parentOf(fromPath) == _parentOf(toPath);
      final entry = await _entryFor(fromUrl);

      final destination = folders[_parentOf(toPath)] ??= await _listDestination(_parentOf(toPath));
      final conflicting = destination.find(toName, entry.id);
      if (conflicting != null) {
        if (!overwrite) throw const CloudException('目标位置已存在同名文件', statusCode: 412);
        // UC never overwrites: the cache's move replaces a stale file, so the
        // old one is deleted first
        await _request('/file/delete', method: 'POST', body: {
          'action_type': 1,
          'exclude_fids': <String>[],
          'filelist': [conflicting],
        });
        destination.remove(toName);
        _entries.remove(_urlForPath(toPath));
      }

      if (!sameFolder) {
        final targetFid = await _fidForPath(_parentOf(toPath));
        folders.remove(_parentOf(fromPath));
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
      // a same-folder rename frees the old name for a later entry in the batch
      if (fromName != toName && sameFolder) destination.remove(fromName);
      destination.add(toName, entry.id);

      final movedUrl = toUrl.endsWith('/') ? toUrl.substring(0, toUrl.length - 1) : toUrl;
      invalidate(fromUrl);
      _entries[movedUrl] = entry;
      if (entry.isFolder) _fids[toPath] = entry.id;
      purerLog.info(PurerLogCategory.network, 'UC MOVE ${PurerLog.redactUrl(fromUrl)} -> ${PurerLog.redactUrl(toUrl)}');
    }
  }

  // Every entry of a destination folder, by name. The name can sit on any page:
  // stopping at the first one would miss a conflict and let UC rename the move
  // to `name(1)`, which the caller would read as a successful move.
  Future<_DestinationListing> _listDestination(String path) async {
    final listing = _DestinationListing();
    try {
      final parentFid = await _fidForPath(path);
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
          final name = htmlUnescape('${raw['file_name'] ?? ''}');
          final id = '${raw['fid'] ?? raw['cid'] ?? ''}';
          if (name.isEmpty || id.isEmpty) continue;
          listing.add(name, id);
        }
        final metadata = body is Map ? body['metadata'] : null;
        final total = metadata is Map ? int.tryParse('${metadata['_total'] ?? ''}') ?? 0 : 0;
        if (!_hasMorePages(page: page, size: size, returned: list.length, total: total)) break;
        page++;
      }
    } catch (error) {
      purerLog.debug(PurerLogCategory.network, 'UC 读取目标目录失败 ${PurerLog.redactUrl(path)} error=$error');
    }
    return listing;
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
