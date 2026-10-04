import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api/client.dart';
import 'app_theme.dart';
import 'crypto/codec.dart';
import 'models/account.dart';
import 'session/vault.dart';
import 'voice/dial_number.dart';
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

class AppState extends ChangeNotifier {
  AppState() {
    _messageSubscription = voice.messages.listen(_storeIncomingMessage);
    _voiceSubscription = voice.changes.listen((_) => _voiceChanged());
    _callRecordSubscription = voice.callRecords
        .asyncMap(_storeCallRecord)
        .listen(null);
    bootstrap();
  }

  final vault = Vault();
  final api = CloudClient();
  final voice = RouterSession();
  late final StreamSubscription<Map<String, dynamic>> _messageSubscription;
  late final StreamSubscription<void> _voiceSubscription;
  late final StreamSubscription<void> _callRecordSubscription;
  static const _deviceVerification = MethodChannel('rinkx/device-verification');
  static const _history = MethodChannel('rinkx/inbox-history');

  List<SavedAccount> accounts = [];
  SavedAccount? current;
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
  Future<bool>? _voiceConnectTask;
  int _voiceGeneration = 0;

  bool get requiresManualRoaming =>
      !kIsWeb && !usesAutomaticDeviceVerification(defaultTargetPlatform);

  void _voiceChanged() {
    notifyListeners();
    _scheduleVoiceReconnect();
    if (voice.callState == 'ended' &&
        _freeCallSession != null &&
        !_restoringFreeCall) {
      unawaited(_restoreAfterFreeCall());
    }
  }

  void _scheduleVoiceReconnect() {
    final account = current;
    if (account == null ||
        account.loginExpired ||
        account.sipPasswordEnc.isEmpty ||
        voice.loggedIn ||
        voice.status != 'failed' ||
        voice.inCall ||
        _freeCallSession != null ||
        _restoringFreeCall) {
      _voiceReconnectTimer?.cancel();
      _voiceReconnectTimer = null;
      return;
    }
    if (_voiceConnectTask != null || _voiceReconnectTimer != null) return;
    _voiceReconnectTimer = Timer(const Duration(seconds: 30), () {
      _voiceReconnectTimer = null;
      unawaited(_connectVoiceSession());
    });
  }

  Future<void> _disconnectVoice() async {
    _voiceGeneration++;
    _voiceReconnectTimer?.cancel();
    _voiceReconnectTimer = null;
    _voiceConnectTask = null;
    await voice.logout();
  }

  Future<void> _storeCallRecord(Map<String, dynamic> record) async {
    final owner = record['accountKey'] as String;
    final saved = await vault.saveCall(owner, record);
    if (current != null && _messageAccountKey(current!) == owner) {
      callHistory = saved;
      notifyListeners();
    }
  }

  Future<void> bootstrap() async {
    themeMode = await vault.loadThemeMode();
    localeCode = await vault.loadLocale();
    notifyListeners();
    accounts = await vault.loadAll();
    current = await vault.active();
    if (current != null) {
      api.token = current!.httpToken;
      records = await vault.loadMessages(_messageAccountKey(current!));
      callHistory = await vault.loadCalls(_messageAccountKey(current!));
      await _connectCachedVoice();
      await _importHistory();
      await refreshStatus();
    } else {
      await _disconnectVoice();
      await _syncSmsAccounts();
    }
    notifyListeners();
  }

  String _messageAccountKey(SavedAccount account) =>
      account.accountId.isNotEmpty ? account.accountId : account.mobile;

  String accountKey(SavedAccount account) => _messageAccountKey(account);

  RouterAccountStatus routerStatusFor(SavedAccount account) {
    final status = voice.accountStatuses[_messageAccountKey(account)];
    if (status != null) return status;
    if (account.mobile == current?.mobile) {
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
      if (saved.mobile == account.mobile) {
        current = saved;
        return;
      }
    }
  }

