import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';

/// Capture explicit IDs when selecting, so a newly arriving SMS is not deleted
/// together with older messages from the same sender.
Set<String> smsIds(Iterable<Map<String, dynamic>> rows) => rows
    .map((row) => '${row['messageId'] ?? ''}')
    .where((id) => id.isNotEmpty)
    .toSet();

Future<bool> confirmSmsDeletion(BuildContext context, int count) async {
  final l10n = L10n.of(context);
  return await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(l10n.smsDeleteCount(count)),
          content: Text(l10n.smsDeleteLocalOnly),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.smsDelete),
            ),
          ],
        ),
      ) ??
      false;
}

class SmsSelectionMark extends StatelessWidget {
  const SmsSelectionMark({super.key, required this.selected});
  final bool selected;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 12),
    child: Icon(
      selected
          ? CupertinoIcons.check_mark_circled_solid
          : CupertinoIcons.circle,
      color: selected
          ? CupertinoColors.activeBlue.resolveFrom(context)
          : CupertinoColors.systemGrey3.resolveFrom(context),
      size: 24,
    ),
  );
}

class SmsDeleteBar extends StatelessWidget {
  const SmsDeleteBar({
    super.key,
    required this.count,
    required this.busy,
    required this.onDelete,
  });
  final int count;
  final bool busy;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      border: Border(
        top: BorderSide(
          width: 0.5,
          color: CupertinoColors.separator.resolveFrom(context),
        ),
      ),
    ),
    child: SafeArea(
      top: false,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              L10n.of(context).smsSelectedCount(count),
              style: TextStyle(
                color: CupertinoColors.secondaryLabel.resolveFrom(context),
              ),
            ),
          ),
          CupertinoButton(
            onPressed: count == 0 || busy ? null : onDelete,
            child: Text(
              L10n.of(context).smsDelete,
              style: TextStyle(
                color: count == 0 || busy
                    ? CupertinoColors.inactiveGray.resolveFrom(context)
                    : CupertinoColors.systemRed.resolveFrom(context),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class SmsSwipeDelete extends StatelessWidget {
  const SmsSwipeDelete({
    super.key,
    required this.identity,
    required this.enabled,
    required this.onDelete,
    required this.child,
  });
  final String identity;
  final bool enabled;
  final Future<void> Function() onDelete;
  final Widget child;

  @override
  Widget build(BuildContext context) => Dismissible(
    key: ValueKey(identity),
    direction: enabled ? DismissDirection.endToStart : DismissDirection.none,
    background: Container(
      color: CupertinoColors.systemRed.resolveFrom(context),
      alignment: AlignmentDirectional.centerEnd,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: const Icon(CupertinoIcons.trash, color: CupertinoColors.white),
    ),
    // AppState owns removal after persistence. A failed/cancelled deletion keeps
    // the row, and an account switch cannot dismiss a row in the new inbox.
    confirmDismiss: (_) async {
      await onDelete();
      return false;
    },
    child: child,
  );
}
