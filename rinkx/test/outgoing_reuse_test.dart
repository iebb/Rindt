import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ReadyClient extends CloudClient {
  var tokenRequests = 0;
  @override
  Future<Set<String>> freeLoginNumbers() async => {};
  @override
  Future<Map<String, dynamic>> getUser() async => {};
  @override
  Future<Map<String, dynamic>> hasForbidCallPhone(String phone) async => {};
  @override
  Future<Map<String, dynamic>> getProfile() async => {'allow_mo_voice': 1};
  @override
  Future<Map<String, dynamic>> csbToken(String accountId) async {
    tokenRequests++;
    throw StateError(
      'An already prepared account should reuse its Router token',
    );
  }

  @override
  void close() {}
}

class _ReadyState extends AppState {
  final client = _ReadyClient();
  @override
  Future<void> bootstrap() async {}
  @override
  CloudClient createAccountClient(SavedAccount account) => client;
  @override
  CloudClient createPublicClient() => client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test(
    'dialing a prepared local account reuses its existing Router token',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({});
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'takeOverAccount' => {
            'loggedIn': true,
            'status': 'online',
            'owner': 'local',
          },
          'dial' => {'callId': 7, 'state': 'dialing'},
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const account = SavedAccount(
        mobile: '13800000001',
        countryCode: '86',
        httpToken: 'synthetic-http-token',
        phoneLoginToken: 'existing-router-token',
        sipPasswordEnc: 'synthetic-sip-password',
        accountId: 'account-one',
        jochenUrl: 'https://jochen.example',
      );
      final state = _ReadyState();
      await state.ready;
      state.accounts = [account];
      state.current = account;
      await state.vault.saveAll([account]);
      state.iosBackend.updateStatus({
        'url': account.jochenUrl,
        'connected': true,
        'accounts': [account.e164],
        'localAccounts': [account.e164],
        'outgoingReadyUntil': {
          account.e164: DateTime.now()
              .add(const Duration(seconds: 120))
              .millisecondsSinceEpoch,
        },
      });
      state.voice.updateAccountStatus(account.e164, 'online', owner: 'local');
      expect(state.canDial, true);
      expect(await state.dial('075512345678'), true);
      expect(state.client.tokenRequests, 0);
      final takeover = calls.singleWhere(
        (call) => call.method == 'takeOverAccount',
      );
      expect(takeover.arguments['password'], 'existing-router-token');
      expect(takeover.arguments['purpose'], 'outgoing');
      expect(calls.where((call) => call.method == 'login'), isEmpty);
      expect(
        calls.singleWhere((call) => call.method == 'dial').arguments['number'],
        '+8675512345678',
      );
      expect(
        calls.where((call) => call.method == 'cancelPreparedCall'),
        isEmpty,
      );
      expect(state.voice.callState, 'dialing');
      state.dispose();
    },
  );
}
