import 'dart:async';

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:purer/utils/desktop_shortcuts_config.dart';
import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

// Desktop keyboard and mouse shortcuts that have no on-screen equivalent.
//
// The cloud UI is built for touch first: many actions are driven by the system
// back button / gestures on Android, and the "full screen" setting hides the
// Android status bar. On a desktop there is no back button and the full screen
// is the window going borderless, so this maps the familiar keys onto the same
// actions, at every level (the top page first, then the navigator):
//
//   Esc                  go back / leave the current page (dialogs and sheets
//                        close themselves through Flutter's DismissIntent)
//   Alt+Left / mouse ◀   go back (folder history, viewer page, video page)
//   Alt+Right / mouse ▶  go forward (folder history)
//   Alt+Up               parent folder
//   F11                  toggle the borderless full screen (the "全屏" setting)
//   F5 / Ctrl+R          refresh the current folder
//   F1                   show the shortcut overview
//
// Every keyboard action is a `DesktopAction` with a default binding; the user
// can rebind it on the settings page (`lib/utils/desktop_shortcuts_config.dart`
// holds the action table, the stored form and the conflict rules).
//
// Pages register their own handler through `DesktopKeyScope` (it only sees
// keys while its route is the top one), so a pushed viewer or player does not
// have to rebuild the bindings. The key handler lives on a root Focus node
// above the Navigator: text fields keep their keys, and consuming a key here
// also keeps Flutter's arrow-key / Space focus traversal out of the way.
//
// Backspace is deliberately not a back key: it would fight text fields.
// On Android this widget is a passthrough.
class DesktopShortcuts extends StatelessWidget {
  const new({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!isDesktopPlatform) return child;
    return DesktopKeyRoot(child: child);
  }
}

// The desktop input router, installed once on the root (above every route).
class DesktopKeyRoot extends StatelessWidget {
  const new({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      child: _DesktopKeyFocus(onKey: _onKey, child: child),
    );
  }

