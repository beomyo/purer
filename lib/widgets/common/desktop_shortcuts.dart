import 'dart:async';

import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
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
//   F1 / ?               show the shortcut overview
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

  KeyEventResult _onKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final alt = keyboard.isAltPressed;
    final ctrl = keyboard.isControlPressed;
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;
    // a focused text field owns the keyboard (rename box, search box): only
    // the window-level keys still work there
    if (_isInTextField()) {
      if (key == LogicalKeyboardKey.f11 && !alt && !ctrl && !shift) {
        _toggleFullScreen();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.f1 || (key == LogicalKeyboardKey.question && !ctrl && !alt)) {
      if (event is KeyDownEvent) unawaited(showDesktopShortcutsHelp());
      return KeyEventResult.handled;
    }
    // the top page first: it knows what the key means for that page
    final scope = DesktopKeyScope.current;
    if (scope != null && scope.onKey(event)) return KeyEventResult.handled;
    return _handleGlobal(event, scope) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  bool _handleGlobal(KeyEvent event, DesktopKeyScope? scope) {
    final keyboard = HardwareKeyboard.instance;
    final alt = keyboard.isAltPressed;
    final ctrl = keyboard.isControlPressed;
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.f11 && !alt && !ctrl && !shift) {
      _toggleFullScreen();
      return true;
    }
    if (key == LogicalKeyboardKey.escape && !alt && !ctrl && !shift) {
      // A dialog / bottom sheet / popup menu is on top: its page scope is not
      // current, so leave Escape to Flutter's own DismissIntent (it honours
      // each route's barrierDismissible).
      if (scope == null) return false;
      return _back(scope);
    }
    if (key == LogicalKeyboardKey.f5 && !alt && !ctrl && !shift) {
      return scope?.onRefresh?.call() ?? false;
    }
    if (key == LogicalKeyboardKey.keyR && ctrl && !alt && !shift) {
      return scope?.onRefresh?.call() ?? false;
    }
    if (key == LogicalKeyboardKey.arrowLeft && alt && !ctrl) {
      return _back(scope);
    }
    if (key == LogicalKeyboardKey.arrowRight && alt && !ctrl) {
      return scope?.onForward?.call() ?? false;
    }
    if (key == LogicalKeyboardKey.arrowUp && alt && !ctrl) {
      return scope?.onParent?.call() ?? false;
    }
    return false;
  }

  bool _back(DesktopKeyScope? scope) {
    // the page first: it may have an inner history (folder trail, selection
    // mode, immersive mode) before the route itself is left
    if (scope?.onBack?.call() ?? false) return true;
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
      scope?.onForward?.call();
    }
  }

  void _toggleFullScreen() {
    // keep it on the stored setting so a later lifecycle resume (or the next
    // launch) does not silently revert the window
    settings.hideSystemStatusBar = !settings.hideSystemStatusBar;
  }
}

// Per-page handler and actions. The stack is ordered by registration: a
// pushed page registers after the page below, and `current` picks the newest
// one whose route is current, so a page covered by the viewer does not see
// the keys the viewer handles.
class DesktopKeyScope {
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  static final List<DesktopKeyScope> _stack = [];

  final bool Function() isCurrent;
  final bool Function(KeyEvent event) onKey;

  // page history / navigation actions the global shortcuts reach. Each returns
  // true when the page acted on it.
  bool Function()? onRefresh;
  bool Function()? onBack;
  bool Function()? onForward;
  bool Function()? onParent;

  new({required this.isCurrent, required this.onKey});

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
PopupMenuItem<T> desktopMenuItem<T>({
  required T value,
  required Widget leading,
  required String label,
  String? shortcut,
  bool enabled = true,
}) {
  return PopupMenuItem<T>(
    value: value,
    enabled: enabled,
    height: 40,
    child: Row(
      children: [
        IconTheme.merge(data: const IconThemeData(size: 18), child: leading),
        const SizedBox(width: 12),
        Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
        if (shortcut != null) ...[
          const SizedBox(width: 16),
          Text(shortcut, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        ],
      ],
    ),
  );
}

// The F1 / ? overview of the desktop input.
Future<void> showDesktopShortcutsHelp() async {
  final navigator = DesktopKeyScope.navigatorKey.currentState;
  final context = navigator?.overlay?.context ?? navigator?.context;
  if (context == null) return;
  final l10n = context.l10n;
  Widget section(String title, String body) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(body, style: const TextStyle(height: 1.6)),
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
            section(l10n.cloudDesktopHelpGlobalTitle, l10n.cloudDesktopHelpGlobal),
            section(l10n.cloudDesktopHelpBrowserTitle, l10n.cloudDesktopHelpBrowser),
            section(l10n.cloudDesktopHelpViewerTitle, l10n.cloudDesktopHelpViewer),
            section(l10n.cloudDesktopHelpVideoTitle, l10n.cloudDesktopHelpVideo),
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
