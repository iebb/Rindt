import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../models/account.dart';
import '../voice/ios_backend.dart';
import 'server_reception.dart';
import 'account_selection_page.dart';

class JochenSettingsPage extends StatefulWidget {
  const JochenSettingsPage({
    super.key,
    required this.state,
    this.signIn = false,
  });
  final AppState state;
  final bool signIn;

  @override
  State<JochenSettingsPage> createState() => _JochenSettingsPageState();
}

class _JochenSettingsPageState extends State<JochenSettingsPage>
    with WidgetsBindingObserver {
  final _url = TextEditingController();
  final _token = TextEditingController();
  bool _callkit = true;
  bool _busy = true;
  String? _error;
  String? _success;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.state.addListener(_changed);
    widget.state.iosBackend.addListener(_changed);
    _url.addListener(_formChanged);
    _token.addListener(_formChanged);
    _load();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _formChanged() {
    if (!mounted) return;
    setState(() {
      _error = null;
      _success = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.state.iosBackend.refresh().catchError((Object _) {});
    }
  }

  Future<void> _load() => _run(() async {
    final backend = widget.state.iosBackend;
    await backend.refresh();
    if (!mounted) return;
    _url.text = backend.url.isEmpty
        ? widget.state.current?.jochenUrl ?? ''
        : backend.url;
    _token.text = backend.token;
    _callkit = backend.callkitEnabled;
    if (backend.configured &&
        backend.notificationAuthorization == 'notDetermined') {
      await backend.requestNotifications();
    }
  });

  String _errorText(String code) {
    final l = L10n.of(context);
    return switch (code) {
      'invalid_url' || 'invalid_configuration' => l.jochenInvalidUrl,
      'invalid_token' || 'unauthorized' => l.jochenInvalidToken,
      'pairing_pending' => l.jochenPairingPending,
      'registration_limit' => l.jochenRegistrationLimit,
      'no_server_accounts' => l.jochenNoAccounts,
      'no_accounts_to_upload' => l.jochenNothingToUpload,
      'credentials_required' || 'invalid_accounts' => l.jochenVerifyAccount,
      'call_in_progress' => l.jochenInCall,
      'configuration_in_progress' => l.accountOperationInProgress,
      'server_update_required' || 'unsupported_server' => l.jochenUpdateServer,
      'invalid_response' => l.jochenInvalidResponse,
      'tls_error' => l.jochenTlsError,
      _ => l.jochenConnectionFailed,
    };
  }

  Future<void> _run(Future<void> Function() operation) async {
    setState(() {
      _busy = true;
      _error = null;
      _success = null;
    });
    try {
      await operation();
    } on PlatformException catch (error) {
      if (mounted && error.code != 'operation_cancelled') {
        setState(() => _error = _errorText(error.code));
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = L10n.of(context).jochenConnectionFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect({
    bool upload = false,
    bool syncAccounts = false,
    bool saveSettings = false,
  }) async {
    final normalized = IosBackend.normalizeUrl(_url.text);
    if (normalized == null) {
      setState(() => _error = L10n.of(context).jochenInvalidUrl);
      return;
    }
    if (_token.text.trim().isEmpty) {
      await _getDeviceToken();
      return;
    }
    final savedSettings =
        saveSettings &&
        widget.state.iosBackend.configured &&
        normalized == widget.state.iosBackend.url;
    FocusManager.instance.primaryFocus?.unfocus();
    await _run(() async {
      if (saveSettings) {
        await widget.state.saveJochenSettings(
          url: normalized,
          token: _token.text.trim(),
          callkitEnabled: _callkit,
        );
      } else {
        Set<String>? uploadNumbers;
        final pending = widget.state.accountsForJochenUpload(normalized);
        if (upload && pending.length > 1) {
          uploadNumbers = await _chooseAccounts(
            pending,
            L10n.of(context).jochenUpload,
            pending.map((a) => a.e164).toSet(),
          );
          if (uploadNumbers == null) return;
        }
        await widget.state.connectJochen(
          url: normalized,
          token: _token.text.trim(),
          callkitEnabled: _callkit,
          upload: upload,
          uploadNumbers: uploadNumbers,
          chooseNumbers: (accounts) => _chooseAccounts(
            accounts,
            L10n.of(context).jochenSyncServerAccounts,
            widget.state.iosBackend.url == normalized &&
                    widget.state.iosBackend.accountNumbers.isNotEmpty
                ? widget.state.iosBackend.accountNumbers.toSet()
                : accounts.map((a) => a.e164).toSet(),
          ),
        );
      }
      if (!mounted) return;
      _url.text = widget.state.iosBackend.url;
      _token.text = widget.state.iosBackend.token;
      if (widget.signIn) {
        Navigator.of(context).pop();
      } else {
        setState(
          () => _success = savedSettings
              ? L10n.of(context).jochenSaved
              : upload || syncAccounts
              ? L10n.of(context).jochenSynced
              : L10n.of(context).jochenConnected,
        );
      }
    });
  }

  Future<void> _getDeviceToken() async {
    final normalized = IosBackend.normalizeUrl(_url.text);
    if (normalized == null) {
      setState(() => _error = L10n.of(context).jochenInvalidUrl);
      return;
    }
    await _run(() async {
      final key = await widget.state.iosBackend.provisionDevice(normalized);
      if (!mounted) return;
      _token.text = key;
      _success = L10n.of(context).jochenPairingPending;
    });
  }

  Future<Set<String>?> _chooseAccounts(
    List<SavedAccount> accounts,
    String title,
    Set<String> selected,
  ) {
    if (!mounted) return Future.value(null);
    return Navigator.of(context).push<Set<String>>(
      CupertinoPageRoute<Set<String>>(
        builder: (_) => AccountSelectionPage(
          title: title,
          accounts: accounts,
          selected: selected,
        ),
      ),
    );
  }

  Widget? _accountAction(SavedAccount account) {
    final state = widget.state;
    if (state.accountNeedsServerRestore(account)) {
      return ServerReceptionButton(state: state, account: account, busy: _busy);
    }
    if (!state.accountNeedsRelogin(account)) {
      if (state.iosBackend.connected &&
          !state.accountNeedsJochenSync(account) &&
          state.routerStatusFor(account).failed) {
        return Text(
          L10n.of(context).connectionRetryingAutomatically,
          style: TextStyle(
            fontSize: 13,
            color: CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        );
      }
      return null;
    }
    return CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: _busy || widget.state.accountActionsBlocked
          ? null
          : () {
              widget.state.beginRelogin(account);
              Navigator.of(context).pop();
            },
      child: Text(L10n.of(context).relogin),
    );
  }

  String _accountStatus(SavedAccount account) {
    final l = L10n.of(context), state = widget.state;
    if (account.jochenUrl == state.iosBackend.url) {
      return serverReceptionLabel(state, account, l);
    }
    if (state.accountNeedsRelogin(account)) return l.loginExpired;
    if (state.accountNeedsJochenSync(account)) return l.jochenSyncPending;
    final status = state.routerStatusFor(account);
    if (state.accountIsLocal(account) && status.online) return l.localReception;
    if (status.state == 'paused') return l.serverReceptionPaused;
    if (status.online) return l.routerOnline;
    if (status.state == 'reconnecting') return l.routerReconnecting;
    if (status.connecting) return l.routerConnecting;
    if (status.failed) return l.routerFailed;
    return l.routerOffline;
  }

  Widget _statusLabel(String text, {required bool ready, TextStyle? style}) {
    if (!ready) return Text(text, style: style);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          CupertinoIcons.check_mark_circled_solid,
          size: 15,
          color: CupertinoColors.systemGreen.resolveFrom(context),
        ),
        const SizedBox(width: 5),
        Flexible(child: Text(text, style: style)),
      ],
    );
  }

  Widget _accountSubtitle(SavedAccount account) {
    final status = _accountStatus(account);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(account.e164),
        _statusLabel(
          status,
          ready:
              widget.state.iosBackend.connected &&
              status == L10n.of(context).serverReceptionReady,
          style: TextStyle(
            color: widget.state.accountNeedsRelogin(account)
                ? CupertinoColors.destructiveRed.resolveFrom(context)
                : CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        ),
        if (serverReceptionHint(
          widget.state,
          account,
          L10n.of(context),
        ).isNotEmpty)
          Text(
            serverReceptionHint(widget.state, account, L10n.of(context)),
            style: TextStyle(
              fontSize: 12,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
          ),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.state.removeListener(_changed);
    widget.state.iosBackend.removeListener(_changed);
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final backend = widget.state.iosBackend;
    final actionBlocked = _busy || widget.state.accountActionsBlocked;
    final url = IosBackend.normalizeUrl(_url.text) ?? _url.text.trim();
    final uploadAccounts = widget.state.accountsForJochenUpload(url);
    final serverAccounts = widget.state.accounts
        .where((a) => a.jochenUrl == backend.url && !a.pendingJochenSync)
        .toList();
    final canUpload = !widget.signIn && uploadAccounts.isNotEmpty;
    final changed =
        url != backend.url ||
        _token.text.trim() != backend.token ||
        _callkit != backend.callkitEnabled;
    final uploadIsPrimary = canUpload && backend.configured && !changed;
    final showPrimary =
        !backend.configured || widget.signIn || changed || uploadIsPrimary;
    final status = switch (backend.connectionState) {
      'connected' => l.jochenConnected,
      'connecting' || 'reconnecting' => l.jochenConnecting,
      'failed' => l.jochenConnectionFailed,
      _ => l.jochenDisconnected,
    };
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(widget.signIn ? l.jochenLogin : l.jochenServer),
      ),
      child: SafeArea(
        child: ListView(
          children: [
            CupertinoFormSection.insetGrouped(
              children: [
                CupertinoTextFormFieldRow(
                  controller: _url,
                  prefix: Text(l.jochenUrl),
                  placeholder: 'https://jochen.example.com',
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enabled: !_busy,
                ),
                CupertinoListTile(
                  title: Text(l.jochenDeviceKey),
                  subtitle: Text(l.jochenDeviceKeyHelp),
                  trailing: CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: actionBlocked ? null : _getDeviceToken,
                    child: Text(l.jochenGetDeviceKey),
                  ),
                ),
                if (_token.text.startsWith('rindt_'))
                  CupertinoListTile(
                    title: Text(l.jochenCopyDeviceKey),
                    trailing: CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: _token.text.trim()),
                        );
                        if (mounted) {
                          setState(() => _success = l.jochenDeviceKeyCopied);
                        }
                      },
                      child: const Icon(CupertinoIcons.doc_on_doc),
                    ),
                  ),
                CupertinoTextFormFieldRow(
                  controller: _token,
                  prefix: Text(l.jochenToken),
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enabled: !_busy,
                ),
                CupertinoListTile(
                  title: Text(l.jochenCallkit),
                  trailing: CupertinoSwitch(
                    value: _callkit,
                    onChanged: _busy
                        ? null
                        : (value) => setState(() {
                            _callkit = value;
                            _error = null;
                            _success = null;
                          }),
                  ),
                ),
              ],
            ),
            if (backend.configured)
              CupertinoFormSection.insetGrouped(
                children: [
                  CupertinoListTile(
                    title: Text(l.jochenConnection),
                    subtitle:
                        backend.connectionState == 'failed' &&
                            {
                              'unauthorized',
                              'invalid_configuration',
                              'tls_error',
                              'unsupported_server',
                              'invalid_response',
                            }.contains(backend.errorCode)
                        ? Text(_errorText(backend.errorCode))
                        : null,
                    additionalInfo: _statusLabel(
                      status,
                      ready:
                          backend.connected &&
                          backend.connectionState == 'connected',
                    ),
                    trailing:
                        !backend.connected &&
                            !{
                              'connecting',
                              'reconnecting',
                            }.contains(backend.connectionState)
                        ? CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: _busy
                                ? null
                                : () => _run(backend.refresh),
                            child: Text(l.retry),
                          )
                        : null,
                  ),
                  CupertinoListTile(
                    title: Text(l.jochenNotificationPermission),
                    additionalInfo: Text(
                      backend.notificationsAllowed
                          ? l.jochenEnabled
                          : l.jochenDisabled,
                    ),
                    trailing: backend.notificationsAllowed
                        ? null
                        : CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: _busy
                                ? null
                                : () => _run(backend.openNotificationSettings),
                            child: Text(l.jochenOpenSettings),
                          ),
                  ),
                  if (backend.pushErrorCode.isNotEmpty)
                    CupertinoListTile(
                      title: Text(l.jochenPushService),
                      additionalInfo: Text(l.jochenUnavailable),
                    ),
                  if (backend.callkitEnabled &&
                      backend.callkitErrorCode.isNotEmpty)
                    CupertinoListTile(
                      title: Text(l.jochenBackgroundCalls),
                      additionalInfo: Text(l.jochenUnavailable),
                    ),
                ],
              ),
            if (uploadAccounts.isNotEmpty && !widget.signIn)
              CupertinoFormSection.insetGrouped(
                header: Text(l.jochenPendingAccounts),
                children: [
                  for (final account in uploadAccounts)
                    CupertinoListTile(
                      title: Text(account.display),
                      subtitle: _accountSubtitle(account),
                      trailing: _accountAction(account),
                    ),
                ],
              ),
            if (backend.configured)
              CupertinoFormSection.insetGrouped(
                header: Text(l.jochenAccounts),
                children: [
                  if (serverAccounts.isEmpty)
                    CupertinoListTile(title: Text(l.jochenNoAccounts)),
                  for (final account in serverAccounts)
                    CupertinoListTile(
                      title: Text(account.display),
                      subtitle: _accountSubtitle(account),
                      trailing: _accountAction(account),
                    ),
                ],
              ),
            if (_error != null || _success != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  _error ?? _success!,
                  style: TextStyle(
                    color: _error == null
                        ? CupertinoColors.secondaryLabel.resolveFrom(context)
                        : CupertinoColors.destructiveRed.resolveFrom(context),
                  ),
                ),
              ),
            if (showPrimary)
              Padding(
                padding: const EdgeInsets.all(20),
                child: CupertinoButton.filled(
                  onPressed: actionBlocked
                      ? null
                      : () => _connect(
                          upload: uploadIsPrimary,
                          saveSettings:
                              backend.configured && changed && !widget.signIn,
                        ),
                  child: _busy
                      ? const CupertinoActivityIndicator(
                          color: CupertinoColors.white,
                        )
                      : Text(
                          !backend.configured || widget.signIn
                              ? l.jochenLogin
                              : changed
                              ? l.jochenSave
                              : l.jochenUpload,
                        ),
                ),
              ),
            if (backend.configured && !widget.signIn && !changed)
              CupertinoButton(
                onPressed: actionBlocked
                    ? null
                    : () => _connect(syncAccounts: true),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_busy && !showPrimary) ...[
                      const CupertinoActivityIndicator(radius: 7),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      l.jochenSyncServerAccounts,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                ),
              ),
            if (canUpload && !uploadIsPrimary)
              CupertinoButton(
                onPressed: actionBlocked ? null : () => _connect(upload: true),
                child: Text(
                  backend.configured && url == backend.url
                      ? l.jochenUpload
                      : l.jochenUploadAndConnect,
                ),
              ),
            if (backend.configured && widget.state.accounts.isEmpty)
              CupertinoButton(
                onPressed: actionBlocked
                    ? null
                    : () {
                        widget.state.beginAddAccount();
                        Navigator.of(context).pop();
                      },
                child: Text(l.jochenPhoneLogin),
              ),
            if (backend.configured)
              CupertinoButton(
                onPressed: actionBlocked
                    ? null
                    : () => _run(() async {
                        await widget.state.disconnectJochen();
                        if (context.mounted) Navigator.of(context).pop();
                      }),
                child: Text(
                  l.jochenRemove,
                  style: TextStyle(
                    color: CupertinoColors.destructiveRed.resolveFrom(context),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
