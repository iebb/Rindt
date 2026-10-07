import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../l10n/app_localizations.dart';
import '../models/account.dart';
import '../voice/ios_backend.dart';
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
  static const _voice = MethodChannel('rinkx/voice');
  String? _error;
  bool _diagnosticsEnabled = false;
  bool _diagnosticsLoaded = false;
  bool _diagnosticsBusy = false;
  int _diagnosticsCallCount = 0;
  String? _diagnosticsError;
  bool _wasInCall = false;

  @override
  void initState() {
    super.initState();
    if (supportsIosBackend) {
      _wasInCall = widget.state.voice.inCall;
      widget.state.addListener(_callChanged);
      _loadDiagnostics();
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_callChanged);
    super.dispose();
  }

  void _callChanged() {
    final inCall = widget.state.voice.inCall;
    final ended = _wasInCall && !inCall;
    _wasInCall = inCall;
    if (ended) _loadDiagnostics();
  }

  void _readDiagnostics(Map<String, dynamic>? value) {
    if (value?['enabled'] is! bool || value?['callCount'] is! int) {
      throw const FormatException('Invalid call diagnostics status');
    }
    _diagnosticsEnabled = value!['enabled'] as bool;
    _diagnosticsCallCount = value['callCount'] as int;
    _diagnosticsLoaded = true;
  }

  Future<void> _loadDiagnostics() async {
    if (_diagnosticsBusy) return;
    setState(() {
      _diagnosticsBusy = true;
      _diagnosticsError = null;
    });
    try {
      final value = await _voice.invokeMapMethod<String, dynamic>(
        'getCallDiagnostics',
      );
      if (!mounted) return;
      setState(() => _readDiagnostics(value));
    } catch (_) {
      if (mounted) setState(() => _diagnosticsError = 'load');
    } finally {
      if (mounted) setState(() => _diagnosticsBusy = false);
    }
  }

  Future<void> _setDiagnostics(bool enabled) async {
    if (_diagnosticsBusy ||
        !_diagnosticsLoaded ||
        widget.state.accountActionsBlocked) {
      return;
    }
    setState(() {
      _diagnosticsBusy = true;
      _diagnosticsError = null;
    });
    try {
      final value = await _voice.invokeMapMethod<String, dynamic>(
        'setCallDiagnostics',
        {'enabled': enabled},
      );
      if (!mounted) return;
      setState(() => _readDiagnostics(value));
    } catch (_) {
      if (mounted) setState(() => _diagnosticsError = 'change');
    } finally {
      if (mounted) setState(() => _diagnosticsBusy = false);
    }
  }

  Future<void> _exportDiagnostics() async {
    if (_diagnosticsBusy ||
        !_diagnosticsLoaded ||
        _diagnosticsCallCount <= 0 ||
        widget.state.accountActionsBlocked) {
      return;
    }
    setState(() {
      _diagnosticsBusy = true;
      _diagnosticsError = null;
    });
    try {
      await _voice.invokeMethod<void>('shareCallDiagnostics');
    } catch (_) {
      if (mounted) setState(() => _diagnosticsError = 'export');
    } finally {
      if (mounted) setState(() => _diagnosticsBusy = false);
    }
  }

  Widget _diagnosticsSection(L10n l) {
    final blocked =
        _diagnosticsBusy ||
        !_diagnosticsLoaded ||
        widget.state.accountActionsBlocked;
    final error = switch (_diagnosticsError) {
      'load' => l.callDiagnosticsLoadFailed,
      'change' => l.callDiagnosticsChangeFailed,
      'export' => l.callDiagnosticsExportFailed,
      _ => null,
    };
    final canExport = !blocked && _diagnosticsCallCount > 0;
    return CupertinoFormSection.insetGrouped(
      footer: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l.callDiagnosticsHint),
          if (error != null)
            Row(
              children: [
                Expanded(
                  child: Text(
                    error,
                    style: TextStyle(
                      color: CupertinoColors.destructiveRed.resolveFrom(
                        context,
                      ),
                    ),
                  ),
                ),
                if (_diagnosticsError == 'load')
                  CupertinoButton(
                    padding: const EdgeInsets.only(left: 12),
                    onPressed: _diagnosticsBusy ? null : _loadDiagnostics,
                    child: Text(l.retry),
                  ),
              ],
            ),
        ],
      ),
      children: [
        CupertinoListTile(
          title: Text(l.callDiagnostics),
          additionalInfo: _diagnosticsBusy
              ? const CupertinoActivityIndicator()
              : null,
          trailing: CupertinoSwitch(
            value: _diagnosticsEnabled,
            onChanged: blocked ? null : _setDiagnostics,
          ),
        ),
        CupertinoListTile(
          title: Text(
            l.exportCallDiagnostics,
            style: TextStyle(
              color: canExport
                  ? CupertinoColors.activeBlue.resolveFrom(context)
                  : CupertinoColors.inactiveGray.resolveFrom(context),
            ),
          ),
          onTap: canExport ? _exportDiagnostics : null,
        ),
      ],
    );
  }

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
              if (supportsIosBackend) _diagnosticsSection(l),
            ],
          ),
        ),
      ),
    );
  }
}
