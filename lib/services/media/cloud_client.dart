import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:purer/model/source/cloud/cloud_resource.dart';

class CloudException implements Exception {
  final String message;
  final int? statusCode;

  const new(this.message, {this.statusCode});

  bool get isAuthError => statusCode == 401 || statusCode == 403;

  @override
  String toString() => 'CloudException($statusCode): $message';
}

// thrown when a transfer is dropped because nobody wants it any more (the
// folder was left) or because it exceeded its budget
class CloudAbortException implements Exception {
  const new();
}

// lets the caller drop a transfer that is no longer useful, so its connection
// and bandwidth are freed for the next listing instead of being held for as
// long as the transfer keeps receiving data
class CloudAbort {
  bool _aborted = false;

  bool get aborted => _aborted;

  void abort() => _aborted = true;
}

// A user facing, Simplified Chinese description of a cloud failure. The
// backends throw localized messages themselves; this also maps the status codes
// of generic wrappers and the few non-cloud errors that can reach the UI.
String cloudErrorText(Object error) {
  if (error is CloudException) {
    final status = error.statusCode;
    // An auth failure is the one case where the backend knows more than the
    // status code: it knows which service answered and what its own answer
    // means. 115 and UC have no username/password fields at all, so advising
    // the user to check them would be actively wrong for those accounts; their
    // messages ("115 登录失效，请重新登录") are already localized and specific.
    // WebDAV fills both codes with the same wording used as the fallback here,
    // so preferring the message costs it nothing.
    if (status == 401 || status == 403) {
      if (error.message.isNotEmpty) return error.message;
      return status == 401 ? '认证失败，请检查用户名和密码' : '没有访问权限';
    }
    return switch (status) {
      404 => '路径不存在，请检查地址',
      405 => '该地址不是 WebDAV 服务，请检查地址',
      408 => '服务器响应超时',
      429 => '服务器限流，请稍后再试',
      final s? when s >= 500 => '服务器错误（$s）',
      _ => error.message.isEmpty ? '请求失败' : error.message,
    };
  }
  if (error is TimeoutException) return '服务器响应超时';
  if (error is SocketException) return '连接失败：${error.message}';
  return '$error';
}

// common contract implemented by every remote service backend (WebDAV, 115,
// UC). URLs are the ones the backend itself lists or the app built from them,
// so callers never need to know which protocol is behind a service.
abstract class CloudClient {
  // headers a consumer must send to fetch a resource directly from this
  // backend (e.g. WebDAV Basic auth). A backend whose files live behind a
  // temporary signed link returns none: consumers must ask for a playback
  // source instead (`CloudRegistry.playbackSource`).
  Map<String, String> get requestHeaders;

  // URL a consumer we do not control (the video backend, the system downloader)
  // must open for `url`, plus the headers it has to send. WebDAV just returns
  // the URL; a native backend resolves the provider's temporary direct link.
  Future<CloudPlaybackSource> playbackSource(String url);

  // lists the entries of a folder
  Future<List<CloudResource>> list(String url);

  // reads a whole file. `abort` lets the caller drop the transfer when the
  // entry is no longer on screen. `onProgress` receives the bytes received so
  // far and the expected total when the server announces one, which is what
  // lets the viewer show a real progress ring instead of an endless spinner on
  // a large original.
  Future<Uint8List> getBytes(
    String url, {
    CloudAbort? abort,
    void Function(int cumulativeBytes, int? totalBytes)? onProgress,
  });

  // reads an absolute URL this backends serves, without asking it for the
  // entry again: the shared thumbnail cache stores plain URLs and fetches them
  // back, and on a native service the account may be the cache's own host
  Future<Uint8List> downloadUrl(String url, {Map<String, String> headers = const {}, CloudAbort? abort});

  // deletes a file, or a folder and everything it contains
  Future<void> delete(String url);

  // moves a file, or a folder and everything it contains. A rename is a move
  // inside the same parent.
  Future<void> move(String fromUrl, String toUrl, {bool overwrite = false});

  // Moves several files at once. The shared thumbnail cache renames a whole
  // folder's mirror this way, and a backend that checks the destination itself
  // (115 and UC have to: they rename a colliding move to `name(1)` silently)
  // can then list that destination folder once instead of once per file.
  // The default implementation is the per-file loop every backend used to run.
  Future<void> moveMany(List<(String, String)> moves, {bool overwrite = false}) async {
    for (final (from, to) in moves) {
      await move(from, to, overwrite: overwrite);
    }
  }

  // creates a folder and its missing parents. Already existing levels are not
  // an error (the desired state is reached). A backend without write support
  // reports 501 so the shared cache can tell "cannot host it" from "failed".
  Future<void> makeDirectory(String url);

  // uploads a whole file, replacing an existing one. Used by the shared
  // thumbnail cache, whose files are small (a frame or a sprite sheet).
  Future<void> putBytes(String url, Uint8List bytes, {String contentType = 'application/octet-stream'});

  // whether this backend can host the shared thumbnail cache, which needs to
  // create folders and upload files
  bool get canWrite;

  // verifies that the server can be reached and browsed
  Future<void> testConnection();

  // forgets anything cached about a path that was moved/renamed/deleted
  // outside this client (e.g. a resolved direct link)
  void invalidate(String url);

  // forgets only the resolved direct link of a path. The video proxy calls this
  // before asking again after the CDN refused the link: the link cache inside
  // the client outlives the proxy's own TTL, so without it the "fresh" resolve
  // handed back the same rejected URL. Listing caches are kept.
  void invalidatePlaybackLink(String url) => invalidate(url);

  // makes a folder URL addressable right away. WebDAV needs nothing; a native
  // backend maps the path to an account id, and after a restart that id is
  // recovered from the parent's listing before the first call.
  Future<void> primeFolder(String url);

  void close();
}

// A direct link resolved at call time, together with the headers it needs.
class CloudPlaybackSource {
  final String url;
  final Map<String, String> headers;

  const new(this.url, {this.headers = const {}});
}
