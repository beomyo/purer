import 'dart:async';

import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/common/cloud_registry.dart';
import 'package:purer/services/media/cloud_client.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:purer/widgets/common/action_mixins/feedback.dart';
import 'package:purer/widgets/common/basic/scaffold.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:material_ui/material_ui.dart';

class CloudServerEditPage extends StatefulWidget {
  static const routeName = '/cloud/server';

  final CloudServer? server;

  // kind preselected for a new service (the "add service" menu already asked)
  final CloudServerType? initialType;

  const new({super.key, this.server, this.initialType});

  @override
  State<CloudServerEditPage> createState() => _CloudServerEditPageState();
}

class _CloudServerEditPageState extends State<CloudServerEditPage> with FeedbackMixin {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _urlController;
  late final TextEditingController _usernameController;
  late final TextEditingController _passwordController;
  late final TextEditingController _cookieController;
  late CloudServerType _type;
  late bool _ignoreTlsErrors;
  bool _obscurePassword = true;
  bool _obscureCookie = true;
  // the test opens a connection and can take seconds: a second tap used to
  // start another one
  bool _testing = false;

  bool get _isEditing => widget.server != null;

  // Defaults applied when a new WebDAV service is saved with empty fields, so
  // the local OpenList/AList setup that most users of this app run can be added
  // with a single tap on save. Existing services are never patched: emptying a
  // field there means the user wants it empty.
  static const _defaultWebDavUrl = 'http://127.0.0.1:5244/dav';
  static const _defaultWebDavName = 'OpenList';

  // Credentials are never prefilled: a hard-coded password in the source is a
  // secret in the repository and would be saved into every new service.
  void _fillWebDavDefaults() {
    if (_isEditing) return;
    if (_urlController.text.trim().isEmpty) _urlController.text = _defaultWebDavUrl;
    if (_nameController.text.trim().isEmpty) _nameController.text = _defaultWebDavName;
  }

  @override
  void initState() {
    super.initState();
    final server = widget.server;
    _type = server?.type ?? widget.initialType ?? CloudServerType.webDav;
    _nameController = TextEditingController(text: server?.name ?? '');
    // a native service has no user typed URL: it addresses its account root
    _urlController = TextEditingController(text: server == null || server.isWebDav ? (server?.url ?? '') : '');
    _usernameController = TextEditingController(text: server?.username ?? '');
    _passwordController = TextEditingController(text: server?.password ?? '');
    _cookieController = TextEditingController(text: server?.cookie ?? '');
    _ignoreTlsErrors = server?.ignoreTlsErrors ?? false;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _cookieController.dispose();
    super.dispose();
  }

  CloudServer _buildServer() {
    final server = widget.server;
    return CloudServer(
      id: server?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
      name: _nameController.text.trim(),
      type: _type,
      url: _type == CloudServerType.webDav ? _urlController.text.trim() : '',
      username: _type == CloudServerType.webDav ? _usernameController.text : '',
      password: _type == CloudServerType.webDav ? _passwordController.text : '',
      cookie: _type == CloudServerType.webDav ? '' : _cookieController.text.trim(),
      ignoreTlsErrors: _ignoreTlsErrors,
    );
  }

