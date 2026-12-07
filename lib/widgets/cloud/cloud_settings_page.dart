import 'dart:async';
import 'dart:math' as math;

import 'package:purer/model/settings/modules/cloud.dart';
import 'package:purer/model/settings/settings.dart';
import 'package:purer/model/source/cloud/cloud_server.dart';
import 'package:purer/services/log/purer_log.dart';
import 'package:purer/services/media/cloud_disk_cache.dart';
import 'package:purer/services/media/cloud_fetch_service.dart';
import 'package:purer/services/media/cloud_media_cache.dart';
import 'package:purer/services/media/cloud_thumbnail_scraper.dart';
import 'package:purer/theme/icons.dart';
import 'package:purer/utils/file_utils.dart';
import 'package:purer/widgets/cloud/cloud_folder_display.dart';
import 'package:purer/widgets/cloud/cloud_folder_picker.dart';
import 'package:purer/widgets/cloud/cloud_log_page.dart';
import 'package:purer/widgets/cloud/cloud_scrape_page.dart';
import 'package:purer/widgets/common/action_mixins/feedback.dart';
import 'package:purer/widgets/common/basic/info_tooltip.dart';
import 'package:purer/widgets/common/basic/scaffold.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:purer/widgets/dialogs/destructive_confirm.dart';
import 'package:purer_model/purer_model.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class CloudSettingsPage extends StatelessWidget {
  static const routeName = '/settings';

  const new({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<Settings>();
    final l10n = context.l10n;
    final themeBrightnessLabel = switch (settings.themeBrightness) {
      PurerThemeBrightness.system => l10n.settingsSystemDefault,
      PurerThemeBrightness.light => l10n.themeBrightnessLight,
      PurerThemeBrightness.dark => l10n.themeBrightnessDark,
      PurerThemeBrightness.black => l10n.themeBrightnessBlack,
    };
    final resumptionLabel = switch (settings.videoResumptionMode) {
      VideoResumptionMode.never => l10n.videoResumptionModeNever,
      VideoResumptionMode.ask => l10n.settingsAskEverytime,
      VideoResumptionMode.always => l10n.videoResumptionModeAlways,
    };
    // the mirror folder name of the 115/UC accounts: it is part of the remote
    // path, so it is shown (not edited) next to the cache folder
    final mirrorDirectory = _mirrorDirectoryName();

    return PurerScaffold(
      appBar: AppBar(
        title: Text(l10n.settingsPageTitle),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          // tablets: a full width list stretches every control across the whole
          // screen; the settings keep a readable column, centred instead
          final side = math.max(0.0, (constraints.maxWidth - 720) / 2);
          return ListView(
            // clear the system navigation bar/gesture area
            padding: EdgeInsets.fromLTRB(side, 0, side, 24 + MediaQuery.paddingOf(context).bottom),
            children: [
              // the section is about the look of the app, not about the theme
              // mode: repeating the first row's title here read like a duplicate
              _SectionHeader(text: l10n.settingsAppearanceSection),
              ListTile(
                leading: const Icon(Icons.brightness_6_outlined),
                title: Text(l10n.settingsThemeBrightnessTile),
                subtitle: Text(themeBrightnessLabel),
                onTap: () => _pickThemeBrightness(context),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.palette_outlined),
                title: Text(l10n.settingsThemeEnableDynamicColor),
                value: settings.enableDynamicColor,
                onChanged: (value) => settings.enableDynamicColor = value,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.fullscreen),
                title: _titleWithInfo(l10n.settingsFullScreen, l10n.settingsFullScreenDescription),
                value: settings.hideSystemStatusBar,
                onChanged: (value) => settings.hideSystemStatusBar = value,
              ),
              const Divider(),
              // "播放行为" covers resumption, long-press speed, the title and
              // decoding; the old header repeated the resumption row verbatim
              _SectionHeader(text: l10n.settingsPlaybackSection),
              ListTile(
                leading: const Icon(Icons.play_circle_outline),
                title: Text(l10n.settingsVideoResumptionModeTile),
                subtitle: Text(resumptionLabel),
                onTap: () => _pickResumptionMode(context),
              ),
              ListTile(
                leading: const Icon(Icons.speed),
                title: Text(l10n.settingsVideoLongPressSpeed),
                subtitle: Text('${settings.videoLongPressSpeed}x'),
                onTap: () => _pickLongPressSpeed(context),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.text_fields),
                // "文件名滚动" was the same string the view options sheet used
                // for the mosaic-only switch: turning this one off left the
                // mosaic names scrolling, so it looked broken
                title: _titleWithInfo(l10n.cloudVideoTitleScrollSetting, l10n.cloudVideoTitleScrollDescription),
                value: settings.cloudVideoTitleScroll,
                onChanged: (value) => settings.cloudVideoTitleScroll = value,
              ),
              ListTile(
                leading: const Icon(Icons.videocam_outlined),
                title: Text(l10n.settingsVideoDecode),
                subtitle: Text(_decodeLabel(context, settings.videoHardwareAcceleration)),
                onTap: () => _pickVideoDecode(context),
              ),
              const Divider(),
              // thumbnails and scraping belong together: the cache is what makes a
              // later scrape skip a video, and both live on the same settings page
              _SectionHeader(text: l10n.cloudThumbnailCacheAndScrapeSection),
              // browsing without thumbnails downloads nothing until a file is
              // opened: the option that a metered connection or a huge folder
              // needs. Its explanation is too important to hide behind the "i"
              SwitchListTile(
                secondary: const Icon(Icons.image_outlined),
                title: Text(l10n.cloudShowThumbnails),
                subtitle: _description(context, l10n.cloudShowThumbnailsDescription),
                value: settings.cloudShowThumbnails,
                onChanged: (value) => settings.cloudShowThumbnails = value,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.movie_outlined),
                title: _titleWithInfo(l10n.cloudShowVideoThumbnails, l10n.cloudShowVideoThumbnailsDescription),
                value: settings.cloudVideoThumbnails,
                onChanged: (value) => settings.cloudVideoThumbnails = value,
              ),
              // the caveat that 115 cannot host the cache (its upload is a
              // separate protocol) decides whether this can be turned on at all,
              // so it belongs on the row instead of in the "i" bubble
              SwitchListTile(
                secondary: const Icon(Icons.cloud_upload_outlined),
                title: Text(l10n.cloudThumbnailCacheEnable),
                subtitle: _description(context, l10n.cloudThumbnailCacheEnableDescription),
                value: settings.cloudThumbnailCacheEnabled,
                onChanged: (value) async {
                  if (!value) {
                    settings.cloudThumbnailCacheEnabled = false;
                    return;
                  }
                  if (settings.cloudThumbnailCacheConfigured) {
                    settings.cloudThumbnailCacheEnabled = true;
                    return;
                  }
                  // enabling for the first time: choose the destination folder,
                  // and stay disabled if the picker is dismissed
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                  if (context.mounted) await _pickCacheFolder(context);
                },
              ),
              if (settings.cloudThumbnailCacheEnabled) ...[
                ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(l10n.cloudThumbnailCacheFolder),
                  subtitle: Text(_cacheFolderText(context)),
                  onTap: () => _pickCacheFolder(context),
                ),
                // the folder the mirror is written into inside the cache
                // folder: the desktop scrapers use the same name, and a name
                // that differs means the two sides never share a frame
                if (mirrorDirectory != null)
                  ListTile(
                    leading: const Icon(Icons.account_tree_outlined),
                    title: _titleWithInfo(l10n.cloudThumbnailCacheMirrorDirectory, l10n.cloudThumbnailCacheMirrorDirectoryDescription),
                    subtitle: Text(l10n.cloudThumbnailCacheMirrorDirectoryValue(mirrorDirectory)),
                  ),
              ],
              // 115/UC browsing shows what the shared cache already holds; only
              // videos missing from it are extracted on the phone
              if (settings.cloudServers.any((server) => !server.isWebDav))
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 8),
                  child: Text(
                    l10n.cloudNativeThumbnailSource,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ),
              ValueListenableBuilder<CloudScrapeProgress>(
                valueListenable: cloudThumbnailScraper.progress,
                builder: (context, progress, child) {
                  final running = progress.running;
                  final secondaryStyle = Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
                  return ListTile(
                    leading: running ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)) : Icon(progress.failed > 0 ? Icons.warning_amber : Icons.auto_awesome_motion_outlined),
                    title: Text(l10n.cloudScrapeTitle),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SizedBox(height: 2),
                        Text(_scrapeSummary(context, progress), style: secondaryStyle),
                        if (running && progress.fraction != null) ...[
                          const SizedBox(height: 6),
                          LinearProgressIndicator(value: progress.fraction),
                        ],
                      ],
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        settings: const RouteSettings(name: CloudScrapePage.routeName),
                        builder: (context) => const CloudScrapePage(),
                      ),
                    ),
                  );
                },
              ),
              const Divider(),
              // local cache settings: the decode budget, the disk budget (shared by
              // originals, video frames, sprite sheets and thumbnail copies)
              _SectionHeader(text: l10n.cloudLocalCacheSection),
              ListTile(
                leading: const Icon(Icons.memory_outlined),
                title: _titleWithInfo(l10n.cloudDecodeMemoryLimit, l10n.cloudDecodeMemoryLimitDescription),
                trailing: Text(_decodeMemoryLabel(context, settings.cloudDecodeMemoryLimitMb)),
                onTap: () => _pickDecodeMemoryLimit(context),
              ),
              // the budget shared by originals, video frames, sprite sheets and
              // thumbnail copies: what it counts and what happens at "no limit"
              // is the explanation people need before lowering it
              ListTile(
                leading: const Icon(Icons.sd_storage_outlined),
                title: Text(l10n.cloudDiskCacheSize),
                subtitle: _description(context, l10n.cloudDiskCacheSizeDescription),
                trailing: Text(_sizeLabel(context, settings.cloudDiskCacheSizeMb)),
                onTap: () => _pickDiskCacheSize(context),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.photo_size_select_large_outlined),
                title: _titleWithInfo(l10n.cloudThumbnailDiskCache, l10n.cloudThumbnailDiskCacheDescription),
                value: settings.cloudThumbnailDiskCacheEnabled,
                onChanged: (value) => settings.cloudThumbnailDiskCacheEnabled = value,
              ),
              const _CacheUsageTile(),
              const Divider(),
              ListTile(
                leading: const Icon(AIcons.delete),
                title: Text(l10n.cloudClearProgress),
                onTap: () => _clearProgress(context),
              ),
              const Divider(),
              _SectionHeader(text: l10n.cloudDiagnosticsSection),
              ListTile(
                leading: const Icon(Icons.receipt_long_outlined),
                title: Text(l10n.cloudLogTitle),
                subtitle: Text(l10n.cloudLogEntrySubtitle),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    settings: const RouteSettings(name: CloudLogPage.routeName),
                    builder: (context) => const CloudLogPage(),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  // the explanation is behind an "i" instead of a subtitle line: the list
  // stays compact, and the text is one tap away
  static Widget _titleWithInfo(String title, String description) {
    return Row(
      children: [
        Flexible(child: Text(title)),
        InfoTooltip(description),
      ],
    );
  }

  // An explanation important enough to be read without hunting for the "i".
  // bodySmall keeps it visually below the row title it belongs to.
  static Widget _description(BuildContext context, String text) {
    return Text(
      text,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }

  // The folder name the shared cache mirrors a native account under, for the
  // accounts configured right now (they can differ, e.g. two unnamed 115
  // accounts). Null with no 115/UC service: a WebDAV service is mirrored by its
  // own path, so there is no single name to show.
  static String? _mirrorDirectoryName() {
    final names = <String>{
      for (final server in settings.cloudServers)
        if (!server.isWebDav) CloudMediaCache.mirrorRootName(server),
    };
    return names.isEmpty ? null : names.join(' / ');
  }

  // one line for the settings entry: what the last run ended up as, or what is
  // running now (the detailed view is on its own page)
  String _scrapeSummary(BuildContext context, CloudScrapeProgress progress) {
    final l10n = context.l10n;
    if (progress.running) {
      if (progress.processed <= 0) return l10n.cloudScrapeEntrySubtitle;
      return l10n.cloudScrapeRunningSummary(progress.processed, progress.failed);
    }
    if (progress.finished) {
      return l10n.cloudScrapeResultCounts(progress.generated, progress.cached, progress.failed);
    }
    return l10n.cloudScrapeEntrySubtitle;
  }

  String _cacheFolderText(BuildContext context) {
    final server = settings.cloudThumbnailCacheServer;
    final folder = settings.cloudThumbnailCacheFolderUrl;
    if (server == null || folder == null || folder.isEmpty) return context.l10n.cloudThumbnailCacheFolderUnset;
    return cloudFolderDisplay(folder, showRootSlash: false);
  }

  Future<void> _pickCacheFolder(BuildContext context) async {
    final picked = await Navigator.push<(CloudServer, String)>(
      context,
      MaterialPageRoute(
        settings: const RouteSettings(name: CloudFolderPickerPage.routeName),
        builder: (context) => CloudFolderPickerPage(
          title: context.l10n.cloudThumbnailCachePickFolder,
          initialServerId: settings.cloudThumbnailCacheServerId,
          initialFolder: settings.cloudThumbnailCacheFolderUrl,
          // the mirror is written through the cache server itself: 115 cannot
          // host it (its upload is a separate protocol), WebDAV and UC can
          writableOnly: true,
        ),
      ),
    );
    if (picked == null) return;
    final (server, folder) = picked;
    settings.cloudThumbnailCacheServerId = server.id;
    settings.cloudThumbnailCacheFolderUrl = folder;
    settings.cloudThumbnailCacheEnabled = true;
    // the layout memoizes folder setup: a new destination must be created again
    cloudMediaCache.reset();
    purerLog.info(PurerLogCategory.cache, '设置共用缓存文件夹 ${PurerLog.redactUrl(folder)}');
  }

  Future<void> _pickThemeBrightness(BuildContext context) async {
    final selected = await _showRadioDialog<PurerThemeBrightness>(
      context,
      title: context.l10n.settingsThemeBrightnessDialogTitle,
      values: PurerThemeBrightness.values,
      current: settings.themeBrightness,
      label: (value) => switch (value) {
        PurerThemeBrightness.system => context.l10n.settingsSystemDefault,
        PurerThemeBrightness.light => context.l10n.themeBrightnessLight,
        PurerThemeBrightness.dark => context.l10n.themeBrightnessDark,
        PurerThemeBrightness.black => context.l10n.themeBrightnessBlack,
      },
    );
    if (selected != null) settings.themeBrightness = selected;
  }

  Future<void> _pickResumptionMode(BuildContext context) async {
    final selected = await _showRadioDialog<VideoResumptionMode>(
      context,
      title: context.l10n.settingsVideoResumptionModeDialogTitle,
      values: VideoResumptionMode.values,
      current: settings.videoResumptionMode,
      label: (value) => switch (value) {
        VideoResumptionMode.never => context.l10n.videoResumptionModeNever,
        VideoResumptionMode.ask => context.l10n.settingsAskEverytime,
        VideoResumptionMode.always => context.l10n.videoResumptionModeAlways,
      },
    );
    if (selected != null) settings.videoResumptionMode = selected;
  }

  Future<void> _pickLongPressSpeed(BuildContext context) async {
    const speeds = [1.5, 2.0, 3.0, 5.0, 8.0];
    final selected = await _showRadioDialog<double>(
      context,
      title: context.l10n.settingsVideoLongPressSpeed,
      values: speeds,
      current: settings.videoLongPressSpeed,
      label: (value) => '${value}x',
    );
    if (selected != null) settings.videoLongPressSpeed = selected;
  }

  static String _decodeLabel(BuildContext context, VideoHardwareAcceleration mode) => switch (mode) {
    VideoHardwareAcceleration.enabled => context.l10n.settingsVideoDecodeEnabled,
    VideoHardwareAcceleration.forced => context.l10n.settingsVideoDecodeForced,
    VideoHardwareAcceleration.disabled => context.l10n.settingsVideoDecodeDisabled,
  };

  Future<void> _pickVideoDecode(BuildContext context) async {
    // `enabled` (mpv's `auto-safe`) first: it is the one that works everywhere
    const values = [VideoHardwareAcceleration.enabled, VideoHardwareAcceleration.forced, VideoHardwareAcceleration.disabled];
    final selected = await _showRadioDialog<VideoHardwareAcceleration>(
      context,
      title: context.l10n.settingsVideoDecode,
      values: values,
      current: settings.videoHardwareAcceleration,
      label: (value) => _decodeLabel(context, value),
    );
    if (selected != null) settings.videoHardwareAcceleration = selected;
  }

  // `0` is the 'no budget' choice, which the label spells out instead of
  // showing a meaningless "0 MB"
  static String _decodeMemoryLabel(BuildContext context, int mb) => mb <= 0 ? context.l10n.cloudDecodeMemoryUnlimited : '$mb MB';

  Future<void> _pickDecodeMemoryLimit(BuildContext context) async {
    final l10n = context.l10n;
    final selected = await _showRadioDialog<int>(
      context,
      title: l10n.cloudDecodeMemoryLimit,
      values: CloudSettings.cloudDecodeMemoryLimitsMb,
      current: settings.cloudDecodeMemoryLimitMb,
      label: (value) => _decodeMemoryLabel(context, value),
    );
    if (selected == null) return;
    settings.cloudDecodeMemoryLimitMb = selected;
    // apply at once, so the new budget is not waiting for the next thumbnail
    applyCloudDecodeBudget();
  }

  static String _sizeLabel(BuildContext context, int mb) => mb <= 0 ? context.l10n.cloudDiskCacheUnlimited : '$mb MB';

  Future<void> _pickDiskCacheSize(BuildContext context) async {
    final selected = await _showRadioDialog<int>(
      context,
      title: context.l10n.cloudDiskCacheSize,
      values: CloudSettings.cloudDiskCacheSizesMb,
      current: settings.cloudDiskCacheSizeMb,
      label: (value) => _sizeLabel(context, value),
    );
    if (selected == null) return;
    settings.cloudDiskCacheSizeMb = selected;
    // a lowered budget is applied right away instead of on the next write
    unawaited(cloudDiskCache.trim());
  }

  Future<void> _clearProgress(BuildContext context) async {
    final l10n = context.l10n;
    final confirmed = await confirmDestructive(
      context,
      title: l10n.cloudClearProgress,
      message: l10n.cloudClearProgressConfirmation,
      confirmLabel: l10n.cloudClearProgress,
    );
    if (confirmed) settings.clearCloudFolderProgress();
  }

  Future<T?> _showRadioDialog<T>(
    BuildContext context, {
    required String title,
    required List<T> values,
    required T current,
    required String Function(T value) label,
  }) {
    return showDialog<T>(
      context: context,
      builder: (context) => RadioGroup<T>(
        groupValue: current,
        onChanged: (selected) => Navigator.pop(context, selected),
        child: AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: double.maxFinite,
            // the language list is long, so it must scroll within the dialog
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .7),
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final value in values)
                    RadioListTile<T>(
                      value: value,
                      title: Text(label(value)),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.l10n.webdavActionCancel),
            ),
          ],
        ),
      ),
    );
  }
}

