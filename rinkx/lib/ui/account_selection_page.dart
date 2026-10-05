import 'package:flutter/cupertino.dart';

import '../l10n/app_localizations.dart';
import '../models/account.dart';

/// Account selection changes which credentials are copied, not server accounts.
class AccountSelectionPage extends StatefulWidget {
  const AccountSelectionPage({
    super.key,
    required this.title,
    required this.accounts,
    required this.selected,
  });
  final String title;
  final List<SavedAccount> accounts;
  final Set<String> selected;

  @override
  State<AccountSelectionPage> createState() => _AccountSelectionPageState();
}

class _AccountSelectionPageState extends State<AccountSelectionPage> {
  late final Set<String> selected = {...widget.selected};

  @override
  Widget build(BuildContext context) => CupertinoPageScaffold(
    navigationBar: CupertinoNavigationBar(
      middle: Text(widget.title),
      trailing: CupertinoButton(
        padding: EdgeInsets.zero,
        onPressed: () => Navigator.pop(context, selected),
        child: Text(L10n.of(context).continueAction),
      ),
    ),
    child: SafeArea(
      child: ListView(
        children: [
          CupertinoFormSection.insetGrouped(
            children: [
              for (final account in widget.accounts)
                CupertinoListTile(
                  title: Text(account.display),
                  subtitle: Text(account.e164),
                  trailing: CupertinoSwitch(
                    value: selected.contains(account.e164),
                    onChanged: (enabled) => setState(() {
                      if (enabled) {
                        selected.add(account.e164);
                      } else {
                        selected.remove(account.e164);
                      }
                    }),
                  ),
                ),
            ],
          ),
        ],
      ),
    ),
  );
}