  static bool _isInTextField() {
    final focused = FocusManager.instance.primaryFocus;
    final focusContext = focused?.context;
    return focusContext != null && focusContext.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  // The actions a page's scope handles, in the order they are tested.
  static bool _dispatchToScope(DesktopKeyScope scope, KeyEvent event) {
    final bindings = desktopShortcutBindings;
    final handler = scope.onAction;
    if (handler == null) return false;
    for (final action in scope.actions) {
      final binding = bindings[action];
      if (binding == null) continue;
      if (!binding.matches(event, HardwareKeyboard.instance, ignoreShift: action.ignoresShift)) continue;
      if (handler(action, event)) return true;
    }
    return false;
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    // the shortcut capture dialog owns the keyboard while it is open
    if (desktopKeyCaptureActive) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final bindings = desktopShortcutBindings;
    // a focused text field owns the keyboard (rename box, search box): only
    // the window-level full screen key still works there
    if (_isInTextField()) {
      if (bindings[DesktopAction.fullScreen]?.matches(event, keyboard) ?? false) {
        _toggleFullScreen();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // Page-local actions first (cursor moves, open, select, zoom, play...):
    // the scope lists the actions it handles and the router matches the user's
    // current binding for each. The global actions (back, refresh, forward,
    // parent, full screen, help) are handled in `_handleGlobal`, which calls
    // the page once and falls back to the navigator pop for "back".
    final scope = DesktopKeyScope.current;
    if (scope != null && _dispatchToScope(scope, event)) return KeyEventResult.handled;
    return _handleGlobal(event, scope, bindings) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  bool _handleGlobal(KeyEvent event, DesktopKeyScope? scope, Map<DesktopAction, ShortcutBinding> bindings) {
    final keyboard = HardwareKeyboard.instance;
    bool hit(DesktopAction action) => bindings[action]?.matches(event, keyboard) ?? false;
    if (hit(DesktopAction.shortcutsHelp)) {
      if (event is KeyDownEvent) unawaited(showDesktopShortcutsHelp());
      return true;
    }
    if (hit(DesktopAction.fullScreen)) {
      _toggleFullScreen();
      return true;
    }
    if (hit(DesktopAction.back) || hit(DesktopAction.backAlt)) {
      // A dialog / bottom sheet / popup menu is on top: its page scope is not
      // current, so leave the key to Flutter's own DismissIntent (it honours
      // each route's barrierDismissible).
      if (scope == null) return false;
      return _back(scope);
    }
    if (hit(DesktopAction.refresh) || hit(DesktopAction.refreshAlt)) {
      return scope?.onAction?.call(DesktopAction.refresh, event) ?? false;
    }
    if (hit(DesktopAction.forward)) {
      return scope?.onAction?.call(DesktopAction.forward, event) ?? false;
    }
    if (hit(DesktopAction.parent)) {
      return scope?.onAction?.call(DesktopAction.parent, event) ?? false;
    }
    return false;
  }

  bool _back(DesktopKeyScope? scope) {
    // the page first: it may have an inner history (folder trail, selection
    // mode, immersive mode) before the route itself is left. A page that
    // returns false lets the navigator pop the top route.
    if (scope?.onAction?.call(DesktopAction.back, _syntheticKey()) ?? false) return true;
    if (scope == null) return false;
    final navigator = DesktopKeyScope.navigatorKey.currentState;
    if (navigator != null && navigator.canPop()) {
      navigator.maybePop();
      return true;
    }
    return false;
  }

  void _onPointerDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    final back = event.buttons & kBackMouseButton != 0;
    final forward = event.buttons & kForwardMouseButton != 0;
    if (!back && !forward) return;
    final scope = DesktopKeyScope.current;
    if (back) {
      _back(scope);
    } else {
      scope?.onAction?.call(DesktopAction.forward, _syntheticKey());
    }
  }

  void _toggleFullScreen() {
    // keep it on the stored setting so a later lifecycle resume (or the next
    // launch) does not silently revert the window
    settings.hideSystemStatusBar = !settings.hideSystemStatusBar;
  }
}

// The key capture dialog in the shortcuts settings page owns the keyboard
// while it is open, so the root router ignores keys then.
bool desktopKeyCaptureActive = false;

// The mouse side buttons and the navigator's back have no key event of their
// own: a synthetic key-down stands in for them when the page handler is called.
KeyDownEvent _syntheticKey() => const KeyDownEvent(
  physicalKey: PhysicalKeyboardKey(0x0),
  logicalKey: LogicalKeyboardKey(0x0),
  timeStamp: Duration.zero,
);

// The resolved bindings (stored overrides on top of the defaults), cached by
// the stored JSON and a generation counter so a key event does not decode
// preferences every time. The counter is what makes an explicit invalidation
// work when the stored value goes back to null (the same value the cache was
// built from before any override existed).
Map<DesktopAction, ShortcutBinding> get desktopShortcutBindings {
  final stored = settings.desktopShortcutsJson;
  if (_cachedBindingsGeneration != _bindingsGeneration || !identical(stored, _cachedShortcutJson)) {
    _cachedShortcutJson = stored;
    _cachedBindingsGeneration = _bindingsGeneration;
    _cachedShortcutBindings = resolveShortcutBindings(stored);
  }
  return _cachedShortcutBindings;
}

String? _cachedShortcutJson;
int _bindingsGeneration = 0;
int _cachedBindingsGeneration = -1;
Map<DesktopAction, ShortcutBinding> _cachedShortcutBindings = resolveShortcutBindings(null);

// Drops the cache after the user changed a binding (the settings page calls
// this; a changed `desktopShortcutsJson` also invalidates it on its own).
void invalidateDesktopShortcutBindings() {
  _bindingsGeneration++;
}

// Per-page handler and actions. The stack is ordered by registration: a
// pushed page registers after the page below, and `current` picks the newest
// one whose route is current, so a page covered by the viewer does not see
// the keys the viewer handles.
class DesktopKeyScope {
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  static final List<DesktopKeyScope> _stack = [];

  final bool Function() isCurrent;

  // the actions this page reacts to; the router matches their bindings and
  // calls `onAction` with the action that fired. Returning true consumes it.
  final Set<DesktopAction> actions;
  final bool Function(DesktopAction action, KeyEvent event)? onAction;

  new({required this.isCurrent, this.actions = const {}, this.onAction});

  // the handler of the topmost current page, or null
  static DesktopKeyScope? get current {
    for (var i = _stack.length - 1; i >= 0; i--) {
      if (_stack[i].isCurrent()) return _stack[i];
    }
    return null;
  }

  void attach() => _stack.add(this);

  void detach() => _stack.remove(this);

  // the stack is global: tests clear it between cases
  @visibleForTesting
  static void clearForTest() => _stack.clear();
}

// Turns a global pointer position into the RelativeRect showMenu expects.
RelativeRect desktopMenuPosition(BuildContext context, Offset globalPosition) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  final size = overlay?.size ?? MediaQuery.sizeOf(context);
  return RelativeRect.fromLTRB(
    globalPosition.dx,
    globalPosition.dy,
    (size.width - globalPosition.dx).clamp(0.0, double.infinity),
    (size.height - globalPosition.dy).clamp(0.0, double.infinity),
  );
}

// A popup menu entry with the action label on the left and an optional
// shortcut hint on the right, so the menu also teaches the keyboard shortcuts.
// `shortcutAction` resolves the hint from the user's current bindings, so a
// rebound key shows up correctly in every menu.
PopupMenuItem<T> desktopMenuItem<T>({
  required T value,
  required Widget leading,
  required String label,
  DesktopAction? shortcutAction,
  String? shortcut,
  bool enabled = true,
}) {
  final hint = shortcutAction != null ? desktopShortcutBindings[shortcutAction]?.toLabel() : shortcut;
  return PopupMenuItem<T>(
    value: value,
    enabled: enabled,
    height: 40,
    child: Row(
      children: [
        IconTheme.merge(data: const IconThemeData(size: 18), child: leading),
        const SizedBox(width: 12),
        Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
        if (hint != null) ...[
          const SizedBox(width: 16),
          Text(hint, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        ],
      ],
    ),
  );
}

// The F1 overview of the desktop input, built from the current bindings so it
// always matches what the keys actually do.
Future<void> showDesktopShortcutsHelp() async {
  final navigator = DesktopKeyScope.navigatorKey.currentState;
  final context = navigator?.overlay?.context ?? navigator?.context;
  if (context == null) return;
  final l10n = context.l10n;
  final bindings = desktopShortcutBindings;
  String keyOf(DesktopAction action) => bindings[action]?.toLabel() ?? '';
  Widget row(String label, List<DesktopAction> actions) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 132,
          child: Text(actions.map(keyOf).join(' / '), style: const TextStyle(fontWeight: FontWeight.w500)),
        ),
        Expanded(child: Text(label)),
      ],
    ),
  );
  Widget section(String title, List<Widget> rows) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        ...rows,
      ],
    ),
  );
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.cloudDesktopShortcutsTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            section(l10n.cloudDesktopHelpGlobalTitle, [
              row(l10n.cloudDesktopHelpFullScreen, [DesktopAction.fullScreen]),
              row(l10n.cloudDesktopHelpBack, [DesktopAction.back, DesktopAction.backAlt]),
              row(l10n.cloudDesktopHelpForward, [DesktopAction.forward]),
              row(l10n.cloudDesktopHelpParent, [DesktopAction.parent]),
              row(l10n.cloudDesktopHelpRefresh, [DesktopAction.refresh, DesktopAction.refreshAlt]),
              row(l10n.cloudDesktopHelpHelp, [DesktopAction.shortcutsHelp]),
            ]),
            section(l10n.cloudDesktopHelpBrowserTitle, [
              row(l10n.cloudDesktopHelpFocus, [DesktopAction.focusUp, DesktopAction.focusDown, DesktopAction.focusLeft, DesktopAction.focusRight]),
              row(l10n.cloudDesktopHelpOpen, [DesktopAction.open]),
              row(l10n.cloudDesktopHelpSelect, [DesktopAction.selectToggle]),
              row(l10n.cloudDesktopHelpSelectAll, [DesktopAction.selectAll]),
              row(l10n.cloudDesktopHelpRename, [DesktopAction.rename]),
              row(l10n.cloudDesktopHelpDelete, [DesktopAction.delete]),
              Padding(padding: const EdgeInsets.only(top: 4), child: Text(l10n.cloudDesktopHelpBrowserMouse)),
            ]),
            section(l10n.cloudDesktopHelpViewerTitle, [
              row(l10n.cloudDesktopHelpPrevNext, [DesktopAction.viewerPrev, DesktopAction.viewerNext]),
              row(l10n.cloudDesktopHelpFirstLast, [DesktopAction.viewerFirst, DesktopAction.viewerLast]),
              row(l10n.cloudDesktopHelpAutoFlip, [DesktopAction.viewerAutoFlip]),
              row(l10n.cloudDesktopHelpZoom, [DesktopAction.viewerZoomIn, DesktopAction.viewerZoomOut, DesktopAction.viewerZoomFit]),
              row(l10n.cloudDesktopHelpImmersive, [DesktopAction.viewerImmersive]),
              row(l10n.cloudDesktopHelpSave, [DesktopAction.viewerSave]),
              row(l10n.cloudDesktopHelpReveal, [DesktopAction.viewerReveal]),
              row(l10n.cloudDesktopHelpCopy, [DesktopAction.viewerCopyLink]),
            ]),
            section(l10n.cloudDesktopHelpVideoTitle, [
              row(l10n.cloudDesktopHelpPlayPause, [DesktopAction.videoPlayPause, DesktopAction.videoPlayPauseAlt]),
              row(l10n.cloudDesktopHelpSeek, [DesktopAction.videoSeekBack, DesktopAction.videoSeekForward]),
              row(l10n.cloudDesktopHelpVolume, [DesktopAction.videoVolumeUp, DesktopAction.videoVolumeDown]),
              row(l10n.cloudDesktopHelpMute, [DesktopAction.videoMute]),
              row(l10n.cloudDesktopHelpSpeed, [DesktopAction.videoSlower, DesktopAction.videoFaster]),
              row(l10n.cloudDesktopHelpVideoFullScreen, [DesktopAction.videoFullScreen]),
              row(l10n.cloudDesktopHelpVideoList, [DesktopAction.videoList]),
              row(l10n.cloudDesktopHelpRetry, [DesktopAction.videoRetry]),
            ]),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.webdavActionCancel)),
      ],
    ),
  );
}

// The root Focus node that receives the key fallback. `canRequestFocus: false`
// without an eager focus node is not added to the focus tree until something
// below is focused; the Navigator's own FocusScope autofocuses, so the node is
// in the primary focus's ancestor chain from the first frame. A `Focus` with
// `onKeyEvent` is only called for keys nobody below handled, which is the
// point: dialogs, text fields and focused buttons see their keys first.
class _DesktopKeyFocus extends StatelessWidget {
  final KeyEventResult Function(KeyEvent event) onKey;
  final Widget child;

  const new({required this.onKey, required this.child});

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) => onKey(event),
      child: child,
    );
  }
}
