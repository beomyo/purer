import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_resource.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_traffic.dart';
import 'package:purer/utils/cloud_url.dart';
import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:xml/xml.dart';

// a network level failure (as opposed to a server response): these are the ones
// worth a retry, because the usual cause is a pooled keep-alive connection the
// server already closed, and a fresh attempt succeeds at once
class _TransportError implements Exception {
  final Object cause;
  // HTTP status when the failure is a server response worth retrying (429/5xx),
  // or 408 for a timeout, so the caller can classify the failure
  final int? statusCode;
  // `Retry-After` of a rate limited response, when the server sent one
  final Duration? retryAfter;

  const new(this.cause, {this.statusCode, this.retryAfter});
}

// Outcome of one OpenList API write: done, refused because the destination is
// taken, or a failure worth reporting
enum _ApiResult { ok, conflict, failed }

class WebDavClient implements CloudClient {
  static const _propfindBody =
      '<?xml version="1.0" encoding="utf-8"?>'
      '<D:propfind xmlns:D="DAV:">'
      '<D:prop>'
      '<D:resourcetype/>'
      '<D:getcontenttype/>'
      '<D:getcontentlength/>'
      '<D:getlastmodified/>'
      '</D:prop>'
      '</D:propfind>';

  static const _listTimeout = Duration(seconds: 45);
  static const _getTimeout = Duration(seconds: 120);
  static const _deleteTimeout = Duration(seconds: 120);

  final CloudServer server;

  // normalized base URL, always ending with a separator
  late final Uri baseUri;
  late final http.Client _client;

  new(this.server) {
    var url = server.url.trim();
    if (!url.endsWith('/')) {
      url = '$url/';
    }
    baseUri = Uri.parse(url);
    // an explicit HTTP client, so that an unreachable host or a half open
    // connection cannot hold a request open for minutes, and so that pooled
    // connections are dropped early (reusing one the server already closed is
    // the usual reason a request hangs instead of failing)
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

  // one line per request, with what a diagnosis needs: operation, target,
  // response status, size and duration (credentials are redacted)
  static void _log(String op, String url, {int? status, int? bytes, int? count, Duration? elapsed, Object? error}) {
    final target = PurerLog.redactUrl(url);
    final elapsedMs = elapsed?.inMilliseconds;
    if (error != null) {
      final code = error is CloudException && error.statusCode != null ? ' status=${error.statusCode}' : '';
      purerLog.error(PurerLogCategory.network, '$op $target$code error=$error');
    } else {
      final parts = [
        '$op $target',
        if (status != null) 'status=$status',
        if (count != null) 'count=$count',
        if (bytes != null) 'bytes=$bytes',
        if (elapsedMs != null) '${elapsedMs}ms',
      ];
      purerLog.info(PurerLogCategory.network, parts.join(' '));
    }
  }

  // retries a network level failure once: the first attempt may have used a
  // stale pooled connection, the second one opens a fresh one
  Future<T> _withRetry<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on _TransportError catch (error) {
      // respect a rate limit's `Retry-After` (bounded: making the user wait
      // minutes would be worse than surfacing the failure), otherwise pause
      // briefly so the server/connection can stabilize
      final retryAfter = error.retryAfter;
      final delay = retryAfter == null ? const Duration(milliseconds: 500) : (retryAfter > const Duration(seconds: 10) ? const Duration(seconds: 10) : retryAfter);
      await Future<void>.delayed(delay);
      try {
        return await action();
      } on _TransportError catch (retryError) {
        throw CloudException(_describeTransport(retryError), statusCode: retryError.statusCode);
      } on CloudAbortException {
        rethrow;
      } on CloudException {
        rethrow;
      } catch (retryError) {
        throw CloudException('请求失败：$retryError');
      }
    }
  }

  // Sends one request. The send itself is inside the timeout: waiting only on
  // the response body left a half open connection able to hold the request
  // open for as long as the socket stayed silent.
  Future<http.StreamedResponse> _sendStreamed(http.Request request, Duration timeout) async {
    try {
      return await _client.send(request).timeout(timeout);
    } on SocketException catch (e) {
      throw _TransportError(e);
    } on HandshakeException catch (e) {
      throw _TransportError(e);
    } on HttpException catch (e) {
      throw _TransportError(e);
    } on http.ClientException catch (e) {
      throw _TransportError(e);
    } on TimeoutException catch (e) {
      // a half open connection never answers: a fresh attempt usually does
      throw _TransportError(e, statusCode: 408);
    }
  }

