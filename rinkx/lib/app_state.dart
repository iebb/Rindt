import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'api/client.dart';
import 'app_theme.dart';
import 'crypto/codec.dart';
import 'models/account.dart';
import 'session/vault.dart';
import 'voice/dial_number.dart';
import 'voice/ios_backend.dart';
import 'voice/recordings.dart';
import 'voice/router_session.dart';

bool usesAutomaticDeviceVerification(TargetPlatform platform) =>
    platform != TargetPlatform.iOS;

Future<({String token, String detail})> requestDeviceVerificationToken(
  Future<Map<String, dynamic>?> Function() request,
) async {
  try {
    final result = await request();
    final token = '${result?['token'] ?? ''}';
    return (
      token: token,
      detail: token.isEmpty
          ? 'cmcc_token_failed CMCC returned an empty SSO token'
          : '',
    );
  } on PlatformException catch (error) {
    return (
      token: '',
      detail: '${error.code} ${error.message ?? 'CMCC token request failed'}',
    );
  }
}

List<SavedAccount> mergeJochenAccounts(
  List<SavedAccount> local,
  List<SavedAccount> remote,
  String url, {
  Set<String> uploaded = const {},
}) {
  final numbers = remote.map((a) => a.e164).toSet();
  return [
    for (final account in local)
      if (!numbers.contains(account.e164) &&
          (account.jochenUrl.isEmpty || account.pendingJochenSync))
        account,
    for (final account in remote)
      (() {
        final previous = local.where((a) => a.e164 == account.e164).firstOrNull;
        final pending = local
            .where((a) => a.e164 == account.e164 && a.pendingJochenSync)
            .firstOrNull;
        if (pending != null && !uploaded.contains(account.e164)) {
          return pending.copyWith(jochenUrl: url);
        }
        return account.copyWith(
          jochenUrl: url,
          pendingJochenSync: false,
          loginExpired:
              account.loginExpired ||
              account.httpToken.isEmpty ||
              (previous != null &&
                  previous.loginExpired &&
                  previous.httpToken == account.httpToken),
        );
      })(),
  ];
}

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState({IosBackend? iosBackend, Vault? vault})
    : iosBackend = iosBackend ?? IosBackend(),
      vault = vault ?? Vault() {
    voice.onBackendStatus = this.iosBackend.updateStatus;
    this.iosBackend.addListener(_backendChanged);
    WidgetsBinding.instance.addObserver(this);
    _messageSubscription = voice.messages
        .asyncMap(_storeIncomingMessage)
        .listen(null);
    _voiceSubscription = voice.changes.listen((_) => _voiceChanged());
    _callRecordSubscription = voice.callRecords
        .asyncMap(_storeCallRecord)
        .listen(null);
    ready = bootstrap();
  }

  final Vault vault;
  final api = CloudClient();
  final voice = RouterSession();
  final IosBackend iosBackend;
  late final Future<void> ready;
  late final StreamSubscription<void> _messageSubscription;
  late final StreamSubscription<void> _voiceSubscription;
  late final StreamSubscription<void> _callRecordSubscription;
  static const _deviceVerification = MethodChannel('rinkx/device-verification');
  static const _history = MethodChannel('rinkx/inbox-history');

  List<SavedAccount> accounts = [];
  SavedAccount? current;
  bool _allInboxes = false;
  final Map<String, List<Map<String, dynamic>>> _inboxCache = {};

  bool get allInboxes => _allInboxes && accounts.length > 1;

  List<Map<String, dynamic>> messagesForAccount(String owner) =>
      current != null && _messageAccountKey(current!) == owner
      ? records
      : _inboxCache[owner] ?? const [];

  List<Map<String, dynamic>> get inboxRecords => [
    for (final account in allInboxes ? accounts : [?current])
      for (final row in messagesForAccount(account.e164))
        {...row, 'accountKey': account.e164},
  ];

  Future<void> selectAllInboxes() async {
    if (accountActionsBlocked || accounts.length < 2) return;
    await _guard(() async {
      await _loadInboxCache();
      _allInboxes = true;
    });
  }

  Future<void> selectInbox(SavedAccount account) async {
    if (accountActionsBlocked) return;
    await switchAccount(account);
    if (current?.e164 == account.e164 && _allInboxes) {
      _allInboxes = false;
      notifyListeners();
    }
  }

  Future<void> _loadInboxCache() async {
    await Future.wait(
      accounts.map((account) async {
        final key = _messageAccountKey(account);
        if (key == current?.e164 || _inboxCache.containsKey(key)) return;
        final rows = await vault.loadMessages(key);
        _inboxCache.putIfAbsent(key, () => rows);
      }),
    );
  }

  String? _defaultOutgoingE164;
  String? _outgoingE164;
  List<Map<String, dynamic>> _outgoingHistory = [];

  SavedAccount? get defaultOutgoingAccount =>
      accounts.where((a) => a.e164 == _defaultOutgoingE164).firstOrNull ??
      current ??
      accounts.firstOrNull;
  SavedAccount? get outgoingAccount => !supportsIosBackend
      ? current
      : accounts.where((a) => a.e164 == _outgoingE164).firstOrNull ??
            defaultOutgoingAccount;
  List<Map<String, dynamic>> get dialCallHistory =>
      !supportsIosBackend || outgoingAccount?.e164 == current?.e164
      ? callHistory
      : _outgoingHistory;

  Future<void> _loadOutgoingPreference() async {
    if (!supportsIosBackend) return;
    _defaultOutgoingE164 = await vault.loadDefaultOutgoingE164();
    final account = outgoingAccount;
    _outgoingHistory = account == null
        ? []
        : await vault.loadCalls(account.e164);
  }

  Future<void> selectOutgoingAccount(
    SavedAccount account, {
    bool makeDefault = false,
  }) async {
    if (!supportsIosBackend ||
        accountActionsBlocked ||
        !accounts.any((a) => a.e164 == account.e164)) {
      return;
    }
    if (makeDefault) {
      _defaultOutgoingE164 = account.e164;
      await vault.saveDefaultOutgoingE164(account.e164);
    }
    _outgoingE164 = account.e164;
    _outgoingHistory = await vault.loadCalls(account.e164);
    notifyListeners();
  }

  bool incomingEnabled(SavedAccount account) =>
      !supportsIosBackend ||
      !iosBackend.hasIncomingPreferences ||
      iosBackend.incomingAccounts.contains(account.e164);

  Future<void> setIncomingEnabled(SavedAccount account, bool enabled) async {
    if (!supportsIosBackend || accountActionsBlocked) return;
    if (usesIosBackend &&
        {
          'telegram',
          'none',
        }.contains(iosBackend.incomingRoutes[account.e164])) {
      return;
    }
    final allowed = usesIosBackend
        ? _backendNumbers
        : accounts.map((a) => a.e164).toList();
    final selection = accounts
        .where(incomingEnabled)
        .map((a) => a.e164)
        .toSet();
    if (enabled) {
      selection.add(account.e164);
    } else {
      selection.remove(account.e164);
    }
    busy = true;
    notifyListeners();
    try {
      await iosBackend.setIncomingAccounts(
        allowed.where(selection.contains).toList(),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  String? localeCode;
  AppThemeMode themeMode = AppThemeMode.system;
  bool addingAccount = false;
  String? loginMobile;
  bool busy = false;
  String? notice;
  Map<String, dynamic> callStatus = {};
  Map<String, dynamic> showPhone = {};
  Map<String, dynamic> voipStatus = {};
  Map<String, dynamic> dialProfile = {};
  List<Map<String, dynamic>> records = [];
  List<Map<String, dynamic>> callHistory = [];
  Map<String, dynamic>? toast;
  Map<String, String>? _freeCallSession;
  bool _restoringFreeCall = false;
  Timer? _voiceReconnectTimer;
  String? _lastVoiceRetryAccount;
  Future<bool>? _voiceConnectTask;
  String? _voiceConnectAccount;
  int _voiceGeneration = 0;
  bool _changingBackend = false;
  bool _disposed = false;
  Future<void>? _parkingRefresh;
  int _parkingRevision = 0;
  final List<Map<String, dynamic>> _deferredMessages = [];
  final List<Map<String, dynamic>> _deferredCalls = [];
  final List<Map<String, dynamic>> _pendingToasts = [];
  Timer? _toastTimer;
  bool _preparingToast = false;

  bool get usesIosBackend => supportsIosBackend && iosBackend.configured;
  bool get accountOperationPending =>
      busy ||
      _changingBackend ||
      (supportsIosBackend &&
          (iosBackend.takeoverPending ||
              iosBackend.preparingAccount.isNotEmpty));
  bool get accountActionsBlocked => accountOperationPending || voice.inCall;
  bool get canDial {
    final account = outgoingAccount;
    return account != null &&
        !accountActionsBlocked &&
        !accountNeedsJochenSync(account) &&
        (!usesIosBackend ||
            !iosBackend.otherDeviceAccounts.contains(account.e164)) &&
        (accountNeedsRelogin(account) ||
            _canTakeOverAccount(account) ||
            routerStatusFor(account).online);
  }

  bool accountIsLocal(SavedAccount account) =>
      usesIosBackend &&
      (iosBackend.localAccounts.contains(account.e164) ||
          voice.accountStatuses[_messageAccountKey(account)]?.owner == 'local');

  bool accountNeedsServerRestore(SavedAccount account) =>
      usesIosBackend &&
      account.jochenUrl == iosBackend.url &&
      !iosBackend.otherDeviceAccounts.contains(account.e164) &&
      (accountIsLocal(account) ||
          iosBackend.returningAccounts.contains(account.e164) ||
          iosBackend.restorableAccounts.contains(account.e164));

  bool accountRestoringServer(SavedAccount account) =>
      iosBackend.restoringAccounts.contains(account.e164);

  bool _canTakeOverAccount(SavedAccount account) =>
      usesIosBackend &&
      account.jochenUrl == iosBackend.url &&
      !account.pendingJochenSync &&
      !accountNeedsRelogin(account) &&
      account.httpToken.isNotEmpty &&
      account.sipPasswordEnc.isNotEmpty;

  bool get canTakeOverLocally =>
      current != null && canTakeOverAccountLocally(current!);
  bool canTakeOverAccountLocally(SavedAccount account) =>
      _canTakeOverAccount(account) &&
      !iosBackend.connected &&
      !{
        'unauthorized',
        'invalid_configuration',
        'tls_error',
        'unsupported_server',
        'invalid_response',
      }.contains(iosBackend.errorCode) &&
      !accountIsLocal(account);
  bool get currentNeedsJochenSync =>
      current != null && accountNeedsJochenSync(current!);

  bool accountNeedsJochenSync(SavedAccount account) =>
      supportsIosBackend &&
      (account.pendingJochenSync ||
          (usesIosBackend && account.jochenUrl != iosBackend.url) ||
          (!usesIosBackend && account.jochenUrl.isNotEmpty));

  bool accountNeedsRelogin(SavedAccount account) {
    if (account.loginExpired) return true;
    // The server still has the old credentials until this verified local
    // account is uploaded. Do not send the user around the login flow again.
    if (account.pendingJochenSync) return false;
    final status = routerStatusFor(account);
    return supportsIosBackend &&
        (status.authExpired || status.errorCode == 'session_replaced');
  }

  List<SavedAccount> accountsForJochenUpload(String url) =>
      accounts.where((a) => a.jochenUrl != url || a.pendingJochenSync).toList();

  List<String> get _backendNumbers => accounts
      .where(
        (a) =>
            a.jochenUrl == iosBackend.url &&
            iosBackend.accountNumbers.contains(a.e164),
      )
      .map((a) => a.e164)
      .toList();

  bool get requiresManualRoaming =>
      !kIsWeb && !usesAutomaticDeviceVerification(defaultTargetPlatform);

  void _voiceChanged() {
    if (supportsIosBackend) {
      for (final account in List.of(accounts)) {
        if (!account.loginExpired &&
            !account.pendingJochenSync &&
            routerStatusFor(account).authExpired) {
          unawaited(
            _setLoginExpired(
              account.e164,
              true,
              expectedToken: account.httpToken,
              stopNative: false,
            ),
          );
        }
      }
    }
    notifyListeners();
    _scheduleVoiceReconnect();
    if (voice.callState == 'ended' &&
        _freeCallSession != null &&
        !_restoringFreeCall) {
      unawaited(_restoreAfterFreeCall());
    }
  }

  bool get _canReconnectVoice =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android &&
      !_disposed &&
      !accountOperationPending &&
      !voice.inCall &&
      _freeCallSession == null &&
      !_restoringFreeCall;

  SavedAccount? get _androidAccountToReconnect {
    final last = accounts.indexWhere((a) => a.e164 == _lastVoiceRetryAccount);
    for (var offset = 1; offset <= accounts.length; offset++) {
      final account = accounts[(last + offset) % accounts.length];
      final status = routerStatusFor(account);
      if (!account.loginExpired &&
          account.jochenUrl.isEmpty &&
          !account.pendingJochenSync &&
          account.sipPasswordEnc.isNotEmpty &&
          status.failed &&
          status.errorCode != 'account_limit') {
        return account;
      }
    }
    return null;
  }

  void _scheduleVoiceReconnect() {
    if (!_canReconnectVoice || _androidAccountToReconnect == null) {
      _voiceReconnectTimer?.cancel();
      _voiceReconnectTimer = null;
      return;
    }
    if (_voiceConnectTask != null || _voiceReconnectTimer != null) return;
    _voiceReconnectTimer = Timer(const Duration(seconds: 30), () {
      _voiceReconnectTimer = null;
      if (!_canReconnectVoice) return;
      final account = _androidAccountToReconnect;
      if (account != null) {
        _lastVoiceRetryAccount = account.e164;
        unawaited(_connectVoiceSession(force: true, target: account));
      }
    });
  }

  Future<void> _disconnectVoice() async {
    _voiceGeneration++;
    _voiceReconnectTimer?.cancel();
    _voiceReconnectTimer = null;
    _voiceConnectTask = null;
    await voice.logout();
    _inboxCache.clear();
  }

  Future<void> _startAndroidSyncService() async {
    try {
      await voice.startBackgroundSession();
    } on PlatformException catch (error) {
      // Android can deny a fresh foreground service while no activity is visible.
      voice.lastError = error.message ?? error.code;
    }
  }

  Future<void> _storeCallRecord(Map<String, dynamic> record) async {
    if (_changingBackend) {
      _deferredCalls.add(record);
      return;
    }
    final owner = _resolveEventAccountKey('${record['accountKey'] ?? ''}');
    if (owner.isEmpty) return;
    if (record['recordingUpdate'] == true) {
      final calls = await vault.loadCalls(owner);
      final previous = calls
          .where((call) => call['callUUID'] == record['callUUID'])
          .firstOrNull;
      if (previous == null) return;
      record = {
        ...previous,
        'recordingIds': {
          ...recordingIdsForCall(previous),
          ...recordingIdsForCall(record),
        }.toList(),
      };
    }
    final saved = await vault.saveCall(owner, {...record, 'accountKey': owner});
    if (current != null && _messageAccountKey(current!) == owner) {
      callHistory = saved;
    }
    if (outgoingAccount?.e164 == owner) _outgoingHistory = saved;
    notifyListeners();
  }

  Future<void> bootstrap() async {
    themeMode = await vault.loadThemeMode();
    if (supportsIosBackend) {
      try {
        await iosBackend.refresh();
      } catch (error) {
        notice = '$error';
      }
    }
    localeCode = await vault.loadLocale();
    notifyListeners();
    accounts = await vault.loadAll();
    // Migrate accounts paired before the per-account Jochen source was stored.
    if (usesIosBackend &&
        accounts.isNotEmpty &&
        accounts.every((a) => a.jochenUrl.isEmpty && !a.pendingJochenSync)) {
      accounts = accounts
          .map((a) => a.copyWith(jochenUrl: iosBackend.url))
          .toList();
      await vault.saveAll(accounts);
    }
    current = await vault.active();
    await _loadOutgoingPreference();
    if (current != null) {
      api.token = current!.httpToken;
      records = await vault.loadMessages(_messageAccountKey(current!));
      callHistory = await vault.loadCalls(_messageAccountKey(current!));
    }
    if (supportsIosBackend) {
      try {
        await iosBackend.syncAccounts(_backendNumbers);
        await iosBackend.initialize();
      } on PlatformException catch (error) {
        notice = error.message ?? error.code;
      }
    }
    if (current != null) {
      // On iOS, verify saved credentials before starting a local provider
      // session. Opening the app must not undo a login in the official app.
      if (usesIosBackend) await _connectCachedVoice();
      await _importHistory();
      if (!usesIosBackend) {
        await refreshStatus();
      }
      await refreshParkingStatus();
    } else {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        await _disconnectVoice();
      }
      await _syncSmsAccounts();
    }
    notifyListeners();
  }

  Future<void> configureIosBackend({
    required String url,
    required String token,
    required bool callkitEnabled,
  }) async {
    if (url.isEmpty) return disconnectJochen();
    return connectJochen(
      url: url,
      token: token,
      callkitEnabled: callkitEnabled,
    );
  }

  Future<void> saveJochenSettings({
    required String url,
    required String token,
    required bool callkitEnabled,
  }) async {
    final normalized = IosBackend.normalizeUrl(url);
    if (normalized == null) throw PlatformException(code: 'invalid_url');
    if (!usesIosBackend || normalized != iosBackend.url) {
      return connectJochen(
        url: normalized,
        token: token,
        callkitEnabled: callkitEnabled,
      );
    }
    _checkBackendChange();
    _changingBackend = true;
    notifyListeners();
    try {
      await iosBackend.configure(
        url: normalized,
        token: token,
        deviceId: iosBackend.deviceId,
        accounts: _backendNumbers,
        callkitEnabled: callkitEnabled,
      );
      await _connectCachedVoice();
      await _syncSmsAccounts();
    } finally {
      await _finishBackendChange();
    }
  }

  void _checkBackendChange() {
    if (voice.inCall) throw PlatformException(code: 'call_in_progress');
    if (accountOperationPending) {
      throw PlatformException(code: 'configuration_in_progress');
    }
  }

  Future<void> _finishBackendChange() async {
    _changingBackend = false;
    final messages = List<Map<String, dynamic>>.of(_deferredMessages);
    final calls = List<Map<String, dynamic>>.of(_deferredCalls);
    _deferredMessages.clear();
    _deferredCalls.clear();
    for (final message in messages) {
      await _storeIncomingMessage(message);
    }
    for (final call in calls) {
      await _storeCallRecord(call);
    }
    notifyListeners();
  }

  Future<void> connectJochen({
    required String url,
    required String token,
    required bool callkitEnabled,
    bool upload = false,
    Set<String>? uploadNumbers,
    Future<Set<String>?> Function(List<SavedAccount>)? chooseNumbers,
  }) async {
    _checkBackendChange();
    final normalized = IosBackend.normalizeUrl(url);
    if (normalized == null) throw PlatformException(code: 'invalid_url');
    final uploaded = <String>{};
    _changingBackend = true;
    notifyListeners();
    try {
      // Authenticate and discover accounts before changing any local login.
      var remote = await iosBackend.fetchAccounts(normalized, token);
      if (!upload && chooseNumbers != null && remote.length > 1) {
        final selection = await chooseNumbers(remote);
        if (selection == null) {
          throw PlatformException(code: 'operation_cancelled');
        }
        remote = remote.where((a) => selection.contains(a.e164)).toList();
      }
      if (voice.inCall) throw PlatformException(code: 'call_in_progress');
      if (upload) {
        final candidates = accountsForJochenUpload(normalized)
            .where(
              (a) => uploadNumbers == null || uploadNumbers.contains(a.e164),
            )
            .toList();
        if (candidates.isEmpty) {
          throw PlatformException(code: 'no_accounts_to_upload');
        }
        final prepared = <SavedAccount>[];
        for (var account in candidates) {
          if (account.httpToken.isEmpty || account.loginExpired) {
            throw PlatformException(code: 'credentials_required');
          }
          if (account.sipPasswordEnc.isEmpty) {
            try {
              final status = await CloudClient(
                token: account.httpToken,
              ).openVoipStatus().timeout(const Duration(seconds: 15));
              account = account.copyWith(
                sipPasswordEnc: '${status['sip_password'] ?? ''}',
              );
            } on ApiException catch (error) {
              if (error.isAuthenticationFailure) {
                await _setLoginExpired(
                  account.e164,
                  true,
                  expectedToken: account.httpToken,
                );
              }
              throw PlatformException(
                code: error.isAuthenticationFailure
                    ? 'credentials_required'
                    : 'connection_failed',
              );
            }
          }
          if (account.sipPasswordEnc.isEmpty) {
            throw PlatformException(code: 'credentials_required');
          }
          final serverAccount = remote
              .where((a) => a.e164 == account.e164)
              .firstOrNull;
          if (serverAccount != null && serverAccount.deviceId.isNotEmpty) {
            account = account.copyWith(
              deviceId: serverAccount.deviceId,
              phoneUuid: serverAccount.phoneUuid,
              authenticationCode: serverAccount.authenticationCode,
              csForward: serverAccount.csForward,
            );
          }
          prepared.add(account);
          uploaded.add(account.e164);
        }
        if (voice.inCall) throw PlatformException(code: 'call_in_progress');
        // Stop direct listeners before the server starts using the same account.
        await _disconnectVoice();
        await voice.syncSmsAccounts([]);
        // Once transfer starts, never silently resume a competing direct login
        // if the upload response or following reconnect is lost.
        accounts = accounts.map((a) {
          final replacement = prepared
              .where((p) => p.e164 == a.e164)
              .firstOrNull;
          return replacement?.copyWith(
                jochenUrl: normalized,
                pendingJochenSync: true,
              ) ??
              a;
        }).toList();
        await vault.saveAll(accounts);
        if (current != null) {
          current = accounts.firstWhere((a) => a.e164 == current!.e164);
        }
        final retained = normalized == iosBackend.url
            ? _backendNumbers.toSet()
            : <String>{};
        remote = await iosBackend.uploadAccounts(normalized, token, prepared);
        remote = remote
            .where(
              (a) => retained.contains(a.e164) || uploaded.contains(a.e164),
            )
            .toList();
      }
      if (voice.inCall) throw PlatformException(code: 'call_in_progress');
      await iosBackend.configure(
        url: normalized,
        token: token,
        deviceId: iosBackend.deviceId.isEmpty
            ? await vault.deviceId()
            : iosBackend.deviceId,
        accounts: remote.map((a) => a.e164).toList(),
        callkitEnabled: callkitEnabled,
      );
      final previous = current?.e164;
      accounts = mergeJochenAccounts(
        accounts,
        remote,
        normalized,
        uploaded: uploaded,
      );
      current =
          accounts
              .where(
                (a) =>
                    a.e164 == previous &&
                    (remote.isEmpty || a.jochenUrl == normalized),
              )
              .firstOrNull ??
          accounts.where((a) => a.jochenUrl == normalized).firstOrNull ??
          accounts.where((a) => a.e164 == previous).firstOrNull ??
          accounts.firstOrNull;
      await vault.saveAll(accounts);
      await vault.setActive(current?.e164);
      await _loadOutgoingPreference();
      api.token = current?.httpToken;
      addingAccount = false;
      loginMobile = null;
      callStatus = {};
      showPhone = {};
      voipStatus = {};
      records = current == null
          ? []
          : await vault.loadMessages(_messageAccountKey(current!));
      callHistory = current == null
          ? []
          : await vault.loadCalls(_messageAccountKey(current!));
      await _disconnectVoice();
      await _connectCachedVoice();
      await _syncSmsAccounts();
      // Denied notification permission must not undo a successful login.
      try {
        await iosBackend.requestNotifications();
      } on PlatformException {
        /* Status remains available in settings. */
      }
    } catch (_) {
      await _connectCachedVoice();
      await _syncSmsAccounts();
      rethrow;
    } finally {
      await _finishBackendChange();
    }
  }

  Future<void> disconnectJochen() async {
    _checkBackendChange();
    _changingBackend = true;
    notifyListeners();
    try {
      final oldUrl = iosBackend.url;
      await iosBackend.configure(
        url: '',
        token: '',
        deviceId: iosBackend.deviceId,
        accounts: [],
        callkitEnabled: iosBackend.callkitEnabled,
      );
      await _disconnectVoice();
      // A Jochen logout removes the local server login, not server-side accounts.
      accounts = accounts.where((a) => a.jochenUrl != oldUrl).toList();
      await vault.saveAll(accounts);
      current = await vault.active();
      await _loadOutgoingPreference();
      api.token = current?.httpToken;
      records = current == null
          ? []
          : await vault.loadMessages(_messageAccountKey(current!));
      callHistory = current == null
          ? []
          : await vault.loadCalls(_messageAccountKey(current!));
      callStatus = {};
      showPhone = {};
      voipStatus = {};
      await _connectCachedVoice();
      await _syncSmsAccounts();
    } finally {
      await _finishBackendChange();
    }
  }

  String _credentialRevision(SavedAccount account) =>
      sha256.convert(utf8.encode(account.httpToken)).toString();

  String _messageAccountKey(SavedAccount account) => account.e164;

  String accountKey(SavedAccount account) => _messageAccountKey(account);

  String _resolveEventAccountKey(String key) {
    final exact = accounts.where((account) => account.e164 == key).firstOrNull;
    if (exact != null) return exact.e164;
    final matches = accounts
        .where(
          (account) =>
              key.isNotEmpty &&
              (key == account.accountId || key == account.mobile),
        )
        .toList();
    return matches.length == 1 ? matches.single.e164 : '';
  }

  SavedAccount? accountForEventKey(String key) {
    final resolved = _resolveEventAccountKey(key);
    return accounts.where((a) => a.e164 == resolved).firstOrNull;
  }

  RouterAccountStatus routerStatusFor(SavedAccount account) {
    final status =
        voice.accountStatuses[account.e164] ??
        (accounts.where((a) => a.accountId == account.accountId).length == 1
            ? voice.accountStatuses[account.accountId]
            : null);
    if (usesIosBackend &&
        !accountIsLocal(account) &&
        account.jochenUrl == iosBackend.url &&
        !account.pendingJochenSync &&
        !iosBackend.connected) {
      switch (iosBackend.connectionState) {
        case 'connecting':
        case 'reconnecting':
          return RouterAccountStatus(
            'connecting',
            authExpired: status?.authExpired ?? false,
          );
        case 'failed':
          return RouterAccountStatus(
            'failed',
            authExpired: status?.authExpired ?? false,
            errorCode: iosBackend.errorCode,
          );
        default:
          return RouterAccountStatus(
            'offline',
            authExpired: status?.authExpired ?? false,
          );
      }
    }
    if (status != null) return status;
    if (account.e164 == voice.activeAccountKey) {
      return RouterAccountStatus(
        voice.loggedIn ? 'online' : voice.status,
        detail: voice.lastError ?? '',
      );
    }
    return const RouterAccountStatus('offline');
  }

  Future<void> _saveCurrent() async {
    final account = current;
    if (account == null) return;
    await vault.upsert(account);
    accounts = await vault.loadAll();
    for (final saved in accounts) {
      if (saved.e164 == account.e164) {
        current = saved;
        return;
      }
    }
  }

  Future<void> _storeIncomingMessage(Map<String, dynamic> message) async {
    if (_changingBackend) {
      _deferredMessages.add(message);
      return;
    }
    final selected = current;
    if (selected == null) return;
    final incomingKey = '${message['accountKey'] ?? ''}';
    final accountKey = incomingKey.isEmpty && accounts.length == 1
        ? _messageAccountKey(selected)
        : _resolveEventAccountKey(incomingKey);
    if (accountKey.isEmpty) return;
    final id = '${message['messageId'] ?? ''}';
    if (id.isEmpty) return;
    final previous = await vault.loadMessages(accountKey);
    final messageKey = '${message['messageKey'] ?? ''}';
    final duplicate = previous.any(
      (row) =>
          '${row['messageId']}' == id ||
          (row['messageAliases'] as List? ?? const []).contains(id) ||
          (messageKey.isNotEmpty && row['messageKey'] == messageKey),
    );
    final saved = await vault.saveMessage(accountKey, {
      ...message,
      'source': message['source'] ?? 'live',
    });
    _inboxCache[accountKey] = saved;
    if (current != null && _messageAccountKey(current!) == accountKey) {
      records = saved;
    }
    // Storage changes must reach an open conversation even when APNs already
    // showed the notification or another banner is still on screen.
    notifyListeners();
    final deleted = !saved.any(
      (row) =>
          '${row['messageId']}' == id ||
          (row['messageAliases'] as List? ?? const []).contains(id) ||
          (messageKey.isNotEmpty && row['messageKey'] == messageKey),
    );
    if (duplicate ||
        deleted ||
        message['source'] == 'history' ||
        message['notificationPresented'] == true) {
      if (duplicate || deleted || message['notificationPresented'] == true) {
        await iosBackend.claimMessagePresentation(
          id,
          account: accountKey,
          messageKey: messageKey,
        );
        await iosBackend.acknowledgeMessage(message);
      }
      return;
    }
    if (supportsIosBackend) {
      _pendingToasts.add({...message, 'accountKey': accountKey});
      await _showNextToast();
      return;
    }
    toast = {...message, 'accountKey': accountKey};
    final shownToast = toast;
    notifyListeners();
    _toastTimer?.cancel();
    _toastTimer = Timer(const Duration(seconds: 4), () {
      if (identical(toast, shownToast)) {
        toast = null;
        notifyListeners();
      }
    });
  }

  Future<void> deleteMessages(String owner, Iterable<String> messageIds) async {
    if (!supportsIosBackend) return;
    final ids = messageIds.toSet();
    final saved = await vault.deleteMessages(owner, ids);
    _inboxCache[owner] = saved;
    if (current != null && _messageAccountKey(current!) == owner) {
      records = saved;
    }
    bool deletedToast(Map<String, dynamic> message) =>
        '${message['accountKey'] ?? ''}' == owner &&
        ids.contains('${message['messageId'] ?? ''}');
    _pendingToasts.removeWhere(deletedToast);
    if (toast != null && deletedToast(toast!)) dismissToast();
    notifyListeners();
  }

  Future<void> _importHistory() async {
    final account = current;
    if (account == null || account.accountId.isEmpty) return;
    try {
      final raw = await _history.invokeListMethod<dynamic>('import', {
        'accountId': account.accountId,
      });
      if (raw == null || raw.isEmpty) return;
      final rows = raw
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final saved = await vault.saveMessages(account.e164, rows);
      _inboxCache[account.e164] = saved;
      if (current?.e164 == account.e164) records = saved;
      notifyListeners();
    } catch (_) {}
  }

  void dismissToast() {
    _toastTimer?.cancel();
    toast = null;
    notifyListeners();
    if (supportsIosBackend) unawaited(_showNextToast());
  }

  Future<void> _showNextToast() async {
    if (toast != null || _preparingToast) return;
    _preparingToast = true;
    try {
      while (_pendingToasts.isNotEmpty) {
        final message = _pendingToasts.removeAt(0);
        if (!await iosBackend.claimMessagePresentation(
          '${message['messageId']}',
          account: '${message['accountKey'] ?? ''}',
          messageKey: '${message['messageKey'] ?? ''}',
        )) {
          await iosBackend.acknowledgeMessage(message);
          continue;
        }
        toast = message;
        notifyListeners();
        _toastTimer = Timer(const Duration(seconds: 4), () {
          if (identical(toast, message)) dismissToast();
        });
        break;
      }
    } finally {
      _preparingToast = false;
    }
  }

  void flash(String? msg) {
    notice = msg;
    notifyListeners();
  }

  void _flash(String? msg) => flash(msg);

  Future<void> setThemeMode(AppThemeMode mode) async {
    themeMode = mode;
    notifyListeners();
    await vault.saveThemeMode(mode);
  }

  Future<void> setLocale(String code) async {
    if (code != 'en' && code != 'zh') return;
    localeCode = code;
    notifyListeners();
    await vault.saveLocale(code);
  }

  Future<T?> _guard<T>(Future<T> Function() fn) async {
    final wasBusy = busy;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      return await fn();
    } on ApiException catch (e) {
      _flash('${e.code} ${e.message}');
      return null;
    } catch (e) {
      _flash('$e');
      return null;
    } finally {
      busy = wasBusy;
      notifyListeners();
      _scheduleVoiceReconnect();
    }
  }

  Future<void> sendCodeWithCaptcha({
    required String country,
    required String mobile,
    required String captchaVerifyParam,
  }) async {
    await _guard(() async {
      await api.getCodeByImgCode(
        country: country,
        mobile: mobile,
        captchaVerifyParam: captchaVerifyParam,
      );
      _flash('Code sent');
    });
  }

  Future<bool> sendCode(String country, String mobile) async {
    return (await _guard(() async {
          await api.sendCode(country, mobile);
          _flash('Code sent');
          return true;
        })) ==
        true;
  }

  Future<bool> loginCode(String country, String mobile, String code) async {
    if (accountActionsBlocked) return false;
    final ok = await _guard(() async {
      final body = await api.loginByCode(country, mobile, code);
      await _persistLogin(country, mobile, body);
      return true;
    });
    return ok == true;
  }

  Future<bool> loginPassword(
    String country,
    String mobile,
    String password,
  ) async {
    if (accountActionsBlocked) return false;
    final ok = await _guard(() async {
      final body = await api.loginByPassword(
        country: country,
        countryName: 'China',
        mobile: mobile,
        passwordMd5: loginPasswordHash(password),
      );
      await _persistLogin(country, mobile, body);
      return true;
    });
    return ok == true;
  }

  Future<void> _persistLogin(
    String country,
    String mobile,
    Map<String, dynamic> body,
  ) async {
    final loginE164 = '+${country.replaceAll('+', '')}$mobile';
    final existing = accounts.where((a) => a.e164 == loginE164).firstOrNull;
    final device = existing != null && existing.deviceId.isNotEmpty
        ? existing.deviceId
        : vault.stableDeviceId('+${country.replaceAll('+', '')}$mobile');
    var user = <String, dynamic>{};
    try {
      user = await api.getUser();
    } catch (_) {}
    final account = SavedAccount(
      mobile: '${user['mobile'] ?? mobile}',
      countryCode: '${user['country_code'] ?? country}',
      httpToken: '${body['token'] ?? api.token ?? ''}',
      accountId: '${user['accountid'] ?? body['user_id'] ?? ''}',
      userId: '+${country.replaceAll('+', '')}${user['mobile'] ?? mobile}',
      phoneUuid: device,
      deviceId: device,
      avatarUrl: '${user['icon'] ?? user['imgUrl'] ?? ''}',
      csForward: existing?.csForward ?? '',
      authenticationCode: existing?.authenticationCode ?? '',
      loginExpired: false,
      jochenUrl: existing?.jochenUrl ?? '',
      pendingJochenSync: usesIosBackend,
    );
    await vault.upsert(account);
    accounts = await vault.loadAll();
    current = accounts.firstWhere((a) => a.e164 == account.e164);
    if (supportsIosBackend) {
      voice.updateAccountStatus(
        account.e164,
        'offline',
        authExpired: false,
        errorCode: '',
      );
    }
    if (supportsIosBackend &&
        !usesIosBackend &&
        existing == null &&
        iosBackend.hasIncomingPreferences) {
      await iosBackend.setIncomingAccounts([
        ...iosBackend.incomingAccounts,
        account.e164,
      ]);
    }
    await _loadOutgoingPreference();
    addingAccount = false;
    loginMobile = null;
    records = await vault.loadMessages(_messageAccountKey(account));
    callHistory = await vault.loadCalls(_messageAccountKey(account));
    await _importHistory();
    if (usesIosBackend) await _connectCachedVoice();
    await _refreshStatus(interactiveLogin: account);
  }

  void beginAddAccount() {
    if (accountActionsBlocked) return;
    addingAccount = true;
    loginMobile = null;
    api.token = null;
    notice = null;
    notifyListeners();
  }

  void beginRelogin(SavedAccount account) {
    if (accountActionsBlocked) return;
    addingAccount = true;
    loginMobile = account.mobile;
    api.token = null;
    notice = null;
    notifyListeners();
  }

  void cancelAddAccount() {
    if (accountOperationPending) return;
    addingAccount = false;
    loginMobile = null;
    api.token = current?.httpToken;
    notice = null;
    notifyListeners();
  }

  Future<void> switchAccount(SavedAccount account) async {
    if (accountActionsBlocked || current?.e164 == account.e164) return;
    await _guard(() async {
      if (!accounts.any((saved) => saved.e164 == account.e164)) return;
      if (current != null) _inboxCache[_messageAccountKey(current!)] = records;
      await vault.setActive(account.e164);
      current = accounts.firstWhere((saved) => saved.e164 == account.e164);
      api.token = current!.httpToken;
      callStatus = {};
      showPhone = {};
      voipStatus = {};
      dialProfile = {};
      records =
          _inboxCache[_messageAccountKey(account)] ??
          await vault.loadMessages(_messageAccountKey(account));
      callHistory = await vault.loadCalls(_messageAccountKey(account));
      await _importHistory();
      notifyListeners();
    });
  }

  Future<void> logout() async {
    if (accountActionsBlocked) return;
    await _guard(() async {
      final removed = current;
      if (removed != null) {
        if (!supportsIosBackend) {
          await voice.stopBackgroundAccount(removed.e164);
        }
        await vault.remove(removed.e164);
        _inboxCache.remove(removed.e164);
      }
      accounts = await vault.loadAll();
      current = accounts.isEmpty ? null : accounts.first;
      await _loadOutgoingPreference();
      api.token = current?.httpToken;
      callStatus = {};
      showPhone = {};
      voipStatus = {};
      records = [];
      callHistory = [];
      if (!supportsIosBackend && current == null) await _disconnectVoice();
      if (current != null) {
        records = await vault.loadMessages(_messageAccountKey(current!));
        callHistory = await vault.loadCalls(_messageAccountKey(current!));
        await _importHistory();
        if (usesIosBackend) {
          await _syncSmsAccounts();
          await _connectCachedVoice();
        } else {
          await _refreshStatus();
        }
      } else {
        await _syncSmsAccounts();
      }
      notifyListeners();
    });
  }

  Future<void> refreshStatus() async {
    if (accountActionsBlocked) return;
    final target = current;
    await _guard(() async {
      if (usesIosBackend) await iosBackend.refresh();
      if (current?.e164 != target?.e164 ||
          current?.httpToken != target?.httpToken ||
          current?.jochenUrl != target?.jochenUrl) {
        return;
      }
      await _refreshStatus();
    });
  }

  void _backendChanged() {
    if (!_disposed) notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(
        ready.then((_) async {
          if (!kIsWeb &&
              defaultTargetPlatform == TargetPlatform.android &&
              !_disposed &&
              !accountActionsBlocked &&
              accounts.any(
                (account) =>
                    !account.loginExpired &&
                    account.jochenUrl.isEmpty &&
                    routerStatusFor(account).state == 'offline',
              )) {
            await _guard(() => _syncSmsAccounts());
          }
          await refreshParkingStatus();
        }),
      );
    }
  }

  /// Refresh display state only. Hosting changes require an explicit setForward.
  Future<void> refreshParkingStatus() {
    if (_disposed || accountActionsBlocked || addingAccount) {
      return Future<void>.value();
    }
    return _parkingRefresh ??= _refreshParkingStatus().whenComplete(() {
      _parkingRefresh = null;
    });
  }

  Future<String?> _readParkingState(SavedAccount account) async {
    final client = createAccountClient(account);
    String? value(Map<String, dynamic> result) {
      final state = '${result['cs_forward'] ?? ''}';
      return const {'0', '1', '2'}.contains(state) ? state : null;
    }

    try {
      if (account.deviceId.isNotEmpty) {
        try {
          final result = await client
              .getCallStatus(account.deviceId)
              .timeout(const Duration(seconds: 10));
          final state = value(result);
          if (state != null) return state;
        } on ApiException catch (error) {
          if (supportsIosBackend && error.isAuthenticationFailure) {
            await _setLoginExpired(
              account.e164,
              true,
              expectedToken: account.httpToken,
            );
            return null;
          }
        } catch (_) {
          // Keep the cached value unless a status query succeeds.
        }
      }
      try {
        return value(
          await client.getShowPhoneInfo().timeout(const Duration(seconds: 10)),
        );
      } on ApiException catch (error) {
        if (supportsIosBackend && error.isAuthenticationFailure) {
          await _setLoginExpired(
            account.e164,
            true,
            expectedToken: account.httpToken,
          );
        }
        return null;
      } catch (_) {
        return null;
      }
    } finally {
      client.close();
    }
  }

  Future<void> _refreshParkingStatus() async {
    final revision = _parkingRevision;
    final targets = accounts
        .where((a) => !a.loginExpired && a.httpToken.isNotEmpty)
        .toList();
    final results = await Future.wait(targets.map(_readParkingState));
    if (_disposed ||
        revision != _parkingRevision ||
        accountActionsBlocked ||
        addingAccount) {
      return;
    }
    var changed = false;
    final updated = [...accounts];
    for (var i = 0; i < targets.length; i++) {
      final value = results[i];
      if (value == null) continue;
      final target = targets[i];
      final index = updated.indexWhere(
        (a) =>
            a.e164 == target.e164 &&
            a.httpToken == target.httpToken &&
            a.deviceId == target.deviceId &&
            a.jochenUrl == target.jochenUrl,
      );
      if (index < 0) continue;
      if (current?.e164 == target.e164) {
        callStatus = {...callStatus, 'cs_forward': value};
        showPhone = {...showPhone, 'cs_forward': value};
      }
      if (updated[index].csForward != value) {
        updated[index] = updated[index].copyWith(csForward: value);
        changed = true;
      }
    }
    if (!changed) return;
    accounts = updated;
    if (current != null) {
      current = updated.where((a) => a.e164 == current!.e164).firstOrNull;
    }
    notifyListeners();
    await vault.saveAll(updated);
  }

  @visibleForTesting
  CloudClient createAccountClient(SavedAccount account) =>
      CloudClient(token: account.httpToken);

  @visibleForTesting
  CloudClient createPublicClient() => CloudClient();

  Future<void> _refreshStatus({SavedAccount? interactiveLogin}) async {
    final target = current;
    if (target == null) return;
    if (supportsIosBackend && target.loginExpired) {
      await _syncSmsAccounts(interactiveLogin: interactiveLogin);
      return;
    }
    bool sameLogin() =>
        current?.e164 == target.e164 &&
        current?.httpToken == target.httpToken &&
        current?.jochenUrl == target.jochenUrl;
    bool stillSelected() =>
        sameLogin() && current?.loginExpired == target.loginExpired;
    if (target.httpToken.isEmpty) {
      await _setLoginExpired(
        target.e164,
        true,
        expectedToken: target.httpToken,
      );
      if (!sameLogin()) return;
      await _syncSmsAccounts(interactiveLogin: interactiveLogin);
      await _connectCachedVoice();
      notifyListeners();
      return;
    }
    final client = createAccountClient(target);
    try {
      await _guard(() async {
        var refreshed = target;
        Future<void> expireLogin() => _setLoginExpired(
          target.e164,
          true,
          expectedToken: target.httpToken,
        );

        Future<Map<String, dynamic>> readStatus(
          Future<Map<String, dynamic>> Function() read,
          Map<String, dynamic> fallback,
        ) async {
          try {
            return await read().timeout(const Duration(seconds: 10));
          } on ApiException catch (error) {
            if (supportsIosBackend && error.isAuthenticationFailure) {
              await expireLogin();
            }
          } catch (_) {
            // Keep the previous status during transient failures.
          }
          return fallback;
        }

        try {
          final user = await client.getUser().timeout(
            const Duration(seconds: 10),
          );
          if (!stillSelected()) return;
          final mobile = '${user['mobile'] ?? target.mobile}';
          final country = '${user['country_code'] ?? target.countryCode}';
          if (mobile != target.mobile ||
              country.replaceAll('+', '') !=
                  target.countryCode.replaceAll('+', '')) {
            await expireLogin();
            return;
          }
          refreshed = target.copyWith(
            accountId: '${user['accountid'] ?? target.accountId}',
            userId: '+${country.replaceAll('+', '')}$mobile',
            avatarUrl: '${user['icon'] ?? user['imgUrl'] ?? target.avatarUrl}',
            loginExpired: false,
          );
        } on ApiException catch (error) {
          if (!stillSelected()) return;
          if (error.isAuthenticationFailure) {
            await expireLogin();
            return;
          }
        } catch (_) {}
        if (!stillSelected()) return;
        var device = refreshed.deviceId;
        if (device.isEmpty) {
          device = vault.newDeviceId();
          refreshed = refreshed.copyWith(deviceId: device, phoneUuid: device);
        }
        final nextCallStatus = await readStatus(
          () => client.getCallStatus(device),
          callStatus,
        );
        if (!stillSelected()) return;
        final nextShowPhone = await readStatus(
          client.getShowPhoneInfo,
          showPhone,
        );
        if (!stillSelected()) return;
        final nextVoipStatus = await readStatus(
          client.openVoipStatus,
          voipStatus,
        );
        if (!stillSelected()) return;
        final nextDialProfile = await readStatus(
          client.getProfile,
          dialProfile,
        );
        if (!stillSelected()) return;
        final saved = refreshed.copyWith(
          sipPasswordEnc:
              '${nextVoipStatus['sip_password'] ?? refreshed.sipPasswordEnc}',
          csForward:
              '${nextCallStatus['cs_forward'] ?? nextShowPhone['cs_forward'] ?? refreshed.csForward}',
          authenticationCode:
              '${nextCallStatus['authentication_code'] ?? refreshed.authenticationCode}',
        );
        final updated = accounts
            .map((a) => a.e164 == target.e164 ? saved : a)
            .toList();
        await vault.saveAll(updated);
        if (!stillSelected()) return;
        accounts = updated;
        current = saved;
        callStatus = nextCallStatus;
        showPhone = nextShowPhone;
        voipStatus = nextVoipStatus;
        dialProfile = nextDialProfile;
        if (records.isEmpty) await _importHistory();
      });
    } finally {
      client.close();
    }
    if (!stillSelected()) {
      if (supportsIosBackend && sameLogin() && current?.loginExpired == true) {
        await _syncSmsAccounts(interactiveLogin: interactiveLogin);
      }
      return;
    }
    await _syncSmsAccounts(interactiveLogin: interactiveLogin);
    if (current != null &&
        !voice.loggedIn &&
        (usesIosBackend ||
            ('${voipStatus['status'] ?? ''}' == '0' &&
                current!.sipPasswordEnc.isNotEmpty))) {
      try {
        await _connectVoiceSession();
      } catch (error) {
        voice.loggedIn = false;
        voice.status = 'failed';
        voice.lastError = '$error';
      }
      notifyListeners();
    }
  }

  Future<bool> setForward(bool on, {SavedAccount? account}) async {
    if (accountActionsBlocked) return false;
    final target = account ?? current;
    if (target == null) return false;
    // A late status response must not undo a newer user choice.
    _parkingRevision++;
    if (current?.e164 != target.e164) {
      await switchAccount(target);
      if (current?.e164 != target.e164) return false;
    }
    final changed = await _guard(() async {
      var device = current!.deviceId;
      if (device.isEmpty) {
        device = vault.newDeviceId();
        current = current!.copyWith(deviceId: device, phoneUuid: device);
        await _saveCurrent();
      }

      final client = createAccountClient(current!);
      try {
        if (on && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          await client
              .syncDevice(
                deviceId: device,
                userId: current!.accountId,
                deviceInfo: await voice.deviceInfo(),
              )
              .timeout(const Duration(seconds: 10));
        }
        if (on &&
            !current!.trusted &&
            !requiresManualRoaming &&
            !await _verifyDevice()) {
          return false;
        }
        await client.setVoip(on ? '2' : '1', device);
      } finally {
        client.close();
      }
      current = current!.copyWith(csForward: on ? '2' : '1');
      await _saveCurrent();
      await _syncSmsAccounts();
      return true;
    });
    return changed == true;
  }

  Future<bool> _verifyDevice() async {
    var device = current!.deviceId;
    if (device.isEmpty) {
      device = vault.newDeviceId();
      current = current!.copyWith(deviceId: device, phoneUuid: device);
      await _saveCurrent();
    }
    final tokenResult = await requestDeviceVerificationToken(
      () => _deviceVerification.invokeMapMethod<String, dynamic>('getSsoToken'),
    );
    final ssoToken = tokenResult.token;

    var primaryDetail = tokenResult.detail;
    if (ssoToken.isNotEmpty) {
      try {
        final response = await api.verificationTrustfulDevice(
          ssoToken: ssoToken,
          deviceId: device,
        );
        final rawBody = response['body'];
        final body = rawBody is Map
            ? Map<String, dynamic>.from(rawBody)
            : <String, dynamic>{};
        if ('${response['code']}' == '0' &&
            '${body['authentication_code']}' == '1') {
          callStatus = body;
          current = current!.copyWith(
            authenticationCode: '1',
            csForward: '${body['cs_forward'] ?? current!.csForward}',
          );
          await _saveCurrent();
          _flash('CMCC verification succeeded; this device is trusted.');
          return true;
        }
        primaryDetail = '${response['code']} ${response['msg'] ?? ''}'.trim();
      } on ApiException catch (error) {
        primaryDetail = error.toString();
      }
    }

    // The original client falls back to its network check only after CMCC fails.
    try {
      await api.primeIpVerification();
    } catch (_) {
      // Continue with securityVerify even when Google is unreachable.
    }
    await Future<void>.delayed(const Duration(seconds: 3));
    final result = await api.securityVerify(device);
    try {
      callStatus = await api.getCallStatus(device);
    } catch (_) {
      callStatus = result;
    }
    final auth =
        '${callStatus['authentication_code'] ?? result['authentication_code'] ?? ''}';
    current = current!.copyWith(
      authenticationCode: auth,
      csForward:
          '${callStatus['cs_forward'] ?? result['cs_forward'] ?? current!.csForward}',
    );
    await _saveCurrent();
    if (auth == '1') {
      _flash('Fallback verification succeeded; this device is trusted.');
      return true;
    }

    final detail = '${result['msg'] ?? result['message'] ?? ''}'.trim();
    final reason = detail.isNotEmpty ? detail : primaryDetail;
    _flash(
      reason.isEmpty
          ? 'Verification completed: this device remains untrusted.'
          : 'Verification failed: $reason',
    );
    return false;
  }

  Future<void> connectVoice([SavedAccount? target]) async {
    if ((target ?? current) == null || accountActionsBlocked) return;
    await _guard(() async {
      await _syncSmsAccounts();
      await _connectVoiceSession(force: true, target: target);
      _flash(voice.lastError);
    });
  }

  Future<void> takeOverLocally([SavedAccount? target]) async {
    final account = target ?? current;
    if (account == null ||
        !canTakeOverAccountLocally(account) ||
        accountActionsBlocked) {
      return;
    }
    await _guard(() async {
      await _prepareLocalAccount('foreground', account);
      _flash(voice.lastError);
    });
  }

  String? _preparingOutgoingAccount;
  bool preparingOutgoing(SavedAccount account) =>
      _preparingOutgoingAccount == account.e164 ||
      iosBackend.preparingAccount == account.e164;

  bool get canPrepareOutgoing =>
      outgoingAccount != null &&
      _canTakeOverAccount(outgoingAccount!) &&
      canDial &&
      iosBackend.outgoingReadyUntil(outgoingAccount!.e164) == null;

  Future<void> prepareOutgoing() async {
    if (!canPrepareOutgoing) return;
    final account = outgoingAccount!;
    _preparingOutgoingAccount = account.e164;
    try {
      await _guard(() async {
        voice.lastError = null;
        await _prepareLocalAccount('outgoing', account);
        _flash(voice.lastError);
      });
    } finally {
      _preparingOutgoingAccount = null;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> releaseLocalAccount([SavedAccount? target]) async {
    final account = target ?? current;
    if (account == null ||
        accountActionsBlocked ||
        !iosBackend.connected ||
        !accountNeedsServerRestore(account)) {
      return;
    }
    await _guard(() async {
      final result = await voice.releaseLocalAccount(account.e164);
      if (result.isNotEmpty) {
        iosBackend.updateStatus(result);
      } else {
        await iosBackend.refresh();
      }
    });
  }

  Future<bool> _prepareLocalAccount(
    String purpose,
    SavedAccount account,
  ) async {
    if (!_canTakeOverAccount(account) || voice.inCall) {
      return false;
    }
    // A prepared phone already owns a valid Router connection. Reuse it
    // instead of requesting another token and repeating the provider login.
    if (accountIsLocal(account) &&
        routerStatusFor(account).online &&
        account.phoneLoginToken.isNotEmpty) {
      return voice.login(
        e164: account.e164,
        csbToken: account.phoneLoginToken,
        sipPwd: decryptSipPassword(account.sipPasswordEnc),
        accountKey: account.e164,
        httpCredentialRevision: supportsIosBackend
            ? _credentialRevision(account)
            : null,
        takeoverPurpose: purpose,
      );
    }
    final generation = _voiceGeneration;
    bool stillCurrent() =>
        !_disposed &&
        generation == _voiceGeneration &&
        accounts.any(
          (a) =>
              a.e164 == account.e164 &&
              a.httpToken == account.httpToken &&
              a.jochenUrl == account.jochenUrl &&
              !accountNeedsJochenSync(a),
        );
    final client = createAccountClient(account);
    try {
      final result = await client
          .csbToken(account.e164)
          .timeout(const Duration(seconds: 15));
      if (!stillCurrent()) return false;
      final token = '${result['token'] ?? ''}';
      if (token.isEmpty) {
        throw ApiException('empty_token', 'No Router credential returned.');
      }
      final saved = await vault.updatePhoneLoginToken(account.e164, token);
      if (!saved || !stillCurrent()) return false;
      if (current?.e164 == account.e164) {
        current = current!.copyWith(phoneLoginToken: token);
      }
      accounts = accounts
          .map(
            (value) => value.e164 == account.e164
                ? value.copyWith(phoneLoginToken: token)
                : value,
          )
          .toList();
      return await voice.login(
        e164: account.e164,
        csbToken: token,
        sipPwd: decryptSipPassword(account.sipPasswordEnc),
        accountKey: account.e164,
        httpCredentialRevision: supportsIosBackend
            ? _credentialRevision(account)
            : null,
        takeoverPurpose: purpose,
      );
    } catch (error) {
      if (stillCurrent()) {
        if (error is ApiException && error.isAuthenticationFailure) {
          await _setLoginExpired(
            account.e164,
            true,
            expectedToken: account.httpToken,
          );
        }
        voice.lastError = error is PlatformException
            ? error.message ?? error.code
            : '$error';
      }
      return false;
    } finally {
      client.close();
    }
  }

  Future<bool> dial(String number) async {
    if (!canDial) return false;
    return await _guard(() => _dial(number)) ?? false;
  }

  Future<bool> _dial(String number) async {
    final account = outgoingAccount;
    final normalized =
        (supportsIosBackend ? normalizeIosDialNumber : normalizeDialNumber)(
          number,
          countryCode: account?.countryCode ?? '86',
        );
    if (account == null || normalized.isEmpty) return false;
    voice.lastError = null;
    var started = false;
    var reserved = false;
    final client = createAccountClient(account);
    final guest = createPublicClient();
    bool stillAvailable() =>
        !voice.inCall &&
        accounts.any(
          (a) => a.e164 == account.e164 && a.httpToken == account.httpToken,
        );
    try {
      if (supportsIosBackend) {
        await voice.reserveOutgoingCall(account.e164);
        reserved = true;
      }
      final freeNumbers = await guest.freeLoginNumbers();
      var authenticated = !accountNeedsRelogin(account);
      if (authenticated) {
        try {
          await client.getUser();
        } on ApiException catch (error) {
          if (!error.isAuthenticationFailure) rethrow;
          authenticated = false;
          await _setLoginExpired(
            account.e164,
            true,
            expectedToken: account.httpToken,
          );
        }
      }
      if (!authenticated && freeNumbers.contains(normalized)) {
        if (!stillAvailable()) return false;
        started = await _dialWithFreeAccount(normalized, account);
      } else {
        if (!authenticated) {
          throw ApiException('login_expired', 'Log in again before calling.');
        }
        final forbidden = await client.hasForbidCallPhone(normalized);
        if (forbidden['hasForbidCall'] == true ||
            forbidden['has_forbid_call_phone'] == true ||
            forbidden['forbid'] == true ||
            '${forbidden['value']}' == 'true') {
          throw ApiException('call_forbidden', 'This number cannot be called.');
        }
        dialProfile = await client.getProfile();
        final profiles = dialProfile['list'];
        final policy = profiles is List && profiles.firstOrNull is Map
            ? Map<String, dynamic>.from(profiles.first as Map)
            : dialProfile;
        final allowed = policy['allow_mo_voice'] ?? policy['allowMoVoice'];
        if ('$allowed' != '1') {
          throw ApiException(
            'voice_unavailable',
            'Cloud calling is not enabled for this account.',
          );
        }
        if (!stillAvailable()) return false;
        if (usesIosBackend) {
          if (!await _prepareLocalAccount('outgoing', account)) return false;
        } else if (supportsIosBackend) {
          if (!await _connectVoiceSession(target: account)) return false;
        } else if (!routerStatusFor(account).online) {
          return false;
        }
        started = await voice.dial(
          normalized,
          displayName: account.e164,
          e164: account.e164,
        );
      }
      return started;
    } on ApiException catch (error) {
      voice.lastError = '${error.code} ${error.message}';
      return false;
    } catch (error) {
      voice.lastError = error is PlatformException
          ? error.message ?? error.code
          : '$error';
      return false;
    } finally {
      client.close();
      guest.close();
      if (reserved && !started) {
        try {
          await voice.cancelPreparedCall(account.e164);
        } on PlatformException catch (error) {
          voice.lastError ??= error.message ?? error.code;
        }
      }
      notifyListeners();
    }
  }

  Future<bool> _dialWithFreeAccount(String number, SavedAccount account) async {
    final deviceId = account.deviceId.isNotEmpty
        ? account.deviceId
        : vault.newDeviceId();
    final guest = createPublicClient();
    final Map<String, dynamic> credentials;
    try {
      credentials = await guest.applyFreeAccount(
        number: number,
        deviceId: deviceId,
        deviceInfo: await voice.deviceInfo(),
      );
    } finally {
      guest.close();
    }
    final username = '${credentials['sipUserName'] ?? ''}';
    final password = '${credentials['sipPassword'] ?? ''}';
    final token = '${credentials['cstToken'] ?? ''}';
    if (username.isEmpty || password.isEmpty || token.isEmpty) {
      throw ApiException(
        'free_account_empty',
        'No temporary call account returned.',
      );
    }

    _freeCallSession = {
      'username': username,
      'deviceId': deviceId,
      'originalE164': account.e164,
    };
    final connected = await voice.login(
      e164: username,
      csbToken: token,
      sipPwd: password,
      accountKey: 'free:$deviceId',
      deviceId: deviceId,
      historyAccountKey: _messageAccountKey(account),
      outgoingAccount: supportsIosBackend ? account.e164 : null,
      registerGateway: false,
    );
    if (!connected) {
      await _restoreAfterFreeCall();
      return false;
    }
    final started = await voice.dial(
      number,
      displayName: username,
      e164: username,
    );
    if (!started) await _restoreAfterFreeCall();
    return started;
  }

  Future<void> _restoreAfterFreeCall() async {
    final session = _freeCallSession;
    if (session == null || _restoringFreeCall) return;
    _restoringFreeCall = true;
    final callError = voice.lastError;
    _freeCallSession = null;
    final guest = createPublicClient();
    try {
      await guest.recoverFreeAccount(
        username: session['username']!,
        deviceId: session['deviceId']!,
      );
    } catch (_) {
      // Recovery is best-effort; restoring the saved account is more important.
    } finally {
      guest.close();
    }
    try {
      if (supportsIosBackend) {
        await voice.finishTemporaryAccount(session['username']!);
      } else {
        await voice.stopBackgroundAccount('free:${session['deviceId']}');
      }
      await _connectVoiceSession(
        target: supportsIosBackend
            ? accounts
                  .where((a) => a.e164 == session['originalE164'])
                  .firstOrNull
            : null,
      );
    } finally {
      if (callError != null && callError.isNotEmpty) {
        voice.lastError = callError;
      }
      _restoringFreeCall = false;
      _scheduleVoiceReconnect();
      notifyListeners();
    }
  }

  Future<bool> _connectVoiceSession({
    bool force = false,
    SavedAccount? target,
  }) {
    final running = _voiceConnectTask;
    final requestedAccount = (target ?? current)?.e164;
    if (running != null) {
      if (requestedAccount == _voiceConnectAccount) {
        return running;
      }
      return running.then(
        (_) => _connectVoiceSession(force: force, target: target),
      );
    }
    _voiceConnectAccount = requestedAccount;
    _voiceReconnectTimer?.cancel();
    _voiceReconnectTimer = null;
    late final Future<bool> task;
    task = _performVoiceConnection(force, _voiceGeneration, target)
        .whenComplete(() {
          if (_voiceConnectTask == task) {
            _voiceConnectTask = null;
            _scheduleVoiceReconnect();
          }
        });
    _voiceConnectTask = task;
    return task;
  }

  Future<bool> _performVoiceConnection(
    bool force,
    int generation,
    SavedAccount? target,
  ) async {
    final account = target ?? current;
    if (_disposed || account == null) return false;
    final e164 = account.e164;
    if (account.jochenUrl.isNotEmpty &&
        (!usesIosBackend || account.jochenUrl != iosBackend.url)) {
      voice.loggedIn = false;
      voice.status = 'failed';
      return false;
    }
    if (usesIosBackend) {
      if (accountIsLocal(account)) return routerStatusFor(account).online;
      if (account.jochenUrl != iosBackend.url || account.pendingJochenSync) {
        voice.loggedIn = false;
        voice.status = 'failed';
        return false;
      }
      if (voice.loggedIn &&
          !force &&
          (!supportsIosBackend || voice.activeAccountKey == account.e164)) {
        return true;
      }
      // Jochen owns this account's provider session and refreshes its token.
      return voice.login(
        e164: e164,
        csbToken: '',
        sipPwd: '',
        accountKey: account.e164,
        httpCredentialRevision: supportsIosBackend
            ? _credentialRevision(account)
            : null,
      );
    }
    if (account.pendingJochenSync) return false;
    if (voice.inCall) return routerStatusFor(account).online;
    if (account.loginExpired ||
        (supportsIosBackend && accountNeedsRelogin(account))) {
      await voice.setBackgroundStatus('loginExpired');
      return false;
    }
    if (voice.loggedIn && !force && voice.activeAccountKey == account.e164) {
      return true;
    }
    bool stillCurrent() =>
        !_disposed &&
        generation == _voiceGeneration &&
        accounts.any(
          (a) =>
              a.e164 == e164 &&
              a.httpToken == account.httpToken &&
              !a.loginExpired &&
              a.jochenUrl == account.jochenUrl &&
              a.pendingJochenSync == account.pendingJochenSync,
        ) &&
        !usesIosBackend;
    final client = createAccountClient(account);
    try {
      await _startAndroidSyncService();
      if (!stillCurrent()) return false;
      var token = account.phoneLoginToken;
      // Android recreates the SDK session when its service reconnects. Fetch a
      // current token for every such login, even when a cached value exists.
      if (force ||
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) ||
          token.isEmpty) {
        final result = await client
            .csbToken(e164)
            .timeout(const Duration(seconds: 15));
        if (!stillCurrent()) return false;
        token = '${result['token'] ?? ''}';
        if (token.isEmpty) {
          throw ApiException('empty_token', 'No Router credential returned.');
        }
        final saved = await vault.updatePhoneLoginToken(account.e164, token);
        if (!saved || !stillCurrent()) return false;
        if (current?.e164 == account.e164) {
          current = current!.copyWith(phoneLoginToken: token);
        }
        accounts = accounts
            .map(
              (stored) => stored.e164 == account.e164
                  ? stored.copyWith(phoneLoginToken: token)
                  : stored,
            )
            .toList();
      }
      if (!stillCurrent()) return false;
      final password = decryptSipPassword(account.sipPasswordEnc);
      return await voice.login(
        e164: e164,
        csbToken: token,
        sipPwd: password,
        accountKey: account.e164,
        deviceId: account.deviceId,
        httpCredentialRevision: supportsIosBackend
            ? _credentialRevision(account)
            : null,
        forceReconnect: force,
      );
    } catch (error) {
      if (!stillCurrent()) return false;
      if (error is ApiException && error.isAuthenticationFailure) {
        await _setLoginExpired(
          account.e164,
          true,
          expectedToken: account.httpToken,
        );
      }
      if (!stillCurrent()) return false;
      voice.loggedIn = false;
      voice.status = 'failed';
      voice.lastError = '$error';
      voice.updateAccountStatus(
        _messageAccountKey(account),
        'failed',
        detail: '$error',
      );
      await voice.setBackgroundStatus(
        account.loginExpired ? 'loginExpired' : 'failed',
      );
      return false;
    } finally {
      client.close();
    }
  }

  Future<void> _connectCachedVoice() async {
    final account = current;
    if (account == null ||
        (!usesIosBackend && account.sipPasswordEnc.isEmpty)) {
      return;
    }
    await _connectVoiceSession();
  }

  Future<void> _syncSmsAccounts({SavedAccount? interactiveLogin}) async {
    if (supportsIosBackend) {
      return _syncIosSmsAccounts(interactiveLogin: interactiveLogin);
    }
    final updated = [...accounts];
    final registrations = <Map<String, dynamic>>[];
    var changed = false;
    var needsSyncService = false;

    for (var index = 0; index < updated.length; index++) {
      var account = updated[index];
      if (account.jochenUrl.isNotEmpty || account.pendingJochenSync) continue;
      needsSyncService = true;
      var token = account.phoneLoginToken;
      var encryptedPassword = account.sipPasswordEnc;
      final client = createAccountClient(account);
      try {
        if (account.httpToken.isNotEmpty) {
          try {
            await client.getUser().timeout(const Duration(seconds: 10));
            if (account.loginExpired) {
              account = account.copyWith(loginExpired: false);
            }
          } on ApiException catch (error) {
            if (error.isAuthenticationFailure && !account.loginExpired) {
              account = account.copyWith(loginExpired: true);
            }
          } catch (_) {
            // Cached Router credentials remain usable during transient REST errors.
          }
        } else if (!account.loginExpired) {
          account = account.copyWith(loginExpired: true);
        }
        if (!account.loginExpired &&
            (token.isEmpty || encryptedPassword.isEmpty)) {
          try {
            if (encryptedPassword.isEmpty) {
              final status = await client.openVoipStatus().timeout(
                const Duration(seconds: 10),
              );
              encryptedPassword = '${status['sip_password'] ?? ''}';
            }
            if (token.isEmpty) {
              final result = await client
                  .csbToken(account.e164)
                  .timeout(const Duration(seconds: 10));
              token = '${result['token'] ?? ''}';
            }
            account = account.copyWith(
              phoneLoginToken: token,
              sipPasswordEnc: encryptedPassword,
            );
          } on ApiException catch (error) {
            if (error.isAuthenticationFailure) {
              account = account.copyWith(loginExpired: true);
            }
          } catch (_) {
            // A later connection attempt can refresh missing credentials.
          }
        }
      } finally {
        client.close();
      }
      if (!identical(updated[index], account)) {
        updated[index] = account;
        changed = true;
      }
      if (account.loginExpired) continue;
      try {
        final sipPassword = decryptSipPassword(encryptedPassword);
        if (token.isEmpty || sipPassword.isEmpty) {
          voice.updateAccountStatus(
            account.e164,
            'failed',
            detail: 'Missing Router credentials',
          );
          continue;
        }
        registrations.add({
          'accountKey': account.e164,
          'e164': account.e164,
          'password': token,
          'sipPwd': sipPassword,
          'deviceId': account.deviceId,
        });
      } catch (error) {
        voice.lastError = 'SMS ${account.display}: $error';
      }
    }

    if (changed) {
      await vault.saveAll(updated);
      accounts = updated;
      if (current != null) {
        final selected = current!.e164;
        current = updated.where((item) => item.e164 == selected).firstOrNull;
      }
    }
    if (needsSyncService) await _startAndroidSyncService();
    await voice.syncSmsAccounts(registrations);
  }

  Future<void> _setLoginExpired(
    String e164,
    bool expired, {
    String? expectedToken,
    bool stopNative = true,
  }) async {
    final index = accounts.indexWhere((account) => account.e164 == e164);
    if (index < 0 ||
        (expectedToken != null && accounts[index].httpToken != expectedToken) ||
        accounts[index].loginExpired == expired) {
      return;
    }
    final updated = [...accounts];
    updated[index] = updated[index].copyWith(loginExpired: expired);
    accounts = updated;
    if (current?.e164 == e164) current = updated[index];
    if (expired && stopNative) {
      if (supportsIosBackend) {
        await _invalidateNativeAccount(updated[index]);
      } else {
        await voice.stopBackgroundAccount(e164);
      }
    }
    await vault.saveAll(accounts);
    if (!_disposed) notifyListeners();
  }

  Future<void> _invalidateNativeAccount(SavedAccount account) async {
    try {
      await voice.invalidateAccount(account.e164, _credentialRevision(account));
    } on PlatformException catch (error) {
      // The saved flag still blocks local automatic registration. Native owns
      // retrying a pending server invalidation when connectivity returns.
      notice = error.message ?? error.code;
    }
  }

  Future<void> _syncIosSmsAccounts({SavedAccount? interactiveLogin}) async {
    bool requestedLogin(SavedAccount account) =>
        interactiveLogin?.e164 == account.e164 &&
        interactiveLogin?.httpToken == account.httpToken &&
        !account.loginExpired;
    try {
      await iosBackend.syncAccounts(_backendNumbers);
    } on PlatformException catch (error) {
      notice = error.message ?? error.code;
    }
    if (usesIosBackend) {
      for (final account in accounts.where(
        (a) => a.loginExpired && !a.pendingJochenSync,
      )) {
        await _invalidateNativeAccount(account);
      }
      await voice.syncSmsAccounts([
        for (final account in accounts)
          if (_backendNumbers.contains(account.e164))
            {
              'accountKey': account.e164,
              'e164': account.e164,
              'password': '',
              'sipPwd': '',
              'httpCredentialRevision': _credentialRevision(account),
              if (requestedLogin(account)) 'userInitiated': true,
              'incomingEnabled': incomingEnabled(account),
            },
      ]);
      return;
    }
    final registrations = <Map<String, dynamic>>[];
    for (final snapshot in List.of(accounts)) {
      if (snapshot.jochenUrl.isNotEmpty || snapshot.pendingJochenSync) continue;
      SavedAccount? latest() => accounts
          .where(
            (a) =>
                a.e164 == snapshot.e164 &&
                a.httpToken == snapshot.httpToken &&
                a.jochenUrl == snapshot.jochenUrl &&
                !a.pendingJochenSync,
          )
          .firstOrNull;
      if (snapshot.loginExpired) {
        await _invalidateNativeAccount(snapshot);
        continue;
      }
      if (accountNeedsRelogin(snapshot)) continue;
      final client = createAccountClient(snapshot);
      try {
        if (snapshot.httpToken.isEmpty) {
          await _setLoginExpired(
            snapshot.e164,
            true,
            expectedToken: snapshot.httpToken,
          );
          continue;
        }
        try {
          await client.getUser();
        } on ApiException catch (error) {
          if (error.isAuthenticationFailure) {
            await _setLoginExpired(
              snapshot.e164,
              true,
              expectedToken: snapshot.httpToken,
            );
            continue;
          }
        } catch (_) {
          // A network outage does not invalidate cached credentials.
        }
        var account = latest();
        if (account == null || accountNeedsRelogin(account) || _disposed) {
          continue;
        }
        var token = account.phoneLoginToken,
            encryptedPassword = account.sipPasswordEnc;
        if (encryptedPassword.isEmpty) {
          final status = await client.openVoipStatus();
          encryptedPassword = '${status['sip_password'] ?? ''}';
        }
        if (latest() == null || latest()!.loginExpired) continue;
        if (token.isEmpty) {
          final result = await client.csbToken(account.e164);
          token = '${result['token'] ?? ''}';
        }
        account = latest();
        if (account == null || accountNeedsRelogin(account) || _disposed) {
          continue;
        }
        if (token != account.phoneLoginToken ||
            encryptedPassword != account.sipPasswordEnc) {
          account = account.copyWith(
            phoneLoginToken: token,
            sipPasswordEnc: encryptedPassword,
          );
          accounts = accounts
              .map((a) => a.e164 == account!.e164 ? account : a)
              .toList();
          if (current?.e164 == account.e164) current = account;
          await vault.saveAll(accounts);
        }
        final sipPassword = decryptSipPassword(encryptedPassword);
        if (token.isEmpty || sipPassword.isEmpty) {
          voice.updateAccountStatus(
            account.e164,
            'failed',
            detail: 'Missing Router credentials',
          );
          continue;
        }
        registrations.add({
          'accountKey': account.e164,
          'e164': account.e164,
          'password': token,
          'sipPwd': sipPassword,
          'httpCredentialRevision': _credentialRevision(account),
          if (requestedLogin(account)) 'userInitiated': true,
          'incomingEnabled': incomingEnabled(account),
        });
      } on ApiException catch (error) {
        if (error.isAuthenticationFailure) {
          await _setLoginExpired(
            snapshot.e164,
            true,
            expectedToken: snapshot.httpToken,
          );
        }
        if (latest() != null) {
          voice.lastError = 'SMS ${snapshot.display}: $error';
        }
      } catch (error) {
        if (latest() != null) {
          voice.lastError = 'SMS ${snapshot.display}: $error';
        }
      } finally {
        client.close();
      }
    }
    if (_disposed) return;
    registrations.removeWhere(
      (r) => !accounts.any(
        (a) =>
            a.e164 == r['e164'] &&
            _credentialRevision(a) == r['httpCredentialRevision'] &&
            !accountNeedsRelogin(a) &&
            a.jochenUrl.isEmpty &&
            !a.pendingJochenSync,
      ),
    );
    await voice.syncSmsAccounts(registrations);
  }

  String export() => vault.exportJson(accounts);

  Future<int> importRaw(String raw) async {
    if (accountActionsBlocked) return 0;
    return await _guard(() => _importRaw(raw)) ?? 0;
  }

  Future<int> _importRaw(String raw) async {
    final parsed = jsonDecode(raw);
    final rows = parsed is Map && parsed['accounts'] is List
        ? parsed['accounts'] as List
        : parsed is List
        ? parsed
        : parsed is Map
        ? [parsed]
        : const [];
    final imported = rows
        .whereType<Map>()
        .map(
          (row) => SavedAccount.fromJson(Map<String, dynamic>.from(row)).e164,
        )
        .toSet();
    final previousAccounts = {
      for (final account in accounts) account.e164: account,
    };
    final n = await vault.importJson(raw);
    if (n == 0) return 0;
    accounts = await vault.loadAll();
    if (supportsIosBackend) {
      accounts = accounts.map((account) {
        final previous = previousAccounts[account.e164];
        if (previous?.httpToken == account.httpToken &&
            previous!.loginExpired) {
          return account.copyWith(loginExpired: true);
        }
        if (previous?.httpToken != account.httpToken) {
          voice.updateAccountStatus(
            account.e164,
            'offline',
            authExpired: false,
            errorCode: '',
          );
        }
        return account;
      }).toList();
      await vault.saveAll(accounts);
    }
    if (usesIosBackend) {
      accounts = accounts
          .map(
            (account) => imported.contains(account.e164)
                ? account.copyWith(pendingJochenSync: true)
                : account,
          )
          .toList();
      await vault.saveAll(accounts);
    }
    current = await vault.active();
    await _loadOutgoingPreference();
    api.token = current?.httpToken;
    callStatus = {};
    showPhone = {};
    voipStatus = {};
    dialProfile = {};
    if (current != null) {
      records = await vault.loadMessages(_messageAccountKey(current!));
      callHistory = await vault.loadCalls(_messageAccountKey(current!));
    } else {
      records = [];
      callHistory = [];
    }
    await _syncSmsAccounts();
    await _connectCachedVoice();
    if (allInboxes) await _loadInboxCache();
    notifyListeners();
    return n;
  }

  @override
  void dispose() {
    _disposed = true;
    _voiceGeneration++;
    _voiceReconnectTimer?.cancel();
    _voiceConnectTask = null;
    WidgetsBinding.instance.removeObserver(this);
    iosBackend.removeListener(_backendChanged);
    _toastTimer?.cancel();
    _pendingToasts.clear();
    _messageSubscription.cancel();
    _voiceSubscription.cancel();
    _callRecordSubscription.cancel();
    api.close();
    voice.dispose();
    iosBackend.dispose();
    super.dispose();
  }
}