  String _title(BuildContext context) {
    final l10n = context.l10n;
    if (_isEditing) return l10n.webdavEditServer;
    // the kind was already picked in the "add service" menu
    if (widget.initialType != null) {
      return switch (_type) {
        CloudServerType.webDav => l10n.cloudAddWebDav,
        CloudServerType.pan115 => l10n.cloudAdd115,
        CloudServerType.uc => l10n.cloudAddUc,
      };
    }
    return switch (_type) {
      CloudServerType.webDav => l10n.cloudAddWebDav,
      CloudServerType.pan115 => l10n.cloudAdd115,
      CloudServerType.uc => l10n.cloudAddUc,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isWebDav = _type == CloudServerType.webDav;
    return PurerScaffold(
      appBar: AppBar(
        title: Text(_title(context)),
        actions: [
          TextButton(
            onPressed: () => unawaited(_save()),
            child: Text(l10n.webdavActionSave),
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // a new service can be any of the supported kinds; editing one
            // keeps its kind, because the fields below describe it. When the
            // kind was picked in the add menu it is still switchable here.
            if (!_isEditing) ...[
              SegmentedButton<CloudServerType>(
                segments: [
                  ButtonSegment(value: CloudServerType.webDav, label: Text(CloudServerType.webDav.label)),
                  ButtonSegment(value: CloudServerType.pan115, label: Text(CloudServerType.pan115.label)),
                  ButtonSegment(value: CloudServerType.uc, label: Text(CloudServerType.uc.label)),
                ],
                selected: {_type},
                onSelectionChanged: (selection) => setState(() => _type = selection.first),
              ),
              const SizedBox(height: 16),
            ],
            TextFormField(
              controller: _nameController,
              decoration: InputDecoration(
                labelText: l10n.webdavServerName,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            if (isWebDav) ...[
              TextFormField(
                controller: _urlController,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: l10n.cloudServerAddress,
                  hintText: 'https://host:port/dav/',
                  border: const OutlineInputBorder(),
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (text.isEmpty) return l10n.cloudServerAddressInvalid;
                  final uri = Uri.tryParse(text);
                  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
                    return l10n.cloudServerAddressInvalid;
                  }
                  return null;
                },
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _usernameController,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: l10n.webdavUsername,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _passwordController,
                obscureText: _obscurePassword,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: l10n.webdavPassword,
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscurePassword ? l10n.cloudShowPassword : l10n.cloudHidePassword,
                    icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                  ),
                ),
              ),
            ] else ...[
              TextFormField(
                controller: _cookieController,
                obscureText: _obscureCookie,
                autocorrect: false,
                enableSuggestions: false,
                minLines: 3,
                maxLines: 6,
                keyboardType: TextInputType.multiline,
                decoration: InputDecoration(
                  labelText: l10n.cloudCookie,
                  helperText: l10n.cloudCookieHint,
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscureCookie ? l10n.cloudShowPassword : l10n.cloudHidePassword,
                    icon: Icon(_obscureCookie ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    onPressed: () => setState(() => _obscureCookie = !_obscureCookie),
                  ),
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (_type == CloudServerType.webDav) return null;
                  if (text.isEmpty || !text.contains('=')) return l10n.cloudCookieRequired;
                  return null;
                },
              ),
              const SizedBox(height: 8),
              Text(
                l10n.cloudNativeSignInHint,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _ignoreTlsErrors,
              title: Text(l10n.webdavIgnoreTlsErrors),
              onChanged: (value) => setState(() => _ignoreTlsErrors = value),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _testing ? null : _testConnection,
              icon: _testing ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.wifi_tethering),
              label: Text(l10n.webdavTestConnection),
            ),
          ],
        ),
      ),
    );
  }

  // Fills in the scheme a bare host is missing: `host:5244/dav` is what users
  // type most often, and testing it used to fail validation for that alone.
  String _normalizedUrl() {
    var text = _urlController.text.trim();
    if (text.isEmpty) return text;
    final lower = text.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      text = 'https://$text';
      _urlController.text = text;
    }
    return text;
  }

  Future<void> _testConnection() async {
    if (_testing) return;
    if (_type == CloudServerType.webDav) _normalizedUrl();
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.of(context);
    final server = _buildServer();
    setState(() => _testing = true);
    try {
      await cloudRegistry.testConnection(server);
      if (!mounted) return;
      showFeedbackWithMessenger(context, messenger, FeedbackType.info, l10n.webdavTestConnectionSuccess);
    } catch (error) {
      if (!mounted) return;
      final message = error is CloudException ? error.message : error;
      showFeedbackWithMessenger(context, messenger, FeedbackType.warn, '${l10n.webdavTestConnectionFailure} $message');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    // fill the defaults before validating: saving an empty WebDAV form is a
    // normal action, not a validation error
    if (_type == CloudServerType.webDav) _fillWebDavDefaults();
    if (!(_formKey.currentState?.validate() ?? false)) return;
    var server = _buildServer();
    if (_isEditing) {
      final previous = widget.server;
      // The shared cache mirrors a native account under its display name, so a
      // rename would orphan every cached frame. Move the mirror first (while
      // the old name still resolves), then store the new configuration.
      if (previous != null && !previous.isWebDav && !server.isWebDav && previous.displayName != server.displayName) {
        await cloudMediaCache.renameAccountMirror(previous.displayName, server.displayName, fromRoot: previous.mirrorRoot);
      }
      // the account is mirrored under the name it now has, whatever the stored
      // root was before
      if (!server.isWebDav) server = server.copyWith(mirrorRoot: server.name.trim());
      // drop the pooled connections and mirror listings of the old
      // configuration, so the new URL/credentials apply immediately
      cloudRegistry.closeServer(server.id);
      // and the failures the old account produced: without this, every picture
      // that answered 401 stays refused for up to ten minutes after a login
      // that just succeeded
      cloudImageLoader.clearHealth(serverId: server.id);
      cloudMediaCache.reset();
      settings.updateCloudServer(server);
    } else {
      settings.addCloudServer(server);
    }
    if (!mounted) return;
    Navigator.pop(context);
  }
}
