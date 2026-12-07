import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

// A small "i" that shows `message` in a floating bubble when tapped.
//
// Settings rows use it instead of a subtitle: the explanation is available on
// demand, without costing a line under every option.
//
// The icon looks 17dp wide but sits in a 48x48 box: the icon is the only way to
// the explanation of the row, and a 27dp target is well under the minimum a
// finger can hit. The box is transparent, so the row does not grow visually.
class InfoTooltip extends StatelessWidget {
  final String message;
  final double iconSize;

  const new(this.message, {super.key, this.iconSize = 17});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: message,
      // the default is long press, which nobody finds on an "i"
      triggerMode: TooltipTriggerMode.tap,
      preferBelow: true,
      verticalOffset: 12,
      waitDuration: Duration.zero,
      showDuration: const Duration(seconds: 8),
      // the default constraints have no max width: a long description would be
      // laid out as one line wider than the screen
      constraints: BoxConstraints(maxWidth: math.min(360, MediaQuery.sizeOf(context).width - 48)),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      margin: const EdgeInsets.symmetric(horizontal: 16),
      textAlign: TextAlign.start,
      decoration: BoxDecoration(
        color: theme.colorScheme.inverseSurface,
        borderRadius: BorderRadius.circular(10),
      ),
      textStyle: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onInverseSurface, height: 1.4, fontSize: 13),
      // the tap target is the whole box, not just the drawn icon: 48dp is the
      // smallest area a finger reliably hits
      child: SizedBox(
        width: 48,
        height: 48,
        child: Center(
          child: Icon(Icons.info_outline, size: iconSize, color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}
