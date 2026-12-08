import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'first-token',
  accountId: 'first',
  deviceId: 'first-device',
  phoneLoginToken: 'first-router',
  sipPasswordEnc: '249gmCj/xNHHT8nxX65+Un3fRS8L3EwD',
);
const _second = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: 'second-token',
  accountId: 'second',
  deviceId: 'second-device',
  phoneLoginToken: 'second-router',
  sipPasswordEnc: '249gmCj/xNHHT8nxX65+Un3fRS8L3EwD',
);

class _Client extends CloudClient {
  @override
  Future<Map<String, dynamic>> getUser() async => {};
  @override
  Future<Map<String, dynamic>> csbToken(String accountId) async => {
    'token': 'fresh-$accountId',
  };
  @override
  Future<Set<String>> freeLoginNumbers() async => {};
  @override
  Future<Map<String, dynamic>> hasForbidCallPhone(String phone) async => {};
  @override
  Future<Map<String, dynamic>> getProfile() async => {'allow_mo_voice': '1'};
  @override
  void close() {}
}

class _State extends AppState {
  final invalidTokens = <String>{};

  @override
  Future<void> bootstrap() async {}
  @override
  CloudClient createAccountClient(SavedAccount account) =>
      invalidTokens.contains(account.httpToken) ? _ExpiredClient() : _Client();
  @override
  CloudClient createPublicClient() => _Client();
}

class _ExpiredClient extends _Client {
  @override
  Future<Map<String, dynamic>> getUser() async =>
      throw ApiException('401', 'token expired');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'syncSmsAccounts' => {'capacity': 5},
        'login' => {'loggedIn': true, 'status': 'online'},
        'dial' => {'callId': 7, 'state': 'dialing'},
        _ => null,
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<_State> loaded() async {
    final state = _State();
    await state.ready;
    state.accounts = [_first, _second];
    state.current = _first;
    await state.vault.saveAll(state.accounts);
    addTearDown(state.dispose);
    return state;
  }

  test(
    'both accounts connect and inbox switching starts no new login',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final state = await loaded();
      await state.connectVoice();
      final registrations =
          calls
                  .singleWhere((call) => call.method == 'syncSmsAccounts')
                  .arguments['accounts']
              as List;
      expect(
        registrations.map((row) => row['e164']),
        containsAll([_first.e164, _second.e164]),
      );
      expect(registrations.map((row) => row['deviceId']).toSet(), {
        'first-device',
        'second-device',
      });
      state.voice.updateAccountStatus(_second.e164, 'online');
      calls.clear();
      await state.switchAccount(_second);
      await state.switchAccount(_first);
      expect(
        calls.where(
          (call) =>
              {'login', 'logout', 'syncSmsAccounts'}.contains(call.method),
        ),
        isEmpty,
      );
      expect(state.routerStatusFor(_first).online, isTrue);
      expect(state.routerStatusFor(_second).online, isTrue);
    },
  );

  test(
    'a call uses the selected account while the other account stays online',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final state = await loaded();
      state.voice.updateAccountStatus(_first.e164, 'online');
      state.voice.updateAccountStatus(_second.e164, 'online');
      await state.switchAccount(_second);
      expect(state.canDial, isTrue);
      expect(await state.dial('10010'), isTrue);
      expect(
        calls.singleWhere((call) => call.method == 'dial').arguments['e164'],
        _second.e164,
      );
      expect(calls.where((call) => call.method == 'logout'), isEmpty);
      expect(state.routerStatusFor(_first).online, isTrue);
    },
  );

  test(
    'an expired account is removed from Android background registration',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final state = await loaded();
      state.invalidTokens.add(_second.httpToken);
      await state.connectVoice();
      final registrations =
          calls
                  .singleWhere((call) => call.method == 'syncSmsAccounts')
                  .arguments['accounts']
              as List;
      expect(registrations.map((row) => row['e164']), [_first.e164]);
      expect(state.accounts.last.loginExpired, isTrue);
      expect(state.routerStatusFor(_first).online, isTrue);
    },
  );

  testWidgets(
    'all inboxes keeps messages from the same sender in the correct account',
    (tester) async {
      final state = await loaded();
      state.records = await state.vault.saveMessages(_first.e164, [
        {
          'messageId': 'same-id',
          'userId': '10086',
          'text': 'First account message',
          'sentTime': 10,
        },
      ]);
      await state.vault.saveMessages(_second.e164, [
        {
          'messageId': 'same-id',
          'userId': '10086',
          'text': 'Second account message',
          'sentTime': 20,
        },
      ]);
      await state.selectAllInboxes();
      expect(state.current!.e164, _first.e164);
      expect(state.inboxRecords, hasLength(2));
      await tester.pumpWidget(
        CupertinoApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            L10n.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
          ],
          supportedLocales: L10n.supportedLocales,
          home: HomePage(state: state),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('All inboxes'), findsOneWidget);
      expect(find.text('10086'), findsNWidgets(2));
      expect(find.text(_first.mobile), findsOneWidget);
      expect(find.text(_second.mobile), findsOneWidget);
      await tester.tap(find.text('Second account message'));
      await tester.pumpAndSettle();
      expect(find.text('Second account message'), findsOneWidget);
      expect(find.text('First account message'), findsNothing);
      expect(state.current!.e164, _first.e164);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('all inboxes is available only with multiple accounts', () async {
    final state = await loaded();
    await state.selectAllInboxes();
    expect(state.allInboxes, isTrue);
    state.accounts = [_first];
    expect(state.allInboxes, isFalse);
    await state.selectAllInboxes();
    expect(state.allInboxes, isFalse);
  });
}
