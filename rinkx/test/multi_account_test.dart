import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/main.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/call_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _a = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'http-a',
  phoneLoginToken: 'router-a',
  sipPasswordEnc: 'test-sip-a',
  accountId: 'a',
);
const _b = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: 'http-b',
  phoneLoginToken: 'router-b',
  sipPasswordEnc: 'test-sip-b',
  accountId: 'b',
);
const _url = 'https://jochen.example';

class _Client extends CloudClient {
  _Client(this.account);
  final SavedAccount? account;
  final operations = <String>[];
  Future<Map<String, dynamic>>? userResponse;
  @override
  Future<Set<String>> freeLoginNumbers() async => {};
  @override
  Future<Map<String, dynamic>> getUser() async {
    operations.add('user');
    return userResponse ??
        {'mobile': account!.mobile, 'country_code': account!.countryCode};
  }

  @override
  Future<Map<String, dynamic>> hasForbidCallPhone(String phone) async => {};
  @override
  Future<Map<String, dynamic>> getProfile() async => {'allow_mo_voice': 1};
  @override
  Future<Map<String, dynamic>> csbToken(String accountId) async {
    operations.add('token:$accountId');
    return {'token': 'fresh-$accountId'};
  }

  @override
  void close() {}
}

class _State extends AppState {
  final clients = <String, _Client>{};
  @override
  Future<void> bootstrap() async {}
  @override
  CloudClient createAccountClient(SavedAccount account) =>
      clients.putIfAbsent(account.e164, () => _Client(account));
  @override
  CloudClient createPublicClient() => _Client(null);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Map<String, dynamic> native;
  bool dialFails = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    calls = [];
    native = {
      'deviceId': 'test-device',
      'accounts': [_a.e164, _b.e164],
    };
    dialFails = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getBackend':
          return native;
        case 'reserveOutgoingCall':
          return {...native, 'preparingAccount': call.arguments['e164']};
        case 'cancelPreparedCall':
          return {...native, 'preparingAccount': ''};
        case 'setIncomingAccounts':
          native = {
            ...native,
            'incomingAccounts': call.arguments['accounts'],
            'incomingAccountsConfigured': true,
          };
          return native;
        case 'login':
        case 'takeOverAccount':
          return {'loggedIn': true, 'status': 'online'};
        case 'dial':
          if (dialFails) throw PlatformException(code: 'microphone_denied');
          return {'callId': 7, 'state': 'dialing'};
        case 'claimMessagePresentation':
          return true;
        case 'syncSmsAccounts':
          return {'capacity': 100};
        default:
          return null;
      }
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<_State> loaded({bool server = false}) async {
    final state = _State();
    await state.ready;
    state.accounts = [
      _a.copyWith(jochenUrl: server ? _url : ''),
      _b.copyWith(jochenUrl: server ? _url : ''),
    ];
    state.current = state.accounts.first;
    await state.vault.saveAll(state.accounts);
    await state.vault.setActive(_a.e164);
    if (server) {
      native = {
        ...native,
        'url': _url,
        'connected': true,
        'incomingRoutes': {_a.e164: 'telegram', _b.e164: 'telegram'},
      };
    }
    state.iosBackend.updateStatus(native);
    for (final account in state.accounts) {
      state.voice.updateAccountStatus(account.e164, 'online');
    }
    await state.selectOutgoingAccount(state.accounts.first, makeDefault: true);
    calls.clear();
    return state;
  }

  test(
    'browsing and temporary outgoing selection never reconnect accounts or change the default',
    () async {
      final state = await loaded();
      await state.vault.saveCall(_a.e164, {'id': 'call-a', 'number': '10086'});
      await state.vault.saveCall(_b.e164, {'id': 'call-b', 'number': '10010'});
      await state.selectOutgoingAccount(state.accounts[1]);
      await state.switchAccount(state.accounts[1]);
      await state.switchAccount(state.accounts[0]);
      expect(state.current!.e164, _a.e164);
      expect(state.outgoingAccount!.e164, _b.e164);
      expect(state.defaultOutgoingAccount!.e164, _a.e164);
      expect(await state.vault.loadDefaultOutgoingE164(), _a.e164);
      expect(state.dialCallHistory.single['id'], 'call-b');
      expect(
        calls.where(
          (c) => {'login', 'logout', 'takeOverAccount'}.contains(c.method),
        ),
        isEmpty,
      );
      state.dispose();
    },
  );

  for (final server in [false, true]) {
    test(
      'outgoing uses its own credentials and full local signaling, server=$server',
      () async {
        final state = await loaded(server: server);
        await state.selectOutgoingAccount(state.accounts[1]);
        expect(state.canDial, true);
        expect(await state.dial('+8613800100186'), true);
        expect(state.current!.e164, _a.e164);
        expect(calls.first.method, 'reserveOutgoingCall');
        expect(calls.first.arguments['e164'], _b.e164);
        expect(state.clients[_a.e164], isNull);
        expect(state.clients[_b.e164]!.operations, contains('user'));
        final login = calls.singleWhere(
          (c) => c.method == (server ? 'takeOverAccount' : 'login'),
        );
        expect(login.arguments['e164'], _b.e164);
        expect(login.arguments['accountKey'], _b.e164);
        expect(
          calls.singleWhere((c) => c.method == 'dial').arguments['e164'],
          _b.e164,
        );
        expect(
          calls.where(
            (c) => c.method == 'logout' || c.method == 'cancelPreparedCall',
          ),
          isEmpty,
        );
        state.dispose();
      },
    );
  }

  test('failed outgoing setup cancels only its reserved account', () async {
    final state = await loaded(server: true);
    await state.selectOutgoingAccount(state.accounts[1]);
    dialFails = true;
    expect(await state.dial('+8613800100186'), false);
    final cancel = calls.singleWhere((c) => c.method == 'cancelPreparedCall');
    expect(cancel.arguments['e164'], _b.e164);
    expect(
      calls.where((c) => c.method == 'logout' || c.method == 'hangup'),
      isEmpty,
    );
    expect(state.accountOperationPending, false);
    state.dispose();
  });

  test(
    'preparing a call locks selection before network authentication finishes',
    () async {
      final state = await loaded(server: true);
      final response = Completer<Map<String, dynamic>>();
      (state.createAccountClient(_a) as _Client).userResponse = response.future;
      final dialing = state.dial('+8613800100186');
      await Future<void>.delayed(Duration.zero);
      expect(calls.first.method, 'reserveOutgoingCall');
      await state.selectOutgoingAccount(state.accounts[1]);
      await state.switchAccount(state.accounts[1]);
      expect(state.outgoingAccount!.e164, _a.e164);
      expect(state.current!.e164, _a.e164);
      response.complete({});
      expect(await dialing, true);
      state.dispose();
    },
  );

  test(
    'incoming preferences leave SMS subscriptions and outgoing eligibility intact',
    () async {
      final state = await loaded(server: true);
      native = {
        ...native,
        'incomingRoutes': {_a.e164: 'ios', _b.e164: 'ios'},
      };
      state.iosBackend.updateStatus(native);
      await state.setIncomingEnabled(state.accounts[0], false);
      expect(state.incomingEnabled(state.accounts[0]), false);
      expect(state.incomingEnabled(state.accounts[1]), true);
      expect(state.iosBackend.accountNumbers, [_a.e164, _b.e164]);
      expect(state.canDial, true);
      expect(calls.map((c) => c.method), ['setIncomingAccounts']);
      state.iosBackend.updateStatus({
        ...native,
        'incomingAccounts': <String>[],
      });
      expect(state.accounts.any(state.incomingEnabled), false);
      expect(state.canDial, true);
      state.dispose();
    },
  );

  test(
    'a Telegram destination cannot be changed by a device reception toggle',
    () async {
      final state = await loaded(server: true);
      await state.setIncomingEnabled(state.accounts.first, false);
      expect(calls, isEmpty);
      expect(state.incomingEnabled(state.accounts.first), true);
      expect(state.canDial, true);
      state.dispose();
    },
  );

  test(
    'SMS with identical IDs stays in its own account and claims a separate banner',
    () async {
      final state = await loaded();
      for (final account in [_a, _b]) {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('smsMessage', {
              'accountKey': account.e164,
              'messageId': 'same-id',
              'text': account.mobile,
            }),
          ),
          (_) {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        state.dismissToast();
      }
      expect(
        (await state.vault.loadMessages(_a.e164)).single['text'],
        _a.mobile,
      );
      expect(
        (await state.vault.loadMessages(_b.e164)).single['text'],
        _b.mobile,
      );
      expect(
        calls
            .where((c) => c.method == 'claimMessagePresentation')
            .map((c) => c.arguments['account']),
        [_a.e164, _b.e164],
      );
      state.dispose();
    },
  );

  testWidgets(
    'iOS call settings fit a narrow screen and change default without changing the inbox',
    (tester) async {
      tester.view.physicalSize = const Size(320, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = await loaded();
      await tester.pumpWidget(RindtApp(state: state));
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(CupertinoTabScaffold));
      Navigator.of(context).push(
        CupertinoPageRoute<void>(
          builder: (_) => CallSettingsPage(state: state),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Default outgoing number'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_b.e164).last);
      await tester.pumpAndSettle();
      expect(state.defaultOutgoingAccount!.e164, _b.e164);
      expect(state.current!.e164, _a.e164);
      await tester.tap(find.byType(CupertinoSwitch).first);
      await tester.pumpAndSettle();
      expect(state.incomingEnabled(state.accounts.first), false);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
