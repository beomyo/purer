import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

// A single line of text that scrolls sideways while it does not fit, instead
// of ending in an ellipsis. It pauses at both ends, then travels back, so a
// long name can be read in full without a jump back to the start.
//
// Short text (or `enabled == false`) is drawn exactly like a normal `Text`.
class ScrollingText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final bool enabled;
  // how fast the text moves once it starts, and how long it rests at each end
  final double pixelsPerSecond;
  final Duration pause;

  const new(
    this.text, {
    super.key,
    this.style,
    this.enabled = true,
    this.pixelsPerSecond = 36,
    this.pause = const Duration(milliseconds: 1600),
  });

  @override
  State<ScrollingText> createState() => _ScrollingTextState();
}

class _ScrollingTextState extends State<ScrollingText> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this);
  // distance the text has to travel; null while it fits (or is disabled)
  double? _overflow;
  bool _scrolling = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  // starts, retunes or stops the motion for the measured overflow. Called from
  // a post frame callback so a build never starts an animation.
  void _sync(double overflow) {
    if (!widget.enabled || overflow <= .5) {
      if (_scrolling) {
        _scrolling = false;
        _overflow = null;
        _controller.stop();
      }
      return;
    }
    if (_scrolling && _overflow != null && (overflow - _overflow!).abs() < .5) return;
    _overflow = overflow;
    final travelMs = math.max(1, (overflow / widget.pixelsPerSecond * 1000).round());
    final holdMs = widget.pause.inMilliseconds;
    _controller.duration = Duration(milliseconds: (travelMs * 2 + holdMs * 2).round());
    _controller.repeat();
    _scrolling = true;
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final textScaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: textScaler,
          locale: Localizations.maybeLocaleOf(context),
        )..layout();
        final available = constraints.maxWidth;
        final overflow = available.isFinite ? painter.width - available : 0.0;
        final scroll = widget.enabled && overflow > .5;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _sync(overflow);
        });
        if (!scroll) {
          return Text(widget.text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
        }
        final travelMs = math.max(1, (overflow / widget.pixelsPerSecond * 1000).round()).toDouble();
        final holdMs = widget.pause.inMilliseconds;
        return SizedBox(
          height: painter.height,
          child: ClipRect(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, child) {
                final progress = _progress(_controller.value, travelMs, holdMs);
                return Stack(
                  children: [
                    Positioned(
                      left: -overflow * progress,
                      top: 0,
                      child: child!,
                    ),
                  ],
                );
              },
              child: Text(widget.text, maxLines: 1, softWrap: false, style: style),
            ),
          ),
        );
      },
    );
  }

  // 0 -> 1 -> 0 with a rest at each end; the period mirrors `_sync`
  double _progress(double t, double travelMs, int holdMs) {
    final total = travelMs * 2 + holdMs * 2;
    final elapsed = t * total;
    if (elapsed < holdMs) return 0;
    if (elapsed < holdMs + travelMs) return (elapsed - holdMs) / travelMs;
    if (elapsed < holdMs * 2 + travelMs) return 1;
    return 1 - (elapsed - holdMs * 2 - travelMs) / travelMs;
  }
}
