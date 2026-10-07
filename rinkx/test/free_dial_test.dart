import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Guest extends CloudClient {
  int applications = 0;
  @override
  Future<Set<String>> freeLoginNumbers() async => {'+8610086'};
  @override
  Future<Map<String, dynamic>> applyFreeAccount({
    required String number,
    required String deviceId,
    Map<String, String> deviceInfo = const {},
  }) async {
    applications++;
    expect(number, '+8610086');
    return {'sipUserName': '+8613900000000', 'sipPassword': 'guest', 'cstToken': 'temporary'};
  }
  @override
  void close() {}
}

class _State extends AppState {
  final guest = _Guest();
  @override
  Future<void> bootstrap() async {}
  @override
  CloudClient createPublicClient() => guest;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('expired login permits guest calls and rejects ordinary numbers', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('rinkx/voice');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'login' => {'loggedIn': true, 'status': 'online'},
        'dial' => {'callId': 1, 'state': 'dialing'},
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const account = SavedAccount(mobile: '13800000000', countryCode: '86', httpToken: '', loginExpired: true);
    final state = _State();
    await state.ready;
    addTearDown(state.dispose);
    state.accounts = [account];
    state.current = account;
    expect(state.canDial, true);
    expect(await state.dial('13800000001'), false);
    expect(state.guest.applications, 0);
    expect(await state.dial('10086'), true);
    expect(state.guest.applications, 1);
    final login = calls.singleWhere((call) => call.method == 'login');
    expect(login.arguments['registerGateway'], false);
    expect(login.arguments['e164'], '+8613900000000');
    expect(state.canDial, false);
  });
}