// The size of the local cache, refreshed after clearing, so the user knows what
// the clear action removes before confirming it.
class _CacheUsageTile extends StatefulWidget {
  const new();

  @override
  State<_CacheUsageTile> createState() => _CacheUsageTileState();
}

// `FeedbackMixin` so the "cleared" message follows the accessibility settings
// (duration, size, overlay) like every other feedback in the app
class _CacheUsageTileState extends State<_CacheUsageTile> with FeedbackMixin {
  int? _bytes;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final bytes = await cloudDiskCache.usageBytes();
    if (mounted) setState(() => _bytes = bytes);
  }

  Future<void> _clear() async {
    final l10n = context.l10n;
    final confirmed = await confirmDestructive(
      context,
      title: l10n.aboutDataUsageClearCache,
      message: l10n.cloudClearCacheConfirmation,
      confirmLabel: l10n.aboutDataUsageClearCache,
    );
    if (!confirmed) return;
    // read the size before dropping anything: afterwards there is nothing left
    // to report, and "已清理 清理缓存" told the user nothing
    final bytes = await cloudDiskCache.usageBytes();
    purerLog.info(PurerLogCategory.cache, '清理本地缓存');
    await cloudDiskCache.clear();
    resetCloudThumbnailCaches();
    imageCache.clear();
    imageCache.clearLiveImages();
    await _refresh();
    if (!mounted) return;
    showFeedback(context, FeedbackType.info, l10n.cloudCacheCleared(formatFileSize(settings.purerLocale, bytes)));
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    return ListTile(
      leading: const Icon(Icons.cleaning_services_outlined),
      title: Text(context.l10n.aboutDataUsageClearCache),
      subtitle: Text(
        context.l10n.cloudDiskCacheUsage(bytes == null ? '…' : formatFileSize(settings.purerLocale, bytes)),
      ),
      onTap: _clear,
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String text;

  const new({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 8),
      child: Text(
        text,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary),
      ),
    );
  }
}
