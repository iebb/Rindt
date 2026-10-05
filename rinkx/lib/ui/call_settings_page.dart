import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../l10n/app_localizations.dart';
import '../models/account.dart';
import 'server_reception.dart';

Future<void> showOutgoingAccountPicker(
  BuildContext context,
  AppState state, {
  bool makeDefault = false,
}) async {
  final l = L10n.of(context);
  final selected = makeDefault
      ? state.defaultOutgoingAccount
      : state.outgoingAccount;
  final account = await showCupertinoModalPopup<SavedAccount>(
    context: context,
    builder: (context) => CupertinoActionSheet(
      title: Text(makeDefault ? l.defaultOutgoingNumber : l.outgoingNumber),
      actions: [
        for (final account in state.accounts)
          CupertinoActionSheetAction(
            isDefaultAction: account.e164 == selected?.e164,
            onPressed: () => Navigator.pop(context, account),
            child: Text(
              account.label.isEmpty
                  ? account.e164
                  : '${account.label}  ${account.e164}',
            ),
          ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.pop(context),
        child: Text(l.cancel),
      ),
    ),
  );
  if (account != null) {
    await state.selectOutgoingAccount(account, makeDefault: makeDefault);
  }
}

class OutgoingAccountButton extends StatelessWidget {
  const OutgoingAccountButton({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) => CupertinoButton(
    padding: EdgeInsets.zero,
    onPressed: state.accountActionsBlocked
        ? null
        : () => showOutgoingAccountPicker(context, state),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            state.outgoingAccount?.display ?? '',
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: CupertinoColors.label.resolveFrom(context),
            ),
          ),
        ),
        const SizedBox(width: 6),
        const Icon(CupertinoIcons.chevron_down, size: 14),
      ],
    ),
  );
}

class CallSettingsPage extends StatefulWidget {
  const CallSettingsPage({super.key, required this.state});
  final AppState state;

  @override
  State<CallSettingsPage> createState() => _CallSettingsPageState();
}

class _CallSettingsPageState extends State<CallSettingsPage> {
  String? _error;

  Future<void> _setIncoming(SavedAccount account, bool enabled) async {
    setState(() => _error = null);
    try {
      await widget.state.setIncomingEnabled(account, enabled);
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(
        () => _error =
            {
              'unsupported_server',
              'server_update_required',
            }.contains(error.code)
            ? L10n.of(context).jochenUpdateServer
            : L10n.of(context).incomingPreferenceFailed,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final l = L10n.of(context);
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(middle: Text(l.callSettings)),
      child: SafeArea(
        child: ListenableBuilder(
          listenable: s,
          builder: (context, _) => ListView(
            children: [
              CupertinoFormSection.insetGrouped(
                children: [
                  CupertinoListTile(
                    title: Text(l.defaultOutgoingNumber),
                    additionalInfo: Text(
                      s.defaultOutgoingAccount?.display ?? '',
                    ),
                    trailing: const CupertinoListTileChevron(),
                    onTap: s.accountActionsBlocked
                        ? null
                        : () => showOutgoingAccountPicker(
                            context,
                            s,
                            makeDefault: true,
                          ),
                  ),
                ],
              ),
              CupertinoFormSection.insetGrouped(
                header: Text(l.receiveOnThisPhone),
                children: [
                  for (final account in s.accounts) ...[
                    CupertinoListTile(
                      title: Text(account.display),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(account.e164),
                          if (s.usesIosBackend &&
                              account.jochenUrl == s.iosBackend.url)
                            Text(serverReceptionLabel(s, account, l)),
                        ],
                      ),
                      trailing:
                          s.usesIosBackend &&
                              {'telegram', 'none'}.contains(
                                s.iosBackend.incomingRoutes[account.e164],
                              )
                          ? null
                          : CupertinoSwitch(
                              value: s.incomingEnabled(account),
                              onChanged:
                                  s.accountActionsBlocked ||
                                      s.accountNeedsJochenSync(account)
                                  ? null
                                  : (value) => _setIncoming(account, value),
                            ),
                    ),
                    if (s.accountNeedsServerRestore(account))
                      CupertinoListTile(
                        title: Text(account.display),
                        trailing: ServerReceptionButton(
                          state: s,
                          account: account,
                        ),
                      ),
                    if (s.canTakeOverAccountLocally(account))
                      CupertinoListTile(
                        title: Text(account.display),
                        trailing: CupertinoButton(
                          padding: EdgeInsets.zero,
                          onPressed: s.accountActionsBlocked
                              ? null
                              : () => s.takeOverLocally(account),
                          child: Text(l.localTakeover),
                        ),
                      ),
                  ],
                ],
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: CupertinoColors.destructiveRed.resolveFrom(
                        context,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
