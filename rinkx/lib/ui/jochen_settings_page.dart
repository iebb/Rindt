import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../voice/ios_backend.dart';

class JochenSettingsPage extends StatefulWidget {
  const JochenSettingsPage({super.key, required this.state});
  final AppState state;

  @override
  State<JochenSettingsPage> createState() => _JochenSettingsPageState();
}

class _JochenSettingsPageState extends State<JochenSettingsPage> {
  final _url = TextEditingController();
  final _token = TextEditingController();
  bool _callkit = true;
  bool _busy = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.state.iosBackend.addListener(_statusChanged);
    _load();
  }

  void _statusChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    await _run(() async {
      await widget.state.iosBackend.refresh();
      if (!mounted) return;
      final backend = widget.state.iosBackend;
      _url.text = backend.url;
      _token.text = backend.token;
      _callkit = backend.callkitEnabled;
    });
  }

  Future<void> _run(Future<void> Function() operation) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await operation();
    } on PlatformException catch (error) {
      if (mounted) {
        setState(
          () => _error = error.code == 'notifications_denied'
              ? L10n.of(context).jochenNotificationsDenied
              : error.message ?? error.code,
        );
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save({bool remove = false}) async {
    final l10n = L10n.of(context);
    if (widget.state.voice.inCall) {
      setState(() => _error = l10n.jochenInCall);
      return;
    }
    final normalized = remove || _url.text.trim().isEmpty
        ? ''
        : IosBackend.normalizeUrl(_url.text);
    if (normalized == null) {
      setState(() => _error = l10n.jochenInvalidUrl);
      return;
    }
    if (normalized.isNotEmpty && _token.text.trim().isEmpty) {
      setState(() => _error = l10n.jochenMissingToken);
      return;
    }
    await _run(() async {
      await widget.state.configureIosBackend(
        url: normalized,
        token: normalized.isEmpty ? '' : _token.text.trim(),
        callkitEnabled: _callkit,
      );
      if (!mounted) return;
      _url.text = widget.state.iosBackend.url;
      _token.text = widget.state.iosBackend.token;
    });
  }

  @override
  void dispose() {
    widget.state.iosBackend.removeListener(_statusChanged);
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final backend = widget.state.iosBackend;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(middle: Text(l10n.jochenServer)),
      child: SafeArea(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
              child: Text(l10n.jochenDescription),
            ),
            CupertinoFormSection.insetGrouped(
              footer: Text(l10n.jochenCallkitHelp),
              children: [
                CupertinoTextFormFieldRow(
                  controller: _url,
                  prefix: Text(l10n.jochenUrl),
                  placeholder: 'https://jochen.example.com',
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enabled: !_busy,
                ),
                CupertinoTextFormFieldRow(
                  controller: _token,
                  prefix: Text(l10n.jochenToken),
                  placeholder: l10n.jochenTokenHint,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enabled: !_busy,
                ),
                CupertinoListTile(
                  title: Text(l10n.jochenCallkit),
                  trailing: CupertinoSwitch(
                    value: _callkit,
                    onChanged: _busy
                        ? null
                        : (value) => setState(() => _callkit = value),
                  ),
                ),
              ],
            ),
            CupertinoFormSection.insetGrouped(
              header: Text(l10n.jochenAccounts),
              footer: Text(l10n.jochenAccountsHelp),
              children: [
                if (widget.state.accounts.isEmpty)
                  CupertinoListTile(title: Text(l10n.jochenNoAccounts)),
                for (final account in widget.state.accounts)
                  CupertinoListTile(
                    title: Text(account.display),
                    subtitle: Text(account.e164),
                  ),
              ],
            ),
            CupertinoFormSection.insetGrouped(
              footer: Text(l10n.jochenSimulatorNote),
              children: [
                CupertinoListTile(
                  title: Text(
                    backend.connected
                        ? l10n.jochenConnected
                        : backend.configured
                        ? l10n.jochenConfigured
                        : l10n.jochenDirect,
                  ),
                  subtitle: backend.status.isEmpty
                      ? null
                      : Text(backend.status),
                  trailing: CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: _busy ? null : () => _run(backend.refresh),
                    child: Icon(
                      CupertinoIcons.refresh,
                      semanticLabel: l10n.jochenRefresh,
                    ),
                  ),
                ),
                CupertinoListTile(
                  title: Text(
                    backend.hasApnsToken
                        ? l10n.jochenApnsReady
                        : l10n.jochenApnsPending,
                  ),
                ),
                CupertinoListTile(
                  title: Text(
                    backend.hasVoipToken
                        ? l10n.jochenVoipReady
                        : l10n.jochenVoipPending,
                  ),
                ),
                CupertinoListTile(
                  title: Text(l10n.jochenPushPermission),
                  onTap: _busy
                      ? null
                      : () => _run(backend.requestNotifications),
                ),
              ],
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  _error!,
                  style: const TextStyle(color: CupertinoColors.destructiveRed),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(20),
              child: CupertinoButton.filled(
                onPressed: _busy ? null : _save,
                child: _busy
                    ? const CupertinoActivityIndicator()
                    : Text(l10n.jochenSave),
              ),
            ),
            if (backend.configured)
              CupertinoButton(
                onPressed: _busy ? null : () => _save(remove: true),
                child: Text(
                  l10n.jochenRemove,
                  style: const TextStyle(color: CupertinoColors.destructiveRed),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
