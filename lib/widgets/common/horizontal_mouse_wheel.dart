import 'package:purer/services/windows/windows_support.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

// Turns a vertical mouse wheel into horizontal scrolling for a horizontal
// scroll view.
//
// Flutter's scroll views only read the wheel's axis that matches their direction
// (`scrollDelta.dy` for a vertical list, `scrollDelta.dx` for a horizontal one),
// so a normal mouse wheel (which only reports `dy`) does nothing in the
// horizontal mosaic on desktop. This wrapper adds the missing mapping. It only
// acts on desktop, is a no-op elsewhere and on touch, and yields when a scroll
// view of the matching axis handled the event first.
class HorizontalMouseWheel extends StatefulWidget {
  const new({super.key, required this.controller, required this.child});

  final ScrollController controller;
  final Widget child;

  @override
  State<HorizontalMouseWheel> createState() => _HorizontalMouseWheelState();
}

class _HorizontalMouseWheelState extends State<HorizontalMouseWheel> {
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    // a real horizontal wheel/trackpad already works; only fill in the vertical
    if (event.scrollDelta.dx != 0 || event.scrollDelta.dy == 0) return;
    // Ctrl + wheel changes the mosaic column count (the page above handles it)
    if (HardwareKeyboard.instance.isControlPressed) return;
    GestureBinding.instance.pointerSignalResolver.register(event, _handle);
  }

  void _handle(PointerEvent event) {
    if (event is! PointerScrollEvent) return;
    final controller = widget.controller;
    if (!controller.hasClients) return;
    final position = controller.position;
    final target = (position.pixels + event.scrollDelta.dy).clamp(position.minScrollExtent, position.maxScrollExtent);
    if (target == position.pixels) return;
    controller.jumpTo(target);
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktopPlatform) return widget.child;
    return Listener(onPointerSignal: _onPointerSignal, child: widget.child);
  }
}