  // Reads a response body. Leaving the loop on timeout cancels the
  // subscription, which closes the underlying connection instead of leaving
  // it half open until the server times out too.
  Future<Uint8List> _drainStream(http.StreamedResponse response, Duration timeout) async {
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in response.stream.timeout(timeout)) {
        builder.add(chunk);
      }
    } on TimeoutException catch (e) {
      throw _TransportError(e, statusCode: 408);
    } on SocketException catch (e) {
      throw _TransportError(e);
    } on HandshakeException catch (e) {
      throw _TransportError(e);
    } on HttpException catch (e) {
      throw _TransportError(e);
    } on http.ClientException catch (e) {
      throw _TransportError(e);
    }
    return builder.takeBytes();
  }

  // A transient server answer (rate limit or a gateway failure) is what the
  // retry wrapper exists for; `Retry-After` is carried along when present.
  static void _throwIfRetryable(int status, Uri uri, http.BaseResponse response) {
    if (status == 429 || (status >= 500 && status <= 504)) {
      throw _TransportError(
        HttpException('server error $status', uri: uri),
        statusCode: status,
        retryAfter: _retryAfterOf(response),
      );
    }
  }

  // Releases a response body that will not be read (a failed status): the
  // subscription is cancelled so the connection is not kept for the body.
  static void _discard(http.StreamedResponse response) {
    final subscription = response.stream.listen(null, onError: (Object _) {});
    unawaited(subscription.cancel().catchError((Object _) {}));
  }

  static const _redirectStatuses = {301, 302, 303, 307, 308};

  // `Retry-After` is either a number of seconds or an HTTP date
  static Duration? _retryAfterOf(http.BaseResponse response) {
    final value = response.headers['retry-after'];
    if (value == null || value.isEmpty) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) return seconds > 0 ? Duration(seconds: seconds) : null;
    try {
      final delta = HttpDate.parse(value).difference(DateTime.now());
      return delta > Duration.zero ? delta : null;
    } catch (_) {
      return null;
    }
  }

  static String _describeTransport(_TransportError error) {
    final status = error.statusCode;
    if (status == 408) return '服务器响应超时';
    if (status != null) return '服务器错误（$status）';
    final cause = error.cause;
    if (cause is SocketException) return '连接失败：${cause.message}';
    if (cause is HandshakeException) return 'TLS 握手失败：${cause.message}';
    if (cause is TimeoutException) return '服务器响应超时';
    return '连接失败：$cause';
  }

  @override
  Map<String, String> get requestHeaders {
    if (server.username.isEmpty && server.password.isEmpty) return const {};
    final token = base64Encode(utf8.encode('${server.username}:${server.password}'));
    return {'Authorization': 'Basic $token'};
  }

  Uri resolve(String url) {
    final uri = Uri.parse(url);
    if (uri.hasScheme) return uri;
    return baseUri.resolveUri(uri);
  }

  @override
  Future<void> testConnection() async {
    purerLog.info(PurerLogCategory.network, '测试连接 ${PurerLog.redactUrl(server.url)} (WebDAV)');
    await list(baseUri.toString());
  }

  @override
  Future<List<CloudResource>> list(String url) async {
    final requestUrl = resolve(url);
    // a request object can only be finalized once, so a retry needs a fresh one
    http.Request build() => http.Request('PROPFIND', requestUrl)
      ..headers.addAll({
        ...requestHeaders,
        'Depth': '1',
        'Content-Type': 'application/xml; charset=utf-8',
      })
      ..bodyBytes = utf8.encode(_propfindBody);

    final started = DateTime.now();
    try {
      final body = await _send(build, op: 'PROPFIND', url: requestUrl.toString(), timeout: _listTimeout);
      // a folder with thousands of entries produces a multi-megabyte XML
      // document; parsing large ones off the UI isolate keeps the grid smooth.
      final resources = body.length > 128 * 1024 ? await _parseOffThread(body, requestUrl.path, baseUri) : _parseMultiStatus(body, requestUrl.path, baseUri);
      _log('PROPFIND', requestUrl.toString(), status: 207, count: resources.length, elapsed: DateTime.now().difference(started));
      return resources;
    } catch (error) {
      _log('PROPFIND', requestUrl.toString(), elapsed: DateTime.now().difference(started), error: error);
      rethrow;
    }
  }

  @override
  Future<Uint8List> getBytes(String url, {CloudAbort? abort}) {
    final requestUrl = resolve(url);
    final started = DateTime.now();
    // deadline is scoped per attempt so a retry gets a fresh timeout instead of inheriting an aborted deadline
    return _withRetry(() {
      final deadline = CloudAbort();
      final timer = Timer(_getTimeout, deadline.abort);
      return _download(requestUrl, abort, deadline).whenComplete(timer.cancel);
    }).then(
      (bytes) {
        _log('GET', requestUrl.toString(), status: 200, bytes: bytes.length, elapsed: DateTime.now().difference(started));
        return bytes;
      },
      onError: (Object error) {
        // a transfer dropped on purpose (the folder was left) is not a failure
        if (error is CloudAbortException) {
          purerLog.debug(PurerLogCategory.network, 'GET ${PurerLog.redactUrl(requestUrl.toString())} aborted');
          throw error;
        }
        _log('GET', requestUrl.toString(), elapsed: DateTime.now().difference(started), error: error);
        throw error;
      },
    );
  }

  Future<Uint8List> _download(Uri requestUrl, CloudAbort? caller, CloudAbort deadline) async {
    // registered with the traffic monitor so the log page can show a transfer
    // even after the tile that asked for it gave up
    final transfer = cloudTraffic.begin('GET', requestUrl.toString());
    try {
      return await _downloadTracked(requestUrl, caller, deadline, transfer);
    } finally {
      cloudTraffic.finish(transfer);
    }
  }

  Future<Uint8List> _downloadTracked(Uri requestUrl, CloudAbort? caller, CloudAbort deadline, int transfer) async {
    final request = http.Request('GET', requestUrl)..headers.addAll(requestHeaders);
    http.StreamedResponse response;
    try {
      response = await _client.send(request).timeout(_getTimeout);
    } on SocketException catch (e) {
      throw _TransportError(e);
    } on HandshakeException catch (e) {
      throw _TransportError(e);
    } on HttpException catch (e) {
      throw _TransportError(e);
    } on http.ClientException catch (e) {
      throw _TransportError(e);
    } on TimeoutException catch (e) {
      throw _TransportError(e, statusCode: 408);
    }
    if (response.statusCode >= 400) {
      // the body of a failed download is not read: cancel it so the
      // connection is released now instead of waiting for the server to
      // finish sending an error page nobody wants
      _discard(response);
      _throwIfRetryable(response.statusCode, requestUrl, response);
      throw CloudException('下载失败', statusCode: response.statusCode);
    }

    final builder = BytesBuilder(copy: false);
    try {
      // leaving this loop (including by throwing) cancels the subscription,
      // which closes the connection; timeout on chunks prevents silent socket stall
      await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
        if (caller?.aborted ?? false) {
          throw const CloudAbortException();
        }
        if (deadline.aborted) {
          // not a stale connection: do not let the retry wrapper start the
          // whole transfer again
          throw const CloudException('服务器响应超时', statusCode: 408);
        }
        builder.add(chunk);
        cloudTraffic.addBytes(transfer, chunk.length);
      }
    } on TimeoutException catch (e) {
      throw _TransportError(e, statusCode: 408);
    } on SocketException catch (e) {
      throw _TransportError(e);
    } on HandshakeException catch (e) {
      throw _TransportError(e);
    } on HttpException catch (e) {
      throw _TransportError(e);
    } on http.ClientException catch (e) {
      throw _TransportError(e);
    }
    return builder.takeBytes();
  }

  @override
  Future<void> delete(String url) {
    final requestUrl = resolve(url);
    final started = DateTime.now();
    final transfer = cloudTraffic.begin('DELETE', requestUrl.toString());
    return _withRetry(() async {
          final request = http.Request('DELETE', requestUrl)..headers.addAll(requestHeaders);
          // the same send/body timeout as every other call: `http.delete` applies
          // neither to the socket, and a timeout here used to skip the retry
          final response = await _sendStreamed(request, _deleteTimeout);
          await _drainStream(response, _deleteTimeout);
          // a missing resource is already in the desired state
          _log('DELETE', requestUrl.toString(), status: response.statusCode, elapsed: DateTime.now().difference(started));
          _throwIfRetryable(response.statusCode, requestUrl, response);
          if (response.statusCode >= 400 && response.statusCode != 404) {
            throw CloudException('删除失败', statusCode: response.statusCode);
          }
        })
        .catchError((Object error) {
          _log('DELETE', requestUrl.toString(), elapsed: DateTime.now().difference(started), error: error);
          throw error;
        })
        .whenComplete(() => cloudTraffic.finish(transfer));
  }

  // Moves (or renames) a file or a whole collection.
  //
  // Some servers answer `MOVE` with a success status while the file is still at
  // the old path (a driver that copies but cannot delete, or a rollback path
  // that never finished), which used to surface as "moved 1 item" while nothing
  // had moved. The result is therefore verified: when the source is still there
  // the move is reported as failed, and for servers that expose OpenList's API
  // (115 and other drivers whose native move is broken behind WebDAV) the move
  // is retried through that API before giving up.
  @override
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false}) async {
    final sourceUrl = resolve(fromUrl);
    final destinationUrl = resolve(toUrl);
    final started = DateTime.now();
    final transfer = cloudTraffic.begin('MOVE', sourceUrl.toString());
    try {
      await _sendMove(sourceUrl, destinationUrl, overwrite: overwrite, started: started);
    } on CloudException catch (error) {
      // The answer may describe a move that partly happened: the drive copied
      // the file and then failed to remove the source. The API can still
      // finish that, so the recovery runs for every failure except the two
      // that are about the paths themselves.
      final status = error.statusCode;
      final pathAnswer = status == 404 || status == 412;
      // no WebDAV login, no API to ask
      final recoverable = server.username.isNotEmpty && (status == null || status >= 500);
      if (pathAnswer || !recoverable || !await _moveViaOpenListApi(sourceUrl, destinationUrl)) rethrow;
      purerLog.info(PurerLogCategory.network, 'MOVE 经 WebDAV 失败，已通过 OpenList 接口完成 ${PurerLog.redactUrl(sourceUrl.toString())}');
      return;
    } finally {
      cloudTraffic.finish(transfer);
    }
    await _verifyMove(sourceUrl, destinationUrl);
  }

  // A MOVE that answered success while leaving the source in place is the
  // failure users see as "the folder moved, the file did not". The source path
  // is checked instead of trusting the status; when it is still there the move
  // is retried through OpenList's API, and reported as a failure if that cannot
  // help either.
  Future<void> _verifyMove(Uri sourceUrl, Uri destinationUrl) async {
    if (!await _exists(sourceUrl)) return;
    // a driver may publish the removal of the source a moment later
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (!await _exists(sourceUrl)) return;
    if (await _moveViaOpenListApi(sourceUrl, destinationUrl)) {
      purerLog.info(PurerLogCategory.network, 'MOVE 未生效，已通过 OpenList 接口完成 ${PurerLog.redactUrl(sourceUrl.toString())}');
      return;
    }
    throw const CloudException(
      '服务器没有真正移动该文件',
      statusCode: 500,
      detail: '服务器返回了成功，但原文件仍在原处，该 WebDAV 服务的移动功能可能不可用（例如 115 网盘）；可改为移动它所在的文件夹，或更新服务器端程序',
    );
  }

  Future<void> _sendMove(Uri sourceUrl, Uri destinationUrl, {required bool overwrite, required DateTime started}) {
    return _withRetry(() async {
      final request = http.Request('MOVE', sourceUrl)
        ..headers.addAll({
          ...requestHeaders,
          'Destination': destinationUrl.toString(),
          'Overwrite': overwrite ? 'T' : 'F',
        });
      final response = await _sendStreamed(request, _deleteTimeout);
      await _drainStream(response, _deleteTimeout);
      final status = response.statusCode;
      _log('MOVE', sourceUrl.toString(), status: status, elapsed: DateTime.now().difference(started));
      if (status >= 200 && status < 300) return;
      if (status == 404) {
        throw const CloudException('要移动的文件不存在', statusCode: 404);
      }
      if (status == 412) {
        throw const CloudException('目标位置已存在同名文件', statusCode: 412);
      }
      // a transient server failure is worth the retry the wrapper provides
      if (status == 429 || (status >= 500 && status <= 504)) {
        throw _TransportError(
          HttpException('server error $status', uri: sourceUrl),
          statusCode: status,
          retryAfter: _retryAfterOf(response),
        );
      }
      throw CloudException('移动失败', statusCode: status);
    }).catchError((Object error) {
      _log('MOVE', sourceUrl.toString(), elapsed: DateTime.now().difference(started), error: error);
      throw error;
    });
  }

  // Whether a file or collection is still at this URL, from a `Depth: 0`
  // PROPFIND (the one request WebDAV defines for both). Any answer other than
  // "not found" counts as present, so a flaky response never looks like a
  // completed move.
  Future<bool> _exists(Uri url) async {
    try {
      final request = http.Request('PROPFIND', url)
        ..headers.addAll({
          ...requestHeaders,
          'Depth': '0',
          'Content-Type': 'application/xml; charset=utf-8',
        })
        ..bodyBytes = utf8.encode(_propfindBody);
      final response = await _client.send(request).timeout(_listTimeout);
      _discard(response);
      return response.statusCode != 404;
    } catch (_) {
      // a timeout or a broken connection is not proof that the move happened
      return true;
    }
  }

  // ---- OpenList API fallback ----
  //
  // OpenList (a popular WebDAV front end for cloud drives) serves a JSON API
  // next to the WebDAV mount. On 115 and a few other drivers its WebDAV `MOVE`
  // fails while the API's own move works, so a failed MOVE is retried there.
  // Everything is probed: a plain WebDAV server answers 404 for `api/auth/login`
  // and the fallback simply reports that it could not help.

  // Candidate roots: the service URL itself and the usual WebDAV mount names
  // removed from its end (`.../dav/` and `.../webdav/` both host the API one
  // level up on the common single-service installations).
  static Iterable<String> _apiRootCandidates(Uri base) sync* {
    var path = base.path;
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    yield path.isEmpty ? '/' : path;
    for (final mount in const ['/dav', '/webdav', '/dav2']) {
      if (path.toLowerCase().endsWith(mount)) {
        final trimmed = path.substring(0, path.length - mount.length);
        yield trimmed.isEmpty ? '/' : trimmed;
        break;
      }
    }
  }

  // Path of a URL as the API expects it: relative to the service root, with
  // the WebDAV mount (`/dav`) removed. The API and the mount are two views of
  // the same tree, so the mount segment is not part of an API path.
  String _apiPathOf(Uri url) {
    var path = url.path;
    final basePath = baseUri.path;
    if (basePath.isNotEmpty && basePath != '/') {
      final base = basePath.endsWith('/') ? basePath : '$basePath/';
      final trimmed = base.substring(0, base.length - 1);
      if (path == trimmed) {
        path = '/';
      } else if (path.startsWith(base)) {
        path = '/${path.substring(base.length)}';
      }
    }
    return path.startsWith('/') ? path : '/$path';
  }

  Future<http.Response?> _apiRequest(Uri uri, {String method = 'GET', Object? body, String? token, Duration? timeout}) async {
    final request = http.Request(method, uri)
      ..headers.addAll({
        'Authorization': ?token,
        if (body != null) 'Content-Type': 'application/json; charset=utf-8',
      });
    if (body != null) request.body = jsonEncode(body);
    try {
      final response = await _client.send(request).timeout(timeout ?? _listTimeout);
      final bytes = await _drainStream(response, timeout ?? _listTimeout);
      return http.Response.bytes(bytes, response.statusCode, request: request, headers: response.headers);
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _apiAnswer(http.Response? response) {
    if (response == null || response.statusCode != 200) return null;
    try {
      final decoded = jsonDecode(_decodeBody(response));
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  // One line per API call that failed to do what was asked, so a fallback that
  // cannot help is diagnosable from the log instead of silently rethrowing.
  static void _logApiFailure(String op, http.Response? response, Map<String, dynamic>? answer) {
    if (response == null) {
      purerLog.warn(PurerLogCategory.network, 'OpenList $op 接口没有响应');
      return;
    }
    final message = _apiMessage(answer);
    purerLog.warn(PurerLogCategory.network, 'OpenList $op 接口 status=${response.statusCode} ${message ?? _clipForLog(_decodeBody(response))}');
  }

  static String _clipForLog(String value) => value.length <= 200 ? value : '${value.substring(0, 200)}…';

  static String? _apiMessage(Map<String, dynamic>? answer) {
    final message = answer?['message'];
    return message is String && message.isNotEmpty ? message : null;
  }

  // Logs in and returns the token with the API root it belongs to, or null when
  // this server has no usable OpenList API.
  //
  // `_apiRoot` (found once, cached) and `_apiRootMissing` (the server was
  // asked and answered that there is no API) are separate: a timeout must not
  // read as "no API", or the fallback would stay disabled for the session.
  String? _apiRoot;
  bool _apiRootMissing = false;

  Future<(String, String)?> _openListLogin() async {
    if (server.username.isEmpty || _apiRootMissing) return null;
    final known = _apiRoot;
    if (known != null) {
      final (token, absent) = await _loginAt(known);
      if (token != null) return (token, known);
      if (!absent) return null; // a transport failure: try again later
      // the API moved (a service was reconfigured): probe the roots again
      _apiRoot = null;
    }
    var probed = false;
    for (final root in _apiRootCandidates(baseUri)) {
      if (root == known) continue;
      probed = true;
      final (token, absent) = await _loginAt(root);
      if (token != null) {
        _apiRoot = root;
        return (token, root);
      }
      if (!absent) return null;
    }
    if (probed) _apiRootMissing = true;
    return null;
  }

  // `(token, absent)`: `absent` is true when the server answered in a way that
  // proves there is no API to log in to at this root (as opposed to a timeout,
  // which says nothing and must not disable the fallback).
  Future<(String?, bool)> _loginAt(String root) async {
    final response = await _apiRequest(_apiUri(root, 'api/auth/login'), method: 'POST', body: {'username': server.username, 'password': server.password});
    // no answer at all (timeout, refused connection): says nothing about
    // whether the server has an API, so another attempt may still succeed
    if (response == null) return (null, false);
    // a gateway failure is transient in the same way
    if (response.statusCode >= 500) {
      purerLog.warn(PurerLogCategory.network, 'OpenList 登录接口 status=${response.statusCode}（$root）');
      return (null, false);
    }
    if (response.statusCode != 200) {
      // 401/403/404/405 at a path that is not the API root: keep probing
      purerLog.debug(PurerLogCategory.network, '该路径没有 OpenList 接口 status=${response.statusCode}（$root）');
      return (null, true);
    }
    final answer = _apiAnswer(response);
    final data = answer?['data'];
    final token = data is Map ? data['token'] : null;
    if (token is String && token.isNotEmpty) return (token, true);
    // the API exists but refused the login (not an administrator, tokens off)
    _logApiFailure('登录', response, answer);
    return (null, true);
  }

  Uri _apiUri(String root, String endpoint) {
    final normalized = root == '/' ? '' : root;
    return baseUri.replace(path: '$normalized/$endpoint', query: null, fragment: null);
  }

  // Completes a move the WebDAV layer could not (or did not actually) perform.
  // Returns whether the source is known to have left its old path.
  //
  // A WebDAV MOVE is not atomic: the drive it runs on copies the file first and
  // removes the source afterwards, so a failed MOVE may leave the destination
  // written with only the old copy behind. When that is what happened, the work
  // left is deleting the old copy.
  Future<bool> _moveViaOpenListApi(Uri sourceUrl, Uri destinationUrl) async {
    final login = await _openListLogin();
    if (login == null) return false;
    final (token, root) = login;
    final sourcePath = _apiPathOf(sourceUrl);
    final destinationPath = _apiPathOf(destinationUrl);
    final sourceDir = _apiDirOf(sourcePath);
    final destinationDir = _apiDirOf(destinationPath);
    final sourceName = _apiNameOf(sourcePath);
    final destinationName = _apiNameOf(destinationPath);
    if (sourceName.isEmpty || destinationName.isEmpty) return false;

    var result = _ApiResult.failed;
    if (sourceDir == destinationDir) {
      // an in-place rename
      result = await _apiRename(sourcePath, destinationName, token, root);
    } else if (sourceName == destinationName) {
      result = await _apiMove(sourceDir, destinationDir, sourceName, token, root);
    } else {
      // the API move keeps the file name: move first, then rename there
      result = await _apiMove(sourceDir, destinationDir, sourceName, token, root);
      if (result == _ApiResult.ok) result = await _apiRename('$destinationDir/$sourceName', destinationName, token, root);
    }

    // A destination that is already taken means the WebDAV MOVE copied the
    // file and then failed to remove the source: the work left is deleting the
    // old copy. It is only done when the destination really holds a file, and
    // this path is never reached for a MOVE that was refused with "the name is
    // taken" (412), so a user's file at the destination is never mistaken for
    // the copy.
    if (result == _ApiResult.conflict) {
      final destinationExists = await _exists(destinationUrl);
      if (!destinationExists) return false;
      purerLog.info(PurerLogCategory.network, '目标已存在，删除移动后残留的源文件 ${PurerLog.redactUrl(sourceUrl.toString())}');
      try {
        await delete(sourceUrl.toString());
      } catch (error) {
        purerLog.warn(PurerLogCategory.network, '删除残留的源文件失败 error=$error');
        return false;
      }
      result = _ApiResult.ok;
    }
    if (result != _ApiResult.ok) return false;

    // The move may still run asynchronously on the server: give it a moment
    // before deciding, then trust the source path itself.
    var gone = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (!await _exists(sourceUrl)) {
        gone = true;
        break;
      }
      await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
    }
    if (!gone) return false;
    unawaited(_removeOpenListBackups(sourceUrl, token, root));
    return true;
  }

  // OpenList's WebDAV MOVE leaves `.openlist-backup-<uuid>` next to the source
  // when its rollback ran on a drive whose rename failed. They are the
  // server's own scratch folders (never user content), so a verified move
  // tidies them away instead of leaving them in a media folder.
  static final RegExp _openListBackupName = RegExp(r'^\.openlist-backup-[0-9a-fA-F-]{36}$');

  Future<void> _removeOpenListBackups(Uri sourceUrl, String token, String root) async {
    final folderPath = _apiDirOf(_apiPathOf(sourceUrl));
    final answer = _apiAnswer(
      await _apiRequest(_apiUri(root, 'api/fs/list'), method: 'POST', token: token, body: {
        'path': folderPath,
        'page': 1,
        'per_page': 200,
        'refresh': false,
      }),
    );
    final data = answer?['data'];
    final content = data is Map ? data['content'] : null;
    if (content is! List) return;
    for (final item in content) {
      if (item is! Map) continue;
      final name = item['name'];
      if (name is! String || !_openListBackupName.hasMatch(name)) continue;
      final deleted = _apiAnswer(
        await _apiRequest(_apiUri(root, 'api/fs/remove'), method: 'POST', token: token, body: {
          'dir': folderPath,
          'names': [name],
        }),
      );
      final code = deleted?['code'];
      purerLog.info(PurerLogCategory.network, '清理服务器移动残留的备份目录 $name code=$code');
    }
  }

  // parent of an API path, keeping the leading slash and dropping the last
  // segment; a top-level path has the root as its parent
  static String _apiDirOf(String path) {
    var value = path;
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    final index = value.lastIndexOf('/');
    return index <= 0 ? '/' : value.substring(0, index);
  }

  static String _apiNameOf(String path) {
    var value = path;
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    final index = value.lastIndexOf('/');
    return decodeCloudSegment(index < 0 ? value : value.substring(index + 1));
  }

  Future<_ApiResult> _apiMove(String sourceDir, String destinationDir, String name, String token, String root) async {
    final response = await _apiRequest(
      _apiUri(root, 'api/fs/move'),
      method: 'POST',
      token: token,
      body: {'src_dir': sourceDir, 'dst_dir': destinationDir, 'names': [name]},
    );
    final answer = _apiAnswer(response);
    if (answer?['code'] == 200) return _ApiResult.ok;
    // the destination is already there: either the file was moved by someone
    // else, or the failed MOVE copied it without removing the source
    if (answer?['code'] == 403) return _ApiResult.conflict;
    _logApiFailure('移动', response, answer);
    return _ApiResult.failed;
  }

  Future<_ApiResult> _apiRename(String path, String newName, String token, String root) async {
    final response = await _apiRequest(
      _apiUri(root, 'api/fs/rename'),
      method: 'POST',
      token: token,
      body: {'path': path, 'name': newName},
    );
    final answer = _apiAnswer(response);
    if (answer?['code'] == 200) return _ApiResult.ok;
    if (answer?['code'] == 403) return _ApiResult.conflict;
    _logApiFailure('重命名', response, answer);
    return _ApiResult.failed;
  }

  // uploads a whole file, used by the shared video thumbnail cache. A missing
  // parent collection is reported to the caller (404/409), which can create it
  // with `makeDirectory` and retry.
  Future<void> putBytes(String url, Uint8List bytes, {String contentType = 'application/octet-stream'}) {
    final requestUrl = resolve(url);
    final started = DateTime.now();
    final transfer = cloudTraffic.begin('PUT', requestUrl.toString());
    return _withRetry(() async {
          final request = http.Request('PUT', requestUrl)
            ..headers.addAll({
              ...requestHeaders,
              'Content-Type': contentType,
            })
            ..bodyBytes = bytes;
          final response = await _sendStreamed(request, _getTimeout);
          await _drainStream(response, _getTimeout);
          final status = response.statusCode;
          if (status >= 200 && status < 300) {
            cloudTraffic.addBytes(transfer, bytes.length);
            _log('PUT', requestUrl.toString(), status: status, bytes: bytes.length, elapsed: DateTime.now().difference(started));
            return;
          }
          // a transient server failure is worth the retry the wrapper provides
          if (status == 429 || (status >= 500 && status <= 504)) {
            throw _TransportError(
              HttpException('server error $status', uri: requestUrl),
              statusCode: status,
              retryAfter: _retryAfterOf(response),
            );
          }
          throw CloudException('上传失败', statusCode: status);
        })
        .catchError((Object error) {
          _log('PUT', requestUrl.toString(), bytes: bytes.length, elapsed: DateTime.now().difference(started), error: error);
          throw error;
        })
        .whenComplete(() => cloudTraffic.finish(transfer));
  }

  // creates a collection. WebDAV answers 405 when it already exists on many
  // servers, which is the desired state anyway.
  Future<void> makeDirectory(String url) {
    final requestUrl = resolve(url);
    final transfer = cloudTraffic.begin('MKCOL', requestUrl.toString());
    return _withRetry(() async {
      final request = http.Request('MKCOL', requestUrl)..headers.addAll(requestHeaders);
      final response = await _sendStreamed(request, _listTimeout);
      await _drainStream(response, _listTimeout);
      final status = response.statusCode;
      if ((status >= 200 && status < 300) || status == 405) {
        purerLog.debug(PurerLogCategory.network, 'MKCOL ${PurerLog.redactUrl(requestUrl.toString())} status=$status');
        return;
      }
      if (status == 429 || (status >= 500 && status <= 504)) {
        throw _TransportError(
          HttpException('server error $status', uri: requestUrl),
          statusCode: status,
          retryAfter: _retryAfterOf(response),
        );
      }
      throw CloudException('创建文件夹失败', statusCode: status);
    }).whenComplete(() => cloudTraffic.finish(transfer));
  }

  Future<String> _send(http.Request Function() build, {required String op, required String url, required Duration timeout}) {
    return _withRetry(() async {
      // listings have no progress of their own: the transfer is registered so
      // a multi-megabyte PROPFIND shows up (and completes) in the traffic view
      final transfer = cloudTraffic.begin(op, url);
      try {
        final response = await _exchange(build, timeout: timeout);
        cloudTraffic.addBytes(transfer, response.bodyBytes.length);
        return _decodeStatus(response);
      } finally {
        cloudTraffic.finish(transfer);
      }
    });
  }

  // sends one request (following redirects) and maps transport errors
  Future<http.Response> _exchange(http.Request Function() build, {required Duration timeout}) async {
    var request = build();
    // a WebDAV collection is often reached through a redirect (a trailing
    // slash, a load balancer); follow a few hops per attempt
    for (var hop = 0; ; hop++) {
      final streamed = await _sendStreamed(request, timeout);
      final body = await _drainStream(streamed, timeout);
      final response = http.Response.bytes(body, streamed.statusCode, request: request, headers: streamed.headers);
      final location = response.headers['location'];
      if (hop >= 5 || !_redirectStatuses.contains(response.statusCode) || location == null || location.isEmpty) {
        return response;
      }
      // a relative `Location` is relative to the request, not to the service
      // root (`resolve(location)` used the root and broke nested collections)
      final target = request.url.resolve(location);
      final sameOrigin = target.scheme == request.url.scheme && target.host == request.url.host && target.port == request.url.port;
      final headers = {...request.headers};
      if (!sameOrigin) {
        // never forward Basic auth to another host
        headers.removeWhere((key, _) => key.toLowerCase() == 'authorization');
      }
      request = http.Request(request.method, target)
        ..headers.addAll(headers)
        ..bodyBytes = request.bodyBytes;
    }
  }

  static String _decodeStatus(http.Response response) {
    // 429/5xx are worth the retry the wrapper provides instead of surfacing
    // as an unexpected response
    _throwIfRetryable(response.statusCode, response.request?.url ?? Uri(), response);
    switch (response.statusCode) {
      case 200:
      case 207:
        return _decodeBody(response);
      case 401:
        throw const CloudException('认证失败，请检查用户名和密码', statusCode: 401);
      case 403:
        throw const CloudException('没有访问权限', statusCode: 403);
      case 404:
        throw const CloudException('路径不存在，请检查地址（例如 AList 需要以 /dav 结尾）', statusCode: 404);
      case 405:
        throw const CloudException('该地址不是 WebDAV 服务，请检查地址（例如 AList 需要以 /dav 结尾）', statusCode: 405);
      default:
        throw CloudException('服务器返回了意外的响应（${response.statusCode}）', statusCode: response.statusCode);
    }
  }

  // Parses a large listing in a separate isolate.
  //
  // The closure is built in this static scope on purpose: `Isolate.run` sends
  // the closure together with the context object of the scope it was created
  // in. Inside `list` that context is shared with the local `build` function,
  // which captures `this` (and through it the HTTP client, with its sockets,
  // pools and pending futures), so on folders with a large listing the send
  // failed with `Illegal argument in isolate message: object is unsendable`.
  // Here the context only holds the string, the path and the base URI.
  static Future<List<CloudResource>> _parseOffThread(String body, String requestedPath, Uri base) {
    return Isolate.run(() => _parseMultiStatus(body, requestedPath, base));
  }

  // XML is UTF-8 unless it declares otherwise, but `http`'s `Response.body`
  // falls back to latin1 when the server omits a charset, which garbles any
  // non-ASCII name a server puts raw into its PROPFIND hrefs.
  static String _decodeBody(http.Response response) {
    final contentType = response.headers['content-type'] ?? '';
    final charset = RegExp(r'charset\s*=\s*"?([^;"\s]+)', caseSensitive: false).firstMatch(contentType)?.group(1)?.toLowerCase();
    if (charset != null && charset != 'utf-8' && charset != 'utf8') {
      final encoding = Encoding.getByName(charset);
      if (encoding != null) return encoding.decode(response.bodyBytes);
    }
    var text = utf8.decode(response.bodyBytes, allowMalformed: true);
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    return text;
  }

  // `package:xml` name matching is namespace-prefix sensitive
  // (`findAllElements('response')` does NOT match `<D:response>`),
  // so all lookups go through local-name comparisons.
  static Iterable<XmlElement> _childElements(XmlElement element, String localName) => element.childElements.where((e) => e.name.local == localName);

  static List<CloudResource> _parseMultiStatus(String body, String requestedPath, Uri base) {
    final resources = <CloudResource>[];
    final document = XmlDocument.parse(body);

    for (final response in document.descendantElements.where((e) => e.name.local == 'response')) {
      final hrefElement = _childElements(response, 'href').firstOrNull;
      if (hrefElement == null) continue;
      final href = hrefElement.innerText.trim();
      if (href.isEmpty) continue;

      final parsed = Uri.parse(href);
      final resolved = parsed.hasScheme ? parsed : base.resolveUri(parsed);
      // `Uri.path` keeps percent-encoding, so compare on the raw path
      final rawPath = resolved.path;
      final rawRequestedPath = requestedPath;
      if (rawPath == rawRequestedPath || '$rawPath/' == rawRequestedPath) continue;

      final prop = _findProp(response);
      final resourceType = prop == null ? null : _childElements(prop, 'resourcetype').firstOrNull;
      final isCollection = resourceType != null && _childElements(resourceType, 'collection').isNotEmpty;

      final mimeType = _text(prop, 'getcontenttype')?.split(';').first.trim();
      final sizeBytes = int.tryParse(_text(prop, 'getcontentlength') ?? '');
      final lastModified = _text(prop, 'getlastmodified');

      // last path segment, percent-decoded for display
      final trimmedRaw = rawPath.endsWith('/') ? rawPath.substring(0, rawPath.length - 1) : rawPath;
      final slash = trimmedRaw.lastIndexOf('/');
      final name = decodeCloudSegment(trimmedRaw.substring(slash + 1));
      if (name.isEmpty) continue;

      resources.add(
        CloudResource(
          url: resolved.toString(),
          name: name,
          isCollection: isCollection,
          mimeType: (mimeType != null && mimeType.isNotEmpty) ? mimeType : null,
          sizeBytes: sizeBytes,
          dateModifiedMillis: lastModified != null ? _tryParseHttpDate(lastModified) : null,
        ),
      );
    }

    resources.sort((a, b) {
      if (a.isCollection != b.isCollection) return a.isCollection ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return resources;
  }

  static XmlElement? _findProp(XmlElement response) {
    for (final propstat in _childElements(response, 'propstat')) {
      final status = _childElements(propstat, 'status').firstOrNull?.innerText ?? '';
      if (status.contains(' 200 ') || status.isEmpty) {
        final prop = _childElements(propstat, 'prop').firstOrNull;
        if (prop != null) return prop;
      }
    }
    // fall back to any `prop`
    return _childElements(response, 'prop').firstOrNull;
  }

  static String? _text(XmlElement? prop, String localName) {
    final element = prop == null ? null : _childElements(prop, localName).firstOrNull;
    final text = element?.innerText.trim();
    return (text == null || text.isEmpty) ? null : text;
  }

  static int? _tryParseHttpDate(String value) {
    try {
      return HttpDate.parse(value).millisecondsSinceEpoch;
    } catch (_) {
      try {
        return DateTime.parse(value).millisecondsSinceEpoch;
      } catch (_) {
        return null;
      }
    }
  }
}
