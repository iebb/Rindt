import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/voice/ios_backend.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://jochen.example';
const _first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'first-token',
  accountId: 'first-account',
  jochenUrl: _url,
);
const _second = SavedAccount(
  mobile: '13900000002',
  countryCode: '86',
  httpToken: 'second-token',
  accountId: 'second-account',
  jochenUrl: _url,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> nativeCalls;
  late Map<String, dynamic> nativeState;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    nativeCalls = [];
    nativeState = {
      'url': _url,
      'token': 'pairing-token',
      'deviceId': 'device',
      'accounts': [_first.e164, _second.e164],
      'connected': true,
      'callkitEnabled': true,
      'notificationAuthorization': 'authorized',
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configureBackend') {
        nativeState = {
          ...nativeState,
          ...Map<String, dynamic>.from(call.arguments as Map),
        };
        return nativeState;
      }
      return switch (call.method) {
        'getBackend' || 'requestPushPermissions' => nativeState,
        'syncSmsAccounts' => {'capacity': 100},
        'login' => {'loggedIn': true, 'status': 'online'},
        _ => null,
      };
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> loadAccounts(AppState state) async {
    await state.ready;
    state.accounts = [_first, _second];
    state.current = _first;
    state.api.token = _first.httpToken;
    await state.vault.saveAll(state.accounts);
    await state.vault.setActive(_first.mobile);
  }

  test(
    'refresh blocks account actions and uses the selected account client',
    () async {
      final client = _DelayedClient();
      final state = _RefreshState(client);
      await loadAccounts(state);
      final refresh = state.refreshStatus();
      expect(state.accountOperationPending, true);
      await state.switchAccount(_second);
      await state.logout();
      state.beginRelogin(_second);
      state.beginAddAccount();
      expect(state.current?.e164, _first.e164);
      expect(state.accounts.length, 2);
      expect(state.addingAccount, false);
      expect(client.token, _first.httpToken);
      client.user.complete({
        'mobile': _first.mobile,
        'country_code': '86',
        'accountid': _first.accountId,
      });
      await refresh;
      expect(state.current?.accountId, _first.accountId);
      expect(state.accountOperationPending, false);
      state.dispose();
    },
  );

  test(
    'a late refresh cannot write the previous account response into another account',
    () async {
      final client = _DelayedClient();
      final state = _RefreshState(client);
      await loadAccounts(state);
      final refresh = state.refreshStatus();
      // A source change outside the normal UI must still invalidate the reply.
      state.current = _second;
      state.api.token = _second.httpToken;
      client.user.complete({
        'mobile': _first.mobile,
        'accountid': 'wrong-for-second',
        'icon': 'first-avatar',
      });
      await refresh;
      expect(state.current, same(_second));
      expect(state.accounts.last.accountId, _second.accountId);
      expect((await state.vault.loadAll()).last.accountId, _second.accountId);
      expect(client.remainingRequests, 0);
      state.dispose();
    },
  );

  test(
    'a user response for a different number never replaces the selected account',
    () async {
      final client = _DelayedClient();
      final state = _RefreshState(client);
      await loadAccounts(state);
      final refresh = state.refreshStatus();
      client.user.complete({
        'mobile': _second.mobile,
        'country_code': '86',
        'accountid': _second.accountId,
      });
      await refresh;
      expect(state.current?.mobile, _first.mobile);
      expect(state.current?.accountId, _first.accountId);
      expect(state.current?.loginExpired, true);
      expect(client.remainingRequests, 0);
      state.dispose();
    },
  );

  test(
    'leaving an in-flight Jochen login cannot switch or remove accounts',
    () async {
      final response = Completer<http.Response>();
      final backend = IosBackend(client: MockClient((_) => response.future));
      final state = AppState(iosBackend: backend);
      await loadAccounts(state);
      final connect = state.connectJochen(
        url: _url,
        token: 'pairing-token',
        callkitEnabled: true,
      );
      expect(state.accountOperationPending, true);
      await state.switchAccount(_second);
      await state.logout();
      state.beginRelogin(_second);
      expect(state.current, same(_first));
      expect(state.accounts.length, 2);
      expect(state.addingAccount, false);
      response.complete(
        http.Response(
          jsonEncode({
            'accounts': [_first.toJson(), _second.toJson()],
          }),
          200,
        ),
      );
      await connect;
      expect(state.accountOperationPending, false);
      expect(state.current?.e164, _first.e164);
      state.dispose();
    },
  );

  test(
    'switching or removing accounts cannot hang up an active call',
    () async {
      final state = AppState();
      await loadAccounts(state);
      nativeCalls.clear();
      state.voice.callId = 7;
      state.voice.callState = 'connected';
      await state.switchAccount(_second);
      await state.logout();
      state.beginRelogin(_second);
      state.beginAddAccount();
      expect(state.current, same(_first));
      expect(state.accounts.length, 2);
      expect(state.addingAccount, false);
      expect(nativeCalls.where((call) => call.method == 'logout'), isEmpty);
      expect(state.voice.inCall, true);
      state.dispose();
    },
  );

  test(
    'manual import switches message history and stops the previous voice account',
    () async {
      final state = AppState();
      await loadAccounts(state);
      state.records = [
        {'messageId': 'old-message', 'text': 'First account'},
      ];
      state.callHistory = [
        {'id': 'old-call'},
      ];
      state.voice.loggedIn = true;
      state.voice.status = 'online';
      await state.vault.saveMessage(_second.accountId, {
        'messageId': 'second-message',
        'text': 'Second account',
      });
      await state.vault.saveCall(_second.accountId, {'id': 'second-call'});
      nativeCalls.clear();
      final imported = await state.importRaw(
        jsonEncode({
          'accounts': [_second.toJson()],
        }),
      );
      expect(imported, 1);
      expect(state.current?.e164, _second.e164);
      expect(state.records.single['messageId'], 'second-message');
      expect(state.callHistory.single['id'], 'second-call');
      expect(
        nativeCalls.where((call) => call.method == 'logout'),
        hasLength(1),
      );
      // Exported credentials are local until explicitly uploaded to Jochen.
      expect(state.voice.loggedIn, false);
      expect(state.currentNeedsJochenSync, true);
      expect(nativeCalls.where((call) => call.method == 'login'), isEmpty);
      state.dispose();
    },
  );
}

class _RefreshState extends AppState {
  _RefreshState(this.client);
  final _DelayedClient client;
  @override
  CloudClient createAccountClient(SavedAccount account) {
    client.token = account.httpToken;
    return client;
  }
}

class _DelayedClient extends CloudClient {
  final user = Completer<Map<String, dynamic>>();
  int remainingRequests = 0;
  @override
  Future<Map<String, dynamic>> getUser() => user.future;
  @override
  Future<Map<String, dynamic>> getCallStatus(String deviceId) async {
    remainingRequests++;
    return {};
  }

  @override
  Future<Map<String, dynamic>> getShowPhoneInfo() async {
    remainingRequests++;
    return {};
  }

  @override
  Future<Map<String, dynamic>> openVoipStatus() async {
    remainingRequests++;
    return {};
  }

  @override
  Future<Map<String, dynamic>> getProfile() async {
    remainingRequests++;
    return {};
  }
}
