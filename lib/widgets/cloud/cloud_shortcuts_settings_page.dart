import 'dart:async';
import 'dart:math' as math;

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/widgets/common/action_mixins/feedback.dart';
import 'package:purer/widgets/common/basic/scaffold.dart';
import 'package:purer/widgets/common/desktop_shortcuts.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

// Customize the desktop keyboard shortcuts, one row per action grouped by the
// page it belongs to. Tapping a row records the next key press; a binding that
// would collide with another action on the same page (or with a global one) is
// refused with the conflicting action named. "全部恢复默认" drops every
// override.
class CloudShortcutsSettingsPage extends StatefulWidget {
  static const routeName = '/settings/shortcuts';

  const new({super.key});

  @override
  State<CloudShortcutsSettingsPage> createState() => _CloudShortcutsSettingsPageState();
}

class _CloudShortcutsSettingsPageState extends State<CloudShortcutsSettingsPage> with FeedbackMixin {
  Map<DesktopAction, ShortcutBinding> get _bindings => desktopShortcutBindings;

  void _save(Map<DesktopAction, ShortcutBinding> bindings) {
    settings.desktopShortcutsJson = encodeShortcutBindings(bindings);
    invalidateDesktopShortcutBindings();
    setState(() {});
  }

  Future<void> _edit(DesktopAction action) async {
    final current = _bindings[action];
    final picked = await showDialog<ShortcutBinding>(
      context: context,
      builder: (context) => _ShortcutCaptureDialog(
        action: action,
        current: current,
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == current) return;
    final conflict = shortcutConflict(action, picked, _bindings);
    if (conflict != null) {
      if (!mounted) return;
      showFeedback(context, FeedbackType.warn, context.l10n.cloudDesktopShortcutConflict(_actionLabel(context, conflict)));
      return;
    }
    _save({..._bindings, action: picked});
  }

  Future<void> _resetOne(DesktopAction action) async {
    final defaults = resolveShortcutBindings(null);
    _save({..._bindings, action: defaults[action]!});
  }

  Future<void> _resetAll() async {
    settings.desktopShortcutsJson = null;
    invalidateDesktopShortcutBindings();
    setState(() {});
  }

  // the localized label of an action, keyed by its id in the ARB
  static String _actionLabel(BuildContext context, DesktopAction action) {
    final l10n = context.l10n;
    return switch (action) {
      DesktopAction.back => l10n.cloudDesktopShortcutAction_back,
      DesktopAction.backAlt => l10n.cloudDesktopShortcutAction_backAlt,
      DesktopAction.fullScreen => l10n.cloudDesktopShortcutAction_fullScreen,
      DesktopAction.refresh => l10n.cloudDesktopShortcutAction_refresh,
      DesktopAction.refreshAlt => l10n.cloudDesktopShortcutAction_refreshAlt,
      DesktopAction.shortcutsHelp => l10n.cloudDesktopShortcutAction_shortcutsHelp,
      DesktopAction.focusUp => l10n.cloudDesktopShortcutAction_focusUp,
      DesktopAction.focusDown => l10n.cloudDesktopShortcutAction_focusDown,
      DesktopAction.focusLeft => l10n.cloudDesktopShortcutAction_focusLeft,
      DesktopAction.focusRight => l10n.cloudDesktopShortcutAction_focusRight,
      DesktopAction.open => l10n.cloudDesktopShortcutAction_open,
      DesktopAction.selectToggle => l10n.cloudDesktopShortcutAction_selectToggle,
      DesktopAction.selectAll => l10n.cloudDesktopShortcutAction_selectAll,
      DesktopAction.rename => l10n.cloudDesktopShortcutAction_rename,
      DesktopAction.delete => l10n.cloudDesktopShortcutAction_delete,
      DesktopAction.forward => l10n.cloudDesktopShortcutAction_forward,
      DesktopAction.parent => l10n.cloudDesktopShortcutAction_parent,
      DesktopAction.viewerPrev => l10n.cloudDesktopShortcutAction_viewerPrev,
      DesktopAction.viewerNext => l10n.cloudDesktopShortcutAction_viewerNext,
      DesktopAction.viewerFirst => l10n.cloudDesktopShortcutAction_viewerFirst,
      DesktopAction.viewerLast => l10n.cloudDesktopShortcutAction_viewerLast,
      DesktopAction.viewerAutoFlip => l10n.cloudDesktopShortcutAction_viewerAutoFlip,
      DesktopAction.viewerImmersive => l10n.cloudDesktopShortcutAction_viewerImmersive,
      DesktopAction.viewerSave => l10n.cloudDesktopShortcutAction_viewerSave,
      DesktopAction.viewerReveal => l10n.cloudDesktopShortcutAction_viewerReveal,
      DesktopAction.viewerCopyLink => l10n.cloudDesktopShortcutAction_viewerCopyLink,
      DesktopAction.viewerZoomIn => l10n.cloudDesktopShortcutAction_viewerZoomIn,
      DesktopAction.viewerZoomOut => l10n.cloudDesktopShortcutAction_viewerZoomOut,
      DesktopAction.viewerZoomFit => l10n.cloudDesktopShortcutAction_viewerZoomFit,
      DesktopAction.videoPlayPause => l10n.cloudDesktopShortcutAction_videoPlayPause,
      DesktopAction.videoPlayPauseAlt => l10n.cloudDesktopShortcutAction_videoPlayPauseAlt,
      DesktopAction.videoSeekBack => l10n.cloudDesktopShortcutAction_videoSeekBack,
      DesktopAction.videoSeekForward => l10n.cloudDesktopShortcutAction_videoSeekForward,
      DesktopAction.videoVolumeUp => l10n.cloudDesktopShortcutAction_videoVolumeUp,
      DesktopAction.videoVolumeDown => l10n.cloudDesktopShortcutAction_videoVolumeDown,
      DesktopAction.videoMute => l10n.cloudDesktopShortcutAction_videoMute,
      DesktopAction.videoSlower => l10n.cloudDesktopShortcutAction_videoSlower,
      DesktopAction.videoFaster => l10n.cloudDesktopShortcutAction_videoFaster,
      DesktopAction.videoFullScreen => l10n.cloudDesktopShortcutAction_videoFullScreen,
      DesktopAction.videoList => l10n.cloudDesktopShortcutAction_videoList,
      DesktopAction.videoRetry => l10n.cloudDesktopShortcutAction_videoRetry,
    };
  }

  String _groupLabel(BuildContext context, DesktopActionGroup group) {
    final l10n = context.l10n;
    return switch (group) {
      DesktopActionGroup.global => l10n.cloudDesktopGroupGlobal,
      DesktopActionGroup.browser => l10n.cloudDesktopGroupBrowser,
      DesktopActionGroup.viewer => l10n.cloudDesktopGroupViewer,
      DesktopActionGroup.video => l10n.cloudDesktopGroupVideo,
    };
  }

  @override
  Widget build(BuildContext context) {
    // rebuild when the stored value changes (reset all)
    context.watch<Settings>();
    final l10n = context.l10n;
    final bindings = _bindings;
    final defaults = resolveShortcutBindings(null);
    final hasOverrides = DesktopAction.values.any((action) => bindings[action] != defaults[action]);
    return PurerScaffold(
      appBar: AppBar(
        title: Text(l10n.cloudDesktopSettingsTitle),
        actions: [
          TextButton(
            onPressed: hasOverrides ? _resetAll : null,
            child: Text(l10n.cloudDesktopShortcutResetAll),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          // like the settings page: keep a readable column centred on wide
          // windows instead of stretching every row edge to edge
          final pad = math.max(0.0, (constraints.maxWidth - 720) / 2);
          return ListView(
            padding: EdgeInsets.fromLTRB(pad, 0, pad, 24 + MediaQuery.paddingOf(context).bottom),
            children: [
              for (final group in DesktopActionGroup.values) ...[
                _GroupHeader(text: _groupLabel(context, group)),
                for (final action in DesktopAction.values.where((a) => a.group == group))
                  ListTile(
                    title: Text(_actionLabel(context, action)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _ShortcutChip(label: bindings[action]?.toLabel() ?? ''),
                        if (bindings[action] != defaults[action])
                          IconButton(
                            tooltip: l10n.cloudDesktopShortcutReset,
                            icon: const Icon(Icons.restart_alt, size: 20),
                            onPressed: () => _resetOne(action),
                          ),
                      ],
                    ),
                    onTap: () => _edit(action),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  final String text;
  const new({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 8),
      child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary)),
    );
  }
}

class _ShortcutChip extends StatelessWidget {
  final String label;
  const new({required this.label});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
    );
  }
}

// Records the next key combination. Escape cancels (it is also the default
// "back" key, so the action it would replace keeps working through "恢复默认").
class _ShortcutCaptureDialog extends StatefulWidget {
  final DesktopAction action;
  final ShortcutBinding? current;

  const new({required this.action, required this.current});

  @override
  State<_ShortcutCaptureDialog> createState() => _ShortcutCaptureDialogState();
}

class _ShortcutCaptureDialogState extends State<_ShortcutCaptureDialog> {
  @override
  void initState() {
    super.initState();
    desktopKeyCaptureActive = true;
  }

  @override
  void dispose() {
    desktopKeyCaptureActive = false;
    super.dispose();
  }

  static final _modifierKeys = <LogicalKeyboardKey>{
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
  };

  // The combination held right now (for the live preview while modifiers are
  // pressed alone); null when no modifier is down.
  String? _heldModifiers() {
    final keyboard = HardwareKeyboard.instance;
    final parts = <String>[
      if (keyboard.isControlPressed) 'Ctrl',
      if (keyboard.isAltPressed) 'Alt',
      if (keyboard.isShiftPressed) 'Shift',
      if (keyboard.isMetaPressed) 'Meta',
    ];
    return parts.isEmpty ? null : parts.join('+');
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.handled;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape && !keyboard.isControlPressed && !keyboard.isAltPressed && !keyboard.isMetaPressed) {
      if (event is KeyDownEvent) Navigator.pop(context);
      return KeyEventResult.handled;
    }
    if (_modifierKeys.contains(key)) {
      // wait for the non-modifier key; show the modifiers held so far
      if (event is KeyDownEvent) setState(() {});
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final binding = ShortcutBinding(
      key,
      control: keyboard.isControlPressed,
      shift: keyboard.isShiftPressed,
      alt: keyboard.isAltPressed,
      meta: keyboard.isMetaPressed,
    );
    Navigator.pop(context, binding);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final preview = _heldModifiers() ?? widget.current?.toLabel() ?? '';
    return AlertDialog(
      title: Text(l10n.cloudDesktopSettingsTitle),
      content: Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _CloudShortcutsSettingsPageState._actionLabel(context, widget.action),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            _ShortcutChip(label: preview),
            const SizedBox(height: 16),
            Text(l10n.cloudDesktopShortcutPress, textAlign: TextAlign.center),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.cloudDesktopShortcutCancel)),
      ],
    );
  }
}

// Keep the desktop-only page reachable through the settings page.
void openCloudShortcutsSettings(BuildContext context) {
  if (!isDesktopPlatform) return;
  unawaited(
    Navigator.push(
      context,
      MaterialPageRoute(
        settings: const RouteSettings(name: CloudShortcutsSettingsPage.routeName),
        builder: (context) => const CloudShortcutsSettingsPage(),
      ),
    ),
  );
}
