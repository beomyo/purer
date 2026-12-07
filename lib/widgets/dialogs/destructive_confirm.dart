import 'package:purer/widgets/common/extensions/build_context.dart';
import 'package:purer/widgets/dialogs/purer_dialog.dart';
import 'package:material_ui/material_ui.dart';

// One confirmation dialog for every action that destroys something the user
// cannot get back (a service, the cache, the viewing progress, the log).
//
// The pages used to each build their own `AlertDialog` with two plain
// `TextButton`s: the destructive choice had no warning colour, and the dialog
// bypassed `PurerDialog`, so it ignored the "reduce motion" preference the rest
// of the app follows. Keeping the wording and the colours in one place also
// makes it obvious which button does the damage.
Future<bool> confirmDestructive(
  BuildContext context, {
  required String title,
  required String message,
  // label of the confirming button: the action's own name ("删除", "清理缓存"),
  // never "确定", so the dialog says what it does
  String? confirmLabel,
  String? cancelLabel,
}) async {
  final l10n = context.l10n;
  final confirmed = await showPurerDialog<bool>(
    context: context,
    builder: (context) => PurerDialog(
      title: title,
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(cancelLabel ?? l10n.webdavActionCancel),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel ?? title),
        ),
      ],
    ),
  );
  return confirmed == true;
}
