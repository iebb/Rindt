import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/crypto/codec.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Encrypts only the literal "synthetic-sip-password" using the public protocol
// codec material, so cached registrations exercise a valid decrypted credential.
const _sip = '249gmCj/xNHHT8nxX65+Un3fRS8L3EwD';
const _first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'first-http-token',
  accountId: 'first-account',
  phoneLoginToken: 'first-router-token',
  sipPasswordEnc: _sip,
  deviceId: 'first-device',
);
const _second = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: 'second-http-token',
  accountId: 'second-account',
  phoneLoginToken: 'second-router-token',
  sipPasswordEnc: _sip,
  deviceId: 'second-device',
);

class _AuthClient extends CloudClient {
  _AuthClient(this.account);
  final SavedAccount account;
  Object? userError;
  Object? credentialError;
  Completer<Map<String, dynamic>>? userResponse;
  final userRequested = Completer<void>();
  final operations = <String>[];

  @override
  Future<Map<String, dynamic>> getUser() async {
    operations.add('getUser');
    if (!userRequested.isCompleted) userRequested.complete();
    if (userError != null) throw userError!;
    return userResponse?.future ??
        {
          'mobile': account.mobile,
          'country_code': account.countryCode,
          'accountid': account.accountId,
        };
  }

  @override
  Future<Map<String, dynamic>> csbToken(String accountId) async {
    operations.add('csbToken');
    if (credentialError != null) throw credentialError!;
    return {'token': '${account.httpToken}-fresh-router'};
  }

  @override
  Future<Map<String, dynamic>> openVoipStatus() async {
    operations.add('openVoipStatus');
    if (credentialError != null) throw credentialError!;
    return {'status': '0', 'sip_password': _sip};
  }

  @override
  Future<Map<String, dynamic>> getCallStatus(String deviceId) async => {};
  @override
  Future<Map<String, dynamic>> getShowPhoneInfo() async => {};
  @override
  Future<Map<String, dynamic>> getProfile() async => {'allow_mo_voice': '1'};
  @override
  void close() {}
}

