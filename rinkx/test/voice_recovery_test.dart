import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://jochen.example';
const _account = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'synthetic-http-token',
  phoneLoginToken: 'cached-router-token',
  sipPasswordEnc: 'synthetic-sip-password',
  accountId: 'account-one',
);

class _TokenClient extends CloudClient {
  int requests = 0;
  @override
  Future<Map<String, dynamic>> csbToken(String accountId) async {
    requests++;
    return {'token': 'fresh-router-token-$requests'};
  }

  @override
  void close() {}
}

class _RecoveryState extends AppState {
  _RecoveryState(this.client);
  final _TokenClient client;
  @override
  CloudClient createAccountClient(SavedAccount account) => client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late int failedLogins;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    failedLogins = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getBackend':
          return <String, dynamic>{};
        case 'takeOverAccount':
          return {'loggedIn': true, 'status': 'online', 'owner': 'local'};
        case 'login':
          if (failedLogins > 0) {
            failedLogins--;
            return {'loggedIn': false, 'status': 'failed'};
          }
          return {'loggedIn': true, 'status': 'online'};
        case 'syncSmsAccounts':
          return {'capacity': 100};
        default:
          return null;
      }
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<_RecoveryState> loaded(SavedAccount account) async {
    final state = _RecoveryState(_TokenClient());
    await state.ready;
    state.accounts = [account];
    state.current = account;
    await state.vault.saveAll(state.accounts);
    await state.vault.setActive(account.mobile);
    return state;
  }

  test('paired iOS recovery never starts a provider login', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final state = await loaded(_account.copyWith(jochenUrl: _url));
    state.iosBackend.updateStatus({
      'url': _url,
      'accounts': [_account.e164],
      'connected': true,
    });
    failedLogins = 1;
    await state.connectVoice();
    await state.connectVoice();

    final logins = calls.where((call) => call.method == 'login').toList();
    expect(logins, hasLength(2));
    expect(
      logins.every(
        (call) =>
            call.arguments['password'] == '' && call.arguments['sipPwd'] == '',
      ),
      isTrue,
    );
    expect(state.client.requests, 0);
    expect(
      calls.where((call) => call.method == 'startBackgroundSession'),
      isEmpty,
    );
    expect((await state.vault.loadAll()).single.jochenUrl, _url);
    state.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  test('an account pending upload never falls back to direct login', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final state = await loaded(
      _account.copyWith(jochenUrl: _url, pendingJochenSync: true),
    );
    await state.connectVoice();

    expect(calls.where((call) => call.method == 'login'), isEmpty);
    expect(state.client.requests, 0);
    expect(state.currentNeedsJochenSync, isTrue);
    state.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'paired iOS offline reception only takes over after an explicit action',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final state = await loaded(_account.copyWith(jochenUrl: _url));
      state.iosBackend.updateStatus({
        'url': _url,
        'accounts': [_account.e164],
        'connected': false,
      });
      expect(state.canDial, isTrue);
      expect(state.canTakeOverLocally, isTrue);
      await state.connectVoice();
      expect(calls.where((call) => call.method == 'takeOverAccount'), isEmpty);
      await state.takeOverLocally();
      final request = calls.singleWhere(
        (call) => call.method == 'takeOverAccount',
      );
      expect(request.arguments['purpose'], 'foreground');
      expect(request.arguments['password'], 'fresh-router-token-1');
      expect(state.client.requests, 1);
      expect(state.accountIsLocal(state.current!), isTrue);
      expect(state.routerStatusFor(state.current!).online, isTrue);
      // A Jochen reconnect must not turn the phone's active session into a
      // blank-credential login or change who owns the provider connection.
      final previous = calls.where((call) => call.method == 'login').length;
      state.iosBackend.updateStatus({
        'url': _url,
        'accounts': [_account.e164],
        'connected': true,
      });
      await state.connectVoice();
      expect(calls.where((call) => call.method == 'login').length, previous);
      await state.releaseLocalAccount();
      expect(
        calls
            .singleWhere((call) => call.method == 'releaseLocalAccount')
            .arguments['e164'],
        _account.e164,
      );
      state.dispose();
    },
  );

  test(
    'paired iOS does not offer takeover with unsynced or expired credentials',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final state = await loaded(
        _account.copyWith(jochenUrl: _url, pendingJochenSync: true),
      );
      state.iosBackend.updateStatus({'url': _url, 'connected': false});
      expect(state.canDial, isFalse);
      expect(state.canTakeOverLocally, isFalse);
      await state.takeOverLocally();
      state.current = state.current!.copyWith(
        pendingJochenSync: false,
        loginExpired: true,
      );
      // Expired logins can still dial the provider's public service numbers.
      expect(state.canDial, isTrue);
      expect(state.canTakeOverLocally, isFalse);
      await state.takeOverLocally();
      expect(calls.where((call) => call.method == 'takeOverAccount'), isEmpty);
      state.dispose();
    },
  );

  test('iOS manual retry refreshes its cached Router credential', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final state = await loaded(_account);
    failedLogins = 1;
    await state.connectVoice();
    await state.connectVoice();
    final logins = calls.where((call) => call.method == 'login').toList();
    expect(logins, hasLength(2));
    expect(logins[0].arguments['password'], 'fresh-router-token-1');
    expect(logins[1].arguments['password'], 'fresh-router-token-2');
    expect(state.client.requests, 2);
    expect(
      logins.every((call) => call.arguments['forceReconnect'] == true),
      isTrue,
    );
    expect(state.current!.phoneLoginToken, 'fresh-router-token-2');
    expect(state.voice.loggedIn, isTrue);
    state.dispose();
  });

  test(
    'Android recovery refreshes a cached Router token through the injected client',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final state = await loaded(_account);
      failedLogins = 1;
      await state.connectVoice();
      expect(state.client.requests, 1);
      await state.connectVoice();

      final logins = calls.where((call) => call.method == 'login').toList();
      expect(logins, hasLength(2));
      expect(logins[0].arguments['password'], 'fresh-router-token-1');
      expect(logins[1].arguments['password'], 'fresh-router-token-2');
      expect(state.client.requests, 2);
      expect(state.voice.loggedIn, isTrue);
      expect(
        (await state.vault.loadAll()).single.phoneLoginToken,
        'fresh-router-token-2',
      );
      state.dispose();
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
