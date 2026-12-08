import 'dart:convert';

import 'package:equatable/equatable.dart';

// Which backend a configured service uses. WebDAV is the original protocol;
// 115 and UC are native clients that talk to the provider's own API, so the
// app no longer needs an OpenList server in between.
enum CloudServerType {
  webDav('webdav', 'WebDAV'),
  pan115('115', '115'),
  uc('uc', 'UC');

  // stable value stored in the preferences
  final String key;
  // short label shown in the service list and the editor
  final String label;

  new(this.key, this.label);

  static CloudServerType fromKey(String? value) {
    for (final type in values) {
      if (type.key == value) return type;
    }
    return webDav;
  }
}

// A configured remote service.
//
// The `url` of a WebDAV service is the collection the user typed. The native
// backends address their account root instead, so they store a synthetic
// scheme (`purer115://<server id>/`, `pureruc://<server id>/`) and everything
// above them (folder keys, cache mirroring, playback bookkeeping) keeps
// working on plain URLs. The path below that base is the folder path inside
// the account, percent-encoded like a WebDAV path.
class CloudServer extends Equatable {
  final String id;
  final String name;
  final CloudServerType type;

  // full `http(s)://` URL of the collection (WebDAV only)
  final String url;

  final String username;
  final String password;
  // session cookie of a native backend (115: UID/CID/SEID/KID, UC: the
  // pc-api cookie); empty for WebDAV
  final String cookie;

  final bool ignoreTlsErrors;

  // Folder the shared thumbnail cache mirrors this account under, chosen once
  // (see `CloudMediaCache.mirrorRootName`) and then stored. Deriving it from
  // the account list every time made it change when another account of the same
  // kind was added or removed, which orphaned every frame already written.
  // Empty for a WebDAV service and for an account that has not used the shared
  // cache yet.
  final String mirrorRoot;

  // base URL of a native backend: identifies the account, and its path is the
  // folder path inside that account
  static String nativeBaseUrl(CloudServerType type, String id) => switch (type) {
    CloudServerType.webDav => '',
    CloudServerType.pan115 => 'purer115://${Uri.encodeComponent(id)}/',
    CloudServerType.uc => 'pureruc://${Uri.encodeComponent(id)}/',
  };

  new({
    required this.id,
    required this.name,
    this.type = CloudServerType.webDav,
    String url = '',
    this.username = '',
    this.password = '',
    this.cookie = '',
    this.ignoreTlsErrors = false,
    this.mirrorRoot = '',
  }) : url = type == CloudServerType.webDav ? url : nativeBaseUrl(type, id);

  @override
  List<Object?> get props => [id, name, type, url, username, password, cookie, ignoreTlsErrors, mirrorRoot];

  Uri? get uri => Uri.tryParse(url);

  String get host => uri?.host ?? '';

  // the stored URL of a native service identifies the account but is not
  // something to show (or to name a cache mirror after): an unnamed account
  // falls back to its kind
  String get displayName => name.isNotEmpty ? name : (isWebDav && url.isNotEmpty ? url : type.label);

  bool get isWebDav => type == CloudServerType.webDav;

  // the description the editor and the header show next to the name
  String get typeLabel => type.label;

  CloudServer copyWith({
    String? id,
    String? name,
    CloudServerType? type,
    String? url,
    String? username,
    String? password,
    String? cookie,
    bool? ignoreTlsErrors,
    String? mirrorRoot,
  }) {
    return CloudServer(
      id: id ?? this.id,
      name: name ?? this.name,
      type: type ?? this.type,
      url: url ?? this.url,
      username: username ?? this.username,
      password: password ?? this.password,
      cookie: cookie ?? this.cookie,
      ignoreTlsErrors: ignoreTlsErrors ?? this.ignoreTlsErrors,
      mirrorRoot: mirrorRoot ?? this.mirrorRoot,
    );
  }

  Map<String, Object?> toJsonMap() => {
    'id': id,
    'name': name,
    'type': type.key,
    'url': url,
    'username': username,
    'password': password,
    'cookie': cookie,
    'ignoreTlsErrors': ignoreTlsErrors,
    if (mirrorRoot.isNotEmpty) 'mirrorRoot': mirrorRoot,
  };

  String toJsonString() => jsonEncode(toJsonMap());

  static CloudServer? fromJsonString(String? jsonString) {
    if (jsonString == null || jsonString.isEmpty) return null;
    try {
      final jsonMap = jsonDecode(jsonString);
      if (jsonMap is Map) {
        final url = jsonMap['url'] as String?;
        // SMB services were removed: don't keep offering one that the app can
        // no longer open.
        if (jsonMap['type'] == 'smb' || (url != null && url.startsWith('smb://'))) return null;
        final type = CloudServerType.fromKey(jsonMap['type'] as String?);
        final id = (jsonMap['id'] as String?) ?? url;
        if (id == null || id.isEmpty) return null;
        if (type == CloudServerType.webDav && (url == null || url.isEmpty)) return null;
        return CloudServer(
          id: id,
          name: (jsonMap['name'] as String?) ?? '',
          type: type,
          url: url ?? '',
          username: (jsonMap['username'] as String?) ?? '',
          password: (jsonMap['password'] as String?) ?? '',
          cookie: (jsonMap['cookie'] as String?) ?? '',
          ignoreTlsErrors: (jsonMap['ignoreTlsErrors'] as bool?) ?? false,
          mirrorRoot: (jsonMap['mirrorRoot'] as String?) ?? '',
        );
      }
    } catch (_) {
      // ignore malformed entry
    }
    return null;
  }
}
