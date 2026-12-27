import 'package:purer/model/settings/settings.dart';
import 'package:purer/services/windows/windows_support.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

// Desktop keyboard shortcuts that have no on-screen equivalent.
//
// The cloud UI is built for touch first: some actions are driven by the system
// back button on Android (closing the full-screen viewer, leaving a folder) and
// the "full screen" setting hides the Android status bar. On a desktop there is
// no back button and the full screen is the window going borderless, so this
// maps the familiar keys onto the same actions:
//   Esc  -> go back (pop the current route / dialog / full-screen viewer)
//   F11  -> toggle the borderless full screen (same state as the "全屏" setting)
//
// Backspace is deliberately not a back key: it would fight text fields.
// On Android this widget is a passthrough.
class DesktopShortcuts extends StatefulWidget {
  const new({super.key, required this.child});

  final Widget child;

  @override
  State<DesktopShortcuts> createState() => _DesktopShortcutsState();
}

class _DesktopShortcutsState extends State<DesktopShortcuts> {
  @override
  Widget build(BuildContext context) {
    if (!isDesktopPlatform) return widget.child;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _goBack,
        const SingleActivator(LogicalKeyboardKey.f11): _toggleFullScreen,
      },
      child: Focus(autofocus: true, child: widget.child),
    );
  }

  void _goBack() {
    final navigator = Navigator.maybeOf(context);
    if (navigator != null && navigator.canPop()) {
      navigator.maybePop();
    }
  }

  void _toggleFullScreen() {
    // keep it on the stored setting so a later lifecycle resume (or the next
    // launch) does not silently revert the window
    settings.hideSystemStatusBar = !settings.hideSystemStatusBar;
  }
}