  Future<void> _storeIncomingMessage(Map<String, dynamic> message) async {
    final selected = current;
    if (selected == null) return;
    final incomingKey = '${message['accountKey'] ?? ''}';
    final accountKey = incomingKey.isEmpty
        ? _messageAccountKey(selected)
        : incomingKey;
    final saved = await vault.saveMessage(accountKey, {
      ...message,
      'source': 'live',
    });
    if (_messageAccountKey(selected) == accountKey) records = saved;
    toast = {...saved.first, 'accountKey': accountKey};
    final shownToast = toast;
    notifyListeners();
    Future<void>.delayed(const Duration(seconds: 4), () {
      if (identical(toast, shownToast)) {
        toast = null;
        notifyListeners();
      }
    });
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
      records = await vault.saveMessages(_messageAccountKey(account), rows);
      notifyListeners();
    } catch (_) {}
  }

  void dismissToast() {
    toast = null;
    notifyListeners();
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
      busy = false;
      notifyListeners();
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
    final existing = accounts.where((a) => a.mobile == mobile).firstOrNull;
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
    );
    await vault.upsert(account);
    accounts = await vault.loadAll();
    await _disconnectVoice();
    current = account;
    addingAccount = false;
    loginMobile = null;
    records = await vault.loadMessages(_messageAccountKey(account));
    callHistory = await vault.loadCalls(_messageAccountKey(account));
    await _importHistory();
    await _connectCachedVoice();
    await refreshStatus();
  }

  void beginAddAccount() {
    addingAccount = true;
    loginMobile = null;
    api.token = null;
    notice = null;
    notifyListeners();
  }

  void beginRelogin(SavedAccount account) {
    addingAccount = true;
    loginMobile = account.mobile;
    api.token = null;
    notice = null;
    notifyListeners();
  }

  void cancelAddAccount() {
    addingAccount = false;
    loginMobile = null;
    api.token = current?.httpToken;
    notice = null;
    notifyListeners();
  }

  Future<void> switchAccount(SavedAccount account) async {
    await _disconnectVoice();
    await vault.setActive(account.mobile);
    current = account;
    api.token = account.httpToken;
    callStatus = {};
    showPhone = {};
    voipStatus = {};
    records = await vault.loadMessages(_messageAccountKey(account));
    callHistory = await vault.loadCalls(_messageAccountKey(account));
    await _importHistory();
    await refreshStatus();
    notifyListeners();
  }

  Future<void> logout() async {
    if (current != null) await vault.remove(current!.mobile);
    accounts = await vault.loadAll();
    current = accounts.isEmpty ? null : accounts.first;
    api.token = current?.httpToken;
    callStatus = {};
    showPhone = {};
    voipStatus = {};
    records = [];
    callHistory = [];
    await _disconnectVoice();
    if (current != null) {
      records = await vault.loadMessages(_messageAccountKey(current!));
      callHistory = await vault.loadCalls(_messageAccountKey(current!));
      await _importHistory();
      await refreshStatus();
    } else {
      await _syncSmsAccounts();
    }
    notifyListeners();
  }

  Future<void> refreshStatus() async {
    if (current == null || api.token == null) return;
    await _guard(() async {
      try {
        final user = await api.getUser();
        final mobile = '${user['mobile'] ?? current!.mobile}';
        final country = '${user['country_code'] ?? current!.countryCode}';
        current = current!.copyWith(
          accountId: '${user['accountid'] ?? current!.accountId}',
          userId: '+${country.replaceAll('+', '')}$mobile',
          avatarUrl: '${user['icon'] ?? user['imgUrl'] ?? current!.avatarUrl}',
          loginExpired: false,
        );
        await vault.upsert(current!);
        accounts = await vault.loadAll();
      } on ApiException catch (error) {
        if (error.isAuthenticationFailure) {
          await _setLoginExpired(current!.mobile, true);
          return;
        }
      } catch (_) {}
      var device = current!.deviceId;
      if (device.isEmpty) {
        device = vault.newDeviceId();
        current = current!.copyWith(deviceId: device, phoneUuid: device);
      }
      try {
        callStatus = await api.getCallStatus(device);
      } catch (_) {}
      try {
        showPhone = await api.getShowPhoneInfo();
      } catch (_) {}
      try {
        voipStatus = await api.openVoipStatus();
      } catch (_) {}
      try {
        dialProfile = await api.getProfile();
      } catch (_) {}
      current = current!.copyWith(
        sipPasswordEnc:
            '${voipStatus['sip_password'] ?? current!.sipPasswordEnc}',
        csForward:
            '${callStatus['cs_forward'] ?? showPhone['cs_forward'] ?? current!.csForward}',
        authenticationCode:
            '${callStatus['authentication_code'] ?? current!.authenticationCode}',
      );
      await _saveCurrent();
      if (records.isEmpty) await _importHistory();
    });
    await _syncSmsAccounts();
    if ('${voipStatus['status'] ?? ''}' == '0' &&
        current!.sipPasswordEnc.isNotEmpty &&
        !voice.loggedIn) {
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
    final target = account ?? current;
    if (target == null) return false;
    if (current?.mobile != target.mobile) {
      await switchAccount(target);
    }
    final changed = await _guard(() async {
      var device = current!.deviceId;
      if (device.isEmpty) {
        device = vault.newDeviceId();
        current = current!.copyWith(deviceId: device, phoneUuid: device);
        await _saveCurrent();
      }

      if (on &&
          !current!.trusted &&
          !requiresManualRoaming &&
          !await _verifyDevice()) {
        return false;
      }

      await api.setVoip(on ? '2' : '1', device);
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

  Future<void> connectVoice() async {
    if (current == null) return;
    await _guard(() async {
      await _syncSmsAccounts();
      await _connectVoiceSession();
      _flash(voice.lastError);
    });
  }

  Future<bool> dial(String number) async {
    final account = current;
    final normalized = normalizeDialNumber(
      number,
      countryCode: account?.countryCode ?? '86',
    );
    if (account == null || normalized.isEmpty) return false;
    voice.lastError = null;
    bool started;
    try {
      final freeNumbers = await CloudClient().freeLoginNumbers();
      var authenticated = !account.loginExpired;
      if (authenticated) {
        try {
          await api.getUser();
        } on ApiException catch (error) {
          if (!error.isAuthenticationFailure) rethrow;
          authenticated = false;
          await _setLoginExpired(account.mobile, true);
        }
      }
      if (!authenticated && freeNumbers.contains(normalized)) {
        started = await _dialWithFreeAccount(normalized, account);
      } else {
        if (!authenticated) {
          throw ApiException('login_expired', 'Log in again before calling.');
        }
        final forbidden = await api.hasForbidCallPhone(normalized);
        if (forbidden['hasForbidCall'] == true ||
            forbidden['has_forbid_call_phone'] == true ||
            forbidden['forbid'] == true ||
            '${forbidden['value']}' == 'true') {
          throw ApiException('call_forbidden', 'This number cannot be called.');
        }
        dialProfile = await api.getProfile();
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
        if (!await _connectVoiceSession(force: true)) return false;
        started = await voice.dial(normalized, displayName: account.e164);
      }
    } on ApiException catch (error) {
      voice.lastError = '${error.code} ${error.message}';
      notifyListeners();
      return false;
    } catch (error) {
      voice.lastError = '$error';
      notifyListeners();
      return false;
    }
    if (!started) return false;
    notifyListeners();
    return true;
  }

  Future<bool> _dialWithFreeAccount(String number, SavedAccount account) async {
    final deviceId = account.deviceId.isNotEmpty
        ? account.deviceId
        : vault.newDeviceId();
    final guest = CloudClient();
    final deviceInfo = await voice.deviceInfo();
    final credentials = await guest.applyFreeAccount(
      number: number,
      deviceId: deviceId,
      deviceInfo: deviceInfo,
    );
    final username = '${credentials['sipUserName'] ?? ''}';
    final password = '${credentials['sipPassword'] ?? ''}';
    final token = '${credentials['cstToken'] ?? ''}';
    if (username.isEmpty || password.isEmpty || token.isEmpty) {
      throw ApiException(
        'free_account_empty',
        'No temporary call account returned.',
      );
    }

    _freeCallSession = {'username': username, 'deviceId': deviceId};
    await _disconnectVoice();
    final connected = await voice.login(
      e164: username,
      csbToken: token,
      sipPwd: password,
      accountKey: 'free:$deviceId',
      historyAccountKey: _messageAccountKey(account),
      registerGateway: false,
    );
    if (!connected) {
      await _restoreAfterFreeCall();
      return false;
    }
    final started = await voice.dial(number, displayName: username);
    if (!started) await _restoreAfterFreeCall();
    return started;
  }

  Future<void> _restoreAfterFreeCall() async {
    final session = _freeCallSession;
    if (session == null || _restoringFreeCall) return;
    _restoringFreeCall = true;
    final callError = voice.lastError;
    _freeCallSession = null;
    try {
      await CloudClient().recoverFreeAccount(
        username: session['username']!,
        deviceId: session['deviceId']!,
      );
    } catch (_) {
      // Recovery is best-effort; restoring the saved account is more important.
    }
    await _disconnectVoice();
    try {
      await _connectVoiceSession();
    } finally {
      if (callError != null && callError.isNotEmpty) {
        voice.lastError = callError;
      }
      _restoringFreeCall = false;
      _scheduleVoiceReconnect();
      notifyListeners();
    }
  }

  Future<bool> _connectVoiceSession({bool force = false}) {
    final running = _voiceConnectTask;
    if (running != null) return running;
    _voiceReconnectTimer?.cancel();
    _voiceReconnectTimer = null;
    late final Future<bool> task;
    task = _performVoiceConnection(force, _voiceGeneration).whenComplete(() {
      if (_voiceConnectTask == task) {
        _voiceConnectTask = null;
        _scheduleVoiceReconnect();
      }
    });
    _voiceConnectTask = task;
    return task;
  }

  Future<bool> _performVoiceConnection(bool force, int generation) async {
    final account = current;
    if (account == null) return false;
    if (account.loginExpired) {
      await voice.setBackgroundStatus('loginExpired');
      return false;
    }
    if (voice.loggedIn && !force) return true;
    final e164 = account.e164;
    final client = CloudClient(token: account.httpToken);
    try {
      await voice.startBackgroundSession();
      if (generation != _voiceGeneration) return false;
      // Each new Router login needs a current credential; a nonempty cached
      // value can already have expired after a long background session.
      final result = await client
          .csbToken(e164)
          .timeout(const Duration(seconds: 15));
      if (generation != _voiceGeneration || current?.mobile != account.mobile) {
        return false;
      }
      final token = '${result['token'] ?? ''}';
      if (token.isEmpty) {
        throw ApiException('empty_token', 'No Router credential returned.');
      }
      final saved = await vault.updatePhoneLoginToken(account.mobile, token);
      if (!saved ||
          generation != _voiceGeneration ||
          current?.mobile != account.mobile) {
        return false;
      }
      current = current!.copyWith(phoneLoginToken: token);
      accounts = accounts
          .map(
            (stored) => stored.mobile == account.mobile
                ? stored.copyWith(phoneLoginToken: token)
                : stored,
          )
          .toList();
      final password = decryptSipPassword(current!.sipPasswordEnc);
      return await voice.login(
        e164: e164,
        csbToken: token,
        sipPwd: password,
        accountKey: _messageAccountKey(current!),
      );
    } catch (error) {
      if (generation != _voiceGeneration || current?.mobile != account.mobile) {
        return false;
      }
      if (error is ApiException && error.isAuthenticationFailure) {
        await _setLoginExpired(account.mobile, true);
      }
      if (generation != _voiceGeneration) return false;
      voice.loggedIn = false;
      voice.status = 'failed';
      voice.lastError = '$error';
      voice.updateAccountStatus(
        _messageAccountKey(account),
        'failed',
        detail: '$error',
      );
      await voice.setBackgroundStatus(
        current!.loginExpired ? 'loginExpired' : 'failed',
      );
      return false;
    } finally {
      client.close();
    }
  }

  Future<void> _connectCachedVoice() async {
    final account = current;
    if (account == null || account.sipPasswordEnc.isEmpty) {
      return;
    }
    await _connectVoiceSession();
  }

  Future<void> _syncSmsAccounts() async {
    final activeMobile = current?.mobile;
    final updated = [...accounts];
    final registrations = <Map<String, String>>[];
    var changed = false;

    for (var index = 0; index < updated.length; index++) {
      var account = updated[index];
      if (account.mobile == activeMobile) continue;
      var token = account.phoneLoginToken;
      var encryptedPassword = account.sipPasswordEnc;
      final client = CloudClient(token: account.httpToken);
      var authenticated = account.httpToken.isNotEmpty;
      if (authenticated) {
        try {
          await client.getUser();
          if (account.loginExpired) {
            account = account.copyWith(loginExpired: false);
            updated[index] = account;
            changed = true;
          }
        } on ApiException catch (error) {
          if (error.isAuthenticationFailure) {
            authenticated = false;
            if (!account.loginExpired) {
              account = account.copyWith(loginExpired: true);
              updated[index] = account;
              changed = true;
            }
          }
        } catch (_) {
          // Cached Router credentials remain usable during transient REST errors.
        }
      } else if (!account.loginExpired) {
        account = account.copyWith(loginExpired: true);
        updated[index] = account;
        changed = true;
      }
      if (authenticated && (token.isEmpty || encryptedPassword.isEmpty)) {
        try {
          if (encryptedPassword.isEmpty) {
            final status = await client.openVoipStatus();
            encryptedPassword = '${status['sip_password'] ?? ''}';
          }
          if (token.isEmpty) {
            final result = await client.csbToken(account.e164);
            token = '${result['token'] ?? ''}';
          }
          account = account.copyWith(
            phoneLoginToken: token,
            sipPasswordEnc: encryptedPassword,
          );
          updated[index] = account;
          changed = true;
        } on ApiException catch (error) {
          if (error.isAuthenticationFailure && !account.loginExpired) {
            account = account.copyWith(loginExpired: true);
            updated[index] = account;
            changed = true;
          }
          voice.lastError = 'SMS ${account.display}: $error';
        } catch (error) {
          voice.lastError = 'SMS ${account.display}: $error';
        }
      }
      try {
        final sipPassword = decryptSipPassword(encryptedPassword);
        if (token.isEmpty || sipPassword.isEmpty) {
          voice.updateAccountStatus(
            _messageAccountKey(account),
            'failed',
            detail: account.loginExpired
                ? 'Login expired'
                : 'Missing Router credentials',
          );
          continue;
        }
        registrations.add({
          'accountKey': _messageAccountKey(account),
          'e164': account.e164,
          'password': token,
          'sipPwd': sipPassword,
        });
      } catch (error) {
        voice.lastError = 'SMS ${account.display}: $error';
      }
    }

    if (changed) {
      await vault.saveAll(updated);
      accounts = updated;
      if (activeMobile != null) {
        current = updated
            .where((item) => item.mobile == activeMobile)
            .firstOrNull;
      }
    }
    registrations.sort(
      (left, right) => left['accountKey']!.compareTo(right['accountKey']!),
    );
    await voice.syncSmsAccounts(registrations);
  }

  Future<void> _setLoginExpired(String mobile, bool expired) async {
    final index = accounts.indexWhere((account) => account.mobile == mobile);
    if (index < 0 || accounts[index].loginExpired == expired) return;
    final updated = [...accounts];
    updated[index] = updated[index].copyWith(loginExpired: expired);
    accounts = updated;
    if (current?.mobile == mobile) current = updated[index];
    await vault.saveAll(updated);
    notifyListeners();
  }

  String export() => vault.exportJson(accounts);

  Future<int> importRaw(String raw) async {
    final n = await vault.importJson(raw);
    accounts = await vault.loadAll();
    current = await vault.active();
    if (current != null) {
      api.token = current!.httpToken;
      callHistory = await vault.loadCalls(_messageAccountKey(current!));
    } else {
      callHistory = [];
    }
    notifyListeners();
    return n;
  }

  @override
  void dispose() {
    _voiceGeneration++;
    _voiceReconnectTimer?.cancel();
    _voiceConnectTask = null;
    _messageSubscription.cancel();
    _voiceSubscription.cancel();
    _callRecordSubscription.cancel();
    voice.dispose();
    super.dispose();
  }
}