class _AuthState extends AppState {
  _AuthState(this.clients, {this.coldStart = false, super.vault});
  final Map<String, _AuthClient> clients;
  final bool coldStart;
  @override
  Future<void> bootstrap() => coldStart ? super.bootstrap() : Future.value();
  @override
  CloudClient createAccountClient(SavedAccount account) =>
      clients[account.httpToken]!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> nativeCalls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    rootBundle.clear();
    nativeCalls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'getBackend' => <String, dynamic>{},
        'syncSmsAccounts' => {'capacity': 100},
        'login' || 'takeOverAccount' => {'loggedIn': true, 'status': 'online'},
        _ => null,
      };
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    rootBundle.clear();
  });

  List<Map> registrations() => [
    for (final call in nativeCalls.where(
      (call) => call.method == 'syncSmsAccounts',
    ))
      ...(call.arguments['accounts'] as List).whereType<Map>(),
  ];

  List<MethodCall> invalidations() =>
      nativeCalls.where((call) => call.method == 'invalidateAccount').toList();

  Future<_AuthState> loaded(
    List<SavedAccount> accounts,
    Map<String, _AuthClient> clients, {
    bool coldStart = false,
  }) async {
    final vault = Vault();
    await vault.saveAll(accounts);
    await vault.setActive(accounts.first.e164);
    final state = _AuthState(clients, vault: vault, coldStart: coldStart);
    await state.ready;
    if (!coldStart) {
      state.accounts = accounts;
      state.current = accounts.first;
    }
    return state;
  }

  for (final code in ['401', '429']) {
    test(
      'cold start rejects cached credentials after HTTP $code without a provider login',
      () async {
        expect(decryptSipPassword(_sip), 'synthetic-sip-password');
        final client = _AuthClient(_first)
          ..userError = ApiException(code, 'token expired');
        final state = await loaded(
          [_first],
          {_first.httpToken: client},
          coldStart: true,
        );
        expect(
          registrations().where((entry) => entry['e164'] == _first.e164),
          isEmpty,
        );
        expect(
          nativeCalls.where(
            (call) =>
                call.method == 'login' || call.method == 'takeOverAccount',
          ),
          isEmpty,
        );
        expect(
          client.operations.where((operation) => operation == 'csbToken'),
          isEmpty,
        );
        expect(state.current!.loginExpired, true);
        expect((await state.vault.loadAll()).single.loginExpired, true);
        expect(invalidations(), isNotEmpty);
        expect(
          invalidations().map((call) => call.arguments['e164']),
          everyElement(_first.e164),
        );
        expect(
          invalidations().map((call) => call.arguments['reason']),
          everyElement('authentication_expired'),
        );
        expect(state.accountNeedsRelogin(state.current!), true);
        expect(state.canDial, false);
        expect(state.canPrepareOutgoing, false);
        state.dispose();
      },
    );
  }

  test(
    'saved expiry survives restart and successful profile refresh without re-login',
    () async {
      final expired = _first.copyWith(loginExpired: true);
      final client = _AuthClient(expired);
      final state = await loaded(
        [expired],
        {expired.httpToken: client},
        coldStart: true,
      );
      await state.refreshStatus();
      await state.refreshStatus();
      await state.connectVoice();
      expect(state.current!.loginExpired, true);
      expect((await state.vault.loadAll()).single.loginExpired, true);
      expect(registrations(), isEmpty);
      expect(
        nativeCalls.where(
          (call) => call.method == 'login' || call.method == 'takeOverAccount',
        ),
        isEmpty,
      );
      expect(
        client.operations.where((operation) => operation == 'csbToken'),
        isEmpty,
      );
      state.dispose();
      nativeCalls.clear();
      final restarted = _AuthState({
        expired.httpToken: client,
      }, coldStart: true);
      await restarted.ready;
      expect(restarted.current!.loginExpired, true);
      expect(registrations(), isEmpty);
      expect(nativeCalls.where((call) => call.method == 'login'), isEmpty);
      restarted.dispose();
    },
  );

  test('authentication invalidation stops only the affected account', () async {
    final first = _AuthClient(_first)
      ..userError = ApiException('401', 'token expired');
    final second = _AuthClient(_second);
    final state = await loaded(
      [_first, _second],
      {_first.httpToken: first, _second.httpToken: second},
      coldStart: true,
    );
    expect(state.accounts.first.loginExpired, true);
    expect(state.accounts.last.loginExpired, false);
    expect(
      registrations().map((entry) => entry['e164']),
      isNot(contains(_first.e164)),
    );
    expect(
      registrations().map((entry) => entry['e164']),
      contains(_second.e164),
    );
    expect(
      invalidations().map((call) => call.arguments['e164']),
      everyElement(_first.e164),
    );
    expect(nativeCalls.where((call) => call.method == 'logout'), isEmpty);
    state.dispose();
  });

  test(
    'a transient HTTP timeout preserves cached registration and does not invalidate',
    () async {
      final client = _AuthClient(_first)
        ..userError = TimeoutException('transient connection timeout');
      final state = await loaded(
        [_first],
        {_first.httpToken: client},
        coldStart: true,
      );
      expect(state.current!.loginExpired, false);
      expect(
        registrations().map((entry) => entry['e164']),
        contains(_first.e164),
      );
      expect(
        registrations()
            .where((entry) => entry['e164'] == _first.e164)
            .map((entry) => entry['password']),
        everyElement(_first.phoneLoginToken),
      );
      expect(invalidations(), isEmpty);
      state.dispose();
    },
  );

  for (final missingToken in [true, false]) {
    test(
      'authentication failure while fetching ${missingToken ? 'Router token' : 'SIP credentials'} blocks cached login',
      () async {
        final account = _first.copyWith(
          phoneLoginToken: missingToken ? '' : _first.phoneLoginToken,
          sipPasswordEnc: missingToken ? _sip : '',
        );
        final client = _AuthClient(account)
          ..credentialError = ApiException('401', 'token expired');
        final state = await loaded([account], {account.httpToken: client});
        await state.connectVoice();
        expect(state.current!.loginExpired, true);
        expect((await state.vault.loadAll()).single.loginExpired, true);
        expect(registrations(), isEmpty);
        expect(invalidations(), isNotEmpty);
        expect(nativeCalls.where((call) => call.method == 'login'), isEmpty);
        state.dispose();
      },
    );
  }

  for (final authExpired in [true, false]) {
    test(
      'local native ${authExpired ? 'authExpired' : 'session_replaced'} blocks calls without confusing HTTP expiry',
      () async {
        final state = await loaded(
          [_first, _second],
          {
            _first.httpToken: _AuthClient(_first),
            _second.httpToken: _AuthClient(_second),
          },
        );
        state.voice.updateAccountStatus(
          _first.e164,
          'failed',
          authExpired: authExpired,
          errorCode: authExpired
              ? 'authentication_expired'
              : 'session_replaced',
          owner: 'local',
        );
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(Duration.zero);
          if ((await state.vault.loadAll()).first.loginExpired == authExpired &&
              state.accountNeedsRelogin(state.current!)) {
            break;
          }
        }
        expect(state.accountNeedsRelogin(state.current!), true);
        expect(state.current!.loginExpired, authExpired);
        expect((await state.vault.loadAll()).first.loginExpired, authExpired);
        expect(state.accounts.last.loginExpired, false);
        expect(state.canDial, false);
        expect(state.canPrepareOutgoing, false);
        await state.connectVoice();
        expect(
          nativeCalls.where(
            (call) =>
                call.method == 'login' || call.method == 'takeOverAccount',
          ),
          isEmpty,
        );
        state.dispose();
      },
    );
  }

  for (final synchronize in [false, true]) {
    test(
      'late ${synchronize ? 'account synchronization' : 'profile refresh'} failure cannot expire renewed credentials',
      () async {
        final oldClient = _AuthClient(_first)
          ..userResponse = Completer<Map<String, dynamic>>();
        final fresh = _first.copyWith(
          httpToken: 'renewed-http-token',
          phoneLoginToken: 'renewed-router-token',
        );
        final state = await loaded(
          [_first],
          {_first.httpToken: oldClient, fresh.httpToken: _AuthClient(fresh)},
        );
        final refresh = synchronize
            ? state.connectVoice()
            : state.refreshStatus();
        await oldClient.userRequested.future;
        state.accounts = [fresh];
        state.current = fresh;
        await state.vault.saveAll([fresh]);
        oldClient.userResponse!.completeError(
          ApiException('401', 'old token expired'),
        );
        await refresh;
        expect(state.current!.httpToken, fresh.httpToken);
        expect(state.current!.loginExpired, false);
        expect((await state.vault.loadAll()).single.loginExpired, false);
        expect(invalidations(), isEmpty);
        state.dispose();
      },
    );
  }

  test(
    'importing the same expired HTTP credential cannot reactivate an account',
    () async {
      final expired = _first.copyWith(loginExpired: true);
      final state = await loaded(
        [expired],
        {expired.httpToken: _AuthClient(expired)},
      );
      expect(await state.importRaw(jsonEncode([_first.toJson()])), 1);
      expect(state.current!.loginExpired, true);
      expect((await state.vault.loadAll()).single.loginExpired, true);
      expect(registrations(), isEmpty);
      expect(nativeCalls.where((call) => call.method == 'login'), isEmpty);
      state.dispose();
    },
  );

  test(
    'newly imported valid credentials restore a previously expired account',
    () async {
      final expired = _first.copyWith(loginExpired: true);
      final fresh = _first.copyWith(
        httpToken: 'renewed-http-token',
        phoneLoginToken: 'renewed-router-token',
      );
      final state = await loaded(
        [expired],
        {
          expired.httpToken: _AuthClient(expired),
          fresh.httpToken: _AuthClient(fresh),
        },
      );
      expect(await state.importRaw(jsonEncode([fresh.toJson()])), 1);
      expect(state.current!.httpToken, fresh.httpToken);
      expect(state.current!.loginExpired, false);
      expect(
        registrations()
            .where((entry) => entry['e164'] == fresh.e164)
            .map((entry) => entry['password']),
        contains(fresh.phoneLoginToken),
      );
      expect(nativeCalls.where((call) => call.method == 'login'), isNotEmpty);
      expect(invalidations(), isEmpty);
      state.dispose();
    },
  );
}
