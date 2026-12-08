import 'package:purer/model/settings/settings.dart';
import 'package:flutter/foundation.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/media/cloud_stream_proxy.dart';
import 'package:purer/services/media/pan115_client.dart';
import 'package:purer/services/media/uc_client.dart';
import 'package:purer/services/media/webdav_client.dart';

// resolves the cloud service config owning a given URL and caches clients.
class CloudRegistry {
  final Map<String, (CloudServer, CloudClient)> _clients = {};

  static String _normalizeBase(String url) => url.endsWith('/') ? url : '$url/';

  CloudServer? serverForUrl(String url) {
    CloudServer? best;
    for (final server in settings.cloudServers) {
      final base = _normalizeBase(server.url);
      if (url == server.url || url.startsWith(base)) {
        if (best == null || base.length > _normalizeBase(best.url).length) {
          best = server;
        }
      }
    }
    return best;
  }

  CloudClient? clientForUrl(String url) => clientForServer(serverForUrl(url));

  // URL handed to consumers we do not control (e.g. the video backend streaming
  // the file itself): for WebDAV the credentials are embedded in the URL, for a
  // native service the provider's temporary direct link is resolved.
  Future<String> playbackUrl(String url) async {
    final server = serverForUrl(url);
    if (server == null) return url;
    if (!server.isWebDav) return (await playbackSource(url)).url;
    // WebDAV: the credentials travel in the URL, which the player parses itself
    if (server.username.isEmpty) return url;
    final uri = Uri.parse(url);
    if (uri.userInfo.isNotEmpty) return url;
    return uri.replace(userInfo: '${Uri.encodeComponent(server.username)}:${Uri.encodeComponent(server.password)}').toString();
  }

  // like `playbackUrl`, but also returns the HTTP headers the consumer must
  // send along (Basic auth for WebDAV, Referer/User-Agent for a native CDN
  // link). The native video player goes through this, so it does not have to
  // parse credentials out of the URL.
  //
  // A native service needs the provider's API to hand out a link. If that
  // fails — 115 already returns files and pictures without it, so the account
  // itself works — the caller still gets a URL and no headers, so a thumbnail
  // attempt or a save reports the failure where the user asked for it instead
  // of a folder refusing to open.
  Future<CloudPlaybackSource> playbackSource(String url) async {
    final server = serverForUrl(url);
    if (server == null) return CloudPlaybackSource(url);
    final client = clientForServer(server);
    if (client == null) return CloudPlaybackSource(url);
    if (!server.isWebDav) {
      try {
        return await client.playbackSource(url);
      } catch (error) {
        purerLog.warn(PurerLogCategory.network, '获取直链失败 ${PurerLog.redactUrl(url)} error=$error');
        rethrow;
      }
    }
    return CloudPlaybackSource(url, headers: client.requestHeaders);
  }

  CloudClient? clientForServer(CloudServer? server) {
    if (server == null) return null;
    final cached = _clients[server.id];
    if (cached != null) {
      final (cachedServer, client) = cached;
      // reuse only if the connection-relevant config is unchanged
      if (cachedServer == server) {
        return client;
      }
      client.close();
    }
    CloudClient? client = createClient(server, onCookie: (cookie) => _persistCookie(server.id, cookie));
    if (client == null) return null;
    _clients[server.id] = (server, client);
    purerLog.info(PurerLogCategory.network, '连接服务 ${server.displayName} (${server.typeLabel} ${PurerLog.redactUrl(server.url)})');
    return client;
  }

  // A native backend may rotate its session cookie; storing the newest one
  // keeps a long session alive and lets a later launch reuse it. Only a
  // changed value is written (the store notifies on every write).
  void _persistCookie(String serverId, String cookie) {
    for (final server in settings.cloudServers) {
      if (server.id != serverId) continue;
      if (server.cookie == cookie) return;
      final updated = server.copyWith(cookie: cookie);
      settings.updateCloudServer(updated);
      // the client already holds the new cookie; keep the cache entry in step
      // with the stored config so a rotation does not make `clientForServer`
      // consider the config changed and rebuild (and reopen) the connection on
      // every answer (UC rotates its cookie almost per request)
      final cached = _clients[serverId];
      if (cached != null) _clients[serverId] = (updated, cached.$2);
      purerLog.debug(PurerLogCategory.network, '更新 ${server.displayName} 的登录 Cookie');
      return;
    }
  }

  // builds the backend of a service. Native services get their own client;
  // shared code that only knows `CloudClient` works unchanged with both. Null
  // when the service is not usable (a native account is browse-only, so it is
  // never a shared cache destination; see `CloudMediaCache`).
  static CloudClient? createClient(CloudServer server, {void Function(String cookie)? onCookie}) => switch (server.type) {
    CloudServerType.webDav => WebDavClient(server),
    CloudServerType.pan115 => Pan115Client(server, onCookie: onCookie),
    CloudServerType.uc => UcClient(server, onCookie: onCookie),
  };

  // closes the client of a service that was removed or edited, so its
  // connection pool does not outlive the configuration
  void closeServer(String serverId) {
    _clients.remove(serverId)?.$2.close();
  }

  // The service disappeared entirely (it was removed): nothing about it may be
  // answered from memory any more, including the refusals its last requests
  // produced.
  void forgetServer(String serverId) {
    closeServer(serverId);
    cloudImageLoader.clearHealth(serverId: serverId);
    cloudStreamProxy.forgetServer(serverId);
  }

  // verifies a configuration without registering a client in the cache: a test
  // of a not-yet-saved service must not leave a connection behind
  Future<void> testConnection(CloudServer server) async {
    final client = createClient(server);
    if (client == null) throw const CloudException('该服务不支持此操作');
    try {
      await client.testConnection();
    } finally {
      client.close();
    }
  }

  // registers a client built outside the registry (the tests point the native
  // clients at a local fake)
  @visibleForTesting
  void setClientForTest(String serverId, CloudClient client) {
    _clients.remove(serverId)?.$2.close();
    final server = settings.cloudServers.firstWhere((s) => s.id == serverId);
    _clients[serverId] = (server, client);
  }

  @visibleForTesting
  void removeClientForTest(String serverId) {
    _clients.remove(serverId)?.$2.close();
  }

  // forgets the cached metadata of one path (after a move, rename or delete),
  // so a later request resolves the new location instead of reusing the old
  void invalidate(String url) {
    clientForUrl(url)?.invalidate(url);
  }

  // forgets only the resolved direct link of a path, for the video proxy's
  // re-resolve after the CDN refused the cached one
  void invalidatePlaybackLink(String url) {
    clientForUrl(url)?.invalidatePlaybackLink(url);
  }
}

final cloudRegistry = CloudRegistry();
