import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/jochen_settings_page.dart';
import 'package:rinkx/ui/login_page.dart';
import 'package:rinkx/voice/ios_backend.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://jochen.example';
const _account = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'server-token',
  accountId: 'account-one',
  sipPasswordEnc: 'server-sip',
  jochenUrl: _url,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, dynamic> nativeState;
  late List<MethodCall> nativeCalls;
  late List<http.Request> requests;
  late List<SavedAccount> remoteAccounts;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    rootBundle.clear();
    requests = [];
    nativeCalls = [];
    remoteAccounts = [_account];
    nativeState = {
      'url': _url,
      'token': 'pairing-token',
      'deviceId': 'test-device',
      'accounts': [_account.e164],
      'connected': true,
      'connectionState': 'connected',
      'callkitEnabled': true,
      'notificationAuthorization': 'authorized',
      'apnsToken': 'test-apns-token',
      'voipToken': 'test-voip-token',
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      switch (call.method) {
        case 'getBackend':
        case 'requestPushPermissions':
          return nativeState;
        case 'configureBackend':
          nativeState = {
            ...nativeState,
            ...Map<String, dynamic>.from(call.arguments as Map),
          };
          return nativeState;
        case 'login':
          return {'loggedIn': true, 'status': 'online'};
        case 'syncSmsAccounts':
          return {'capacity': 100};
        case 'releaseLocalAccount':
          return nativeState;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<AppState> stateWith(List<SavedAccount> accounts) async {
    final backend = IosBackend(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'accounts': remoteAccounts.map((a) => a.toJson()).toList(),
          }),
          200,
        );
      }),
    );
    final state = AppState(iosBackend: backend);
    await state.ready;
    state.accounts = accounts;
    state.current = accounts.firstOrNull;
    await state.vault.saveAll(accounts);
    return state;
  }

  Future<void> openSettings(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          L10n.delegate,
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: L10n.supportedLocales,
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: Center(
              child: CupertinoButton(
                onPressed: () => Navigator.of(context).push(
                  CupertinoPageRoute<void>(
                    builder: (_) => JochenSettingsPage(state: state),
                  ),
                ),
                child: const Text('Open settings'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
  }

  Future<void> tapAction(WidgetTester tester, String text) async {
    final action = find.widgetWithText(CupertinoButton, text);
    await tester.scrollUntilVisible(
      action,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(action);
    await tester.pumpAndSettle();
  }

  Future<void> closeSettings(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    state.dispose();
  }

  testWidgets(
    'upload is the primary action and server account sync remains a small action',
    (tester) async {
      final pending = _account.copyWith(
        httpToken: 'renewed-token',
        pendingJochenSync: true,
      );
      final state = await stateWith([pending]);
      await openSettings(tester, state);
      final upload = find.widgetWithText(CupertinoButton, 'Sync to Jochen');
      final download = find.widgetWithText(
        CupertinoButton,
        'Sync server accounts',
      );
      Color? buttonBackground(Finder button) => tester
          .widgetList<DecoratedBox>(
            find.descendant(of: button, matching: find.byType(DecoratedBox)),
          )
          .map((box) => box.decoration)
          .whereType<ShapeDecoration>()
          .first
          .color;
      expect(buttonBackground(upload), isNotNull);
      expect(buttonBackground(download), isNull);
      expect(
        tester.widget<Text>(find.text('Sync server accounts')).style!.fontSize,
        13,
      );
      await tapAction(tester, 'Sync to Jochen');
      expect(requests.map((request) => request.method), ['GET', 'POST']);
      expect(state.current!.pendingJochenSync, false);
      expect(find.text('Synced'), findsOneWidget);
      expect(find.text('Sync to Jochen'), findsNothing);
      expect(find.text('Sync server accounts'), findsOneWidget);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'green checks follow actual server connection and reception readiness',
    (tester) async {
      final state = await stateWith([_account]);
      state.voice.updateAccountStatus(
        _account.accountId,
        'connecting',
        owner: 'server',
      );
      await openSettings(tester, state);
      final checks = find.byIcon(CupertinoIcons.check_mark_circled_solid);
      expect(checks, findsOneWidget);
      state.voice.updateAccountStatus(
        _account.accountId,
        'online',
        owner: 'server',
      );
      await tester.pumpAndSettle();
      expect(find.text('Server reception ready'), findsOneWidget);
      expect(checks, findsNWidgets(2));
      expect(
        tester.widgetList<Icon>(checks).map((icon) => icon.color),
        everyElement(
          CupertinoColors.systemGreen.resolveFrom(tester.element(checks.first)),
        ),
      );
      state.iosBackend.updateStatus({
        ...nativeState,
        'connected': false,
        'connectionState': 'reconnecting',
      });
      await tester.pump();
      expect(checks, findsNothing);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'service failures remain visible despite granted notification permission',
    (tester) async {
      nativeState['pushErrorCode'] = 'push_registration_failed';
      nativeState['callkitErrorCode'] = 'callkit_unavailable';
      final state = await stateWith([_account]);
      await openSettings(tester, state);
      expect(find.text('Notification permission'), findsOneWidget);
      expect(find.text('Push service'), findsOneWidget);
      expect(find.text('Unavailable'), findsNWidgets(2));
      state.iosBackend.updateStatus({
        ...nativeState,
        'pushErrorCode': '',
        'callkitErrorCode': '',
      });
      await tester.pumpAndSettle();
      expect(find.text('Unavailable'), findsNothing);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'empty connected server can sync and offers phone sign-in',
    (tester) async {
      nativeState['accounts'] = <String>[];
      remoteAccounts = [];
      final state = await stateWith([]);
      await openSettings(tester, state);
      expect(find.text('No accounts on this server'), findsOneWidget);
      expect(find.text('Jochen connected'), findsOneWidget);
      await tapAction(tester, 'Sync server accounts');
      expect(find.text('Synced'), findsOneWidget);
      expect(state.iosBackend.configured, true);
      expect(state.current, isNull);
      await tapAction(tester, 'Phone sign-in');
      expect(state.addingAccount, true);
      expect(find.text('Open settings'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'paired accountless login page keeps server settings accessible',
    (tester) async {
      nativeState['accounts'] = <String>[];
      remoteAccounts = [];
      final state = await stateWith([]);
      await tester.pumpWidget(
        CupertinoApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            L10n.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: L10n.supportedLocales,
          home: LoginPage(state: state),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sign in with Jochen'), findsNothing);
      expect(find.text('Phone sign-in'), findsOneWidget);
      await tester.tap(find.text('Jochen server'));
      await tester.pumpAndSettle();
      expect(find.text('No accounts on this server'), findsOneWidget);
      await tapAction(tester, 'Sync server accounts');
      expect(find.text('Synced'), findsOneWidget);
      await tapAction(tester, 'Phone sign-in');
      expect(find.text('No accounts on this server'), findsNothing);
      expect(state.addingAccount, true);
      expect(tester.takeException(), isNull);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'CallKit can be saved without uploading an expired pending account',
    (tester) async {
      const pending = SavedAccount(
        mobile: '13900000002',
        countryCode: '86',
        httpToken: '',
        loginExpired: true,
        pendingJochenSync: true,
      );
      final state = await stateWith([_account, pending]);
      await openSettings(tester, state);
      await tester.tap(find.byType(CupertinoSwitch));
      await tester.pumpAndSettle();
      await tapAction(tester, 'Save');
      expect(
        requests,
        isEmpty,
        reason:
            'Saving settings must not fetch or restore removed server accounts',
      );
      expect(find.text('Saved'), findsOneWidget);
      expect(
        nativeCalls
            .lastWhere((call) => call.method == 'configureBackend')
            .arguments['callkitEnabled'],
        false,
      );
      expect(
        state.accounts
            .firstWhere((account) => account.mobile == pending.mobile)
            .pendingJochenSync,
        true,
      );
      expect(find.text('Verify the accounts that need syncing'), findsNothing);
      await tapAction(tester, 'Sync to Jochen');
      expect(
        find.text('Verify the accounts that need syncing'),
        findsOneWidget,
      );
      expect(requests.every((request) => request.method == 'GET'), true);
      expect(state.iosBackend.callkitEnabled, false);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'connected unchanged settings can fetch newly added server accounts',
    (tester) async {
      final state = await stateWith([_account]);
      remoteAccounts = [
        _account,
        const SavedAccount(
          mobile: '13900000002',
          countryCode: '86',
          httpToken: 'second-token',
        ),
      ];
      await openSettings(tester, state);
      await tapAction(tester, 'Sync server accounts');
      await tester.tap(find.byType(CupertinoSwitch).at(1));
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(requests, hasLength(1));
      expect(requests.single.method, 'GET');
      expect(state.accounts.map((account) => account.mobile), [
        '13800000001',
        '13900000002',
      ]);
      expect(find.text('Synced'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.refresh), findsNothing);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'editing a saved form clears feedback while backend status updates do not',
    (tester) async {
      final state = await stateWith([_account]);
      await openSettings(tester, state);
      await tester.tap(find.byType(CupertinoSwitch));
      await tester.pumpAndSettle();
      await tapAction(tester, 'Save');
      expect(find.text('Saved'), findsOneWidget);
      state.iosBackend.updateStatus(nativeState);
      await tester.pumpAndSettle();
      expect(find.text('Saved'), findsOneWidget);
      await tester.drag(find.byType(ListView), const Offset(0, 1500));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(CupertinoTextFormFieldRow).at(1),
        'changed-token',
      );
      await tester.pump();
      expect(find.text('Saved'), findsNothing);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'connected server retries its provider without a misleading retry button',
    (tester) async {
      final state = await stateWith([_account]);
      state.voice.updateAccountStatus(
        _account.accountId,
        'failed',
        errorCode: 'connection_failed',
      );
      await openSettings(tester, state);
      expect(find.text('Voice connection failed'), findsOneWidget);
      expect(find.text('Retrying automatically'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      expect(requests, isEmpty);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'server expiry offers login, then renewed credentials offer syncing',
    (tester) async {
      final state = await stateWith([_account]);
      state.voice.updateAccountStatus(
        _account.accountId,
        'online',
        authExpired: true,
      );
      expect(state.accountNeedsRelogin(_account), isTrue);
      await openSettings(tester, state);
      expect(find.text('Login expired'), findsOneWidget);
      expect(find.text('Sign in again'), findsOneWidget);
      final renewed = _account.copyWith(
        httpToken: 'renewed-token',
        loginExpired: false,
        pendingJochenSync: true,
      );
      state.accounts = [renewed];
      state.current = renewed;
      state.flash(null);
      await tester.pumpAndSettle();
      expect(state.accountNeedsRelogin(renewed), isFalse);
      expect(find.text('Sign in again'), findsNothing);
      expect(find.text('Waiting to sync'), findsOneWidget);
      expect(find.text('Sync to Jochen'), findsOneWidget);
      expect(
        requests,
        isEmpty,
        reason: 'Status changes must not upload credentials',
      );
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'retry uses saved server settings and preserves edits',
    (tester) async {
      nativeState['connected'] = false;
      nativeState['connectionState'] = 'failed';
      nativeState['errorCode'] = 'network_error';
      final state = await stateWith([_account]);
      state.voice.updateAccountStatus(
        _account.accountId,
        'online',
        authExpired: true,
      );
      expect(state.routerStatusFor(_account).authExpired, isTrue);
      await openSettings(tester, state);
      await tester.enterText(
        find.byType(CupertinoTextFormFieldRow).at(1),
        'unsaved-token',
      );
      final callsBefore = nativeCalls.length;
      await tapAction(tester, 'Retry');
      expect(
        nativeCalls.skip(callsBefore).map((call) => call.method),
        contains('getBackend'),
      );
      expect(
        nativeCalls
            .skip(callsBefore)
            .where((call) => call.method == 'configureBackend'),
        isEmpty,
      );
      expect(
        tester
            .widget<CupertinoTextFormFieldRow>(
              find.byType(CupertinoTextFormFieldRow).at(1),
            )
            .controller!
            .text,
        'unsaved-token',
      );
      expect(state.iosBackend.token, 'pairing-token');
      expect(requests, isEmpty);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'restoration after reopening targets the paused account and preserves settings drafts',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const second = SavedAccount(
        mobile: '13800000002',
        countryCode: '86',
        httpToken: 'fixture',
        accountId: 'account-two',
        sipPasswordEnc: 'fixture',
        jochenUrl: _url,
      );
      nativeState['accounts'] = [_account.e164, second.e164];
      nativeState['restorableAccounts'] = [second.e164];
      final state = await stateWith([_account, second]);
      state.voice.updateAccountStatus(
        second.accountId,
        'paused',
        owner: 'server',
      );
      await openSettings(tester, state);
      expect(find.text('Server reception paused'), findsOneWidget);
      expect(
        find.text('Jochen will handle incoming calls again'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byType(CupertinoTextFormFieldRow).at(1),
        'unsaved-token',
      );
      await tapAction(tester, 'Restore server reception');
      expect(
        nativeCalls
            .where((call) => call.method == 'releaseLocalAccount')
            .single
            .arguments['e164'],
        second.e164,
      );
      expect(state.current!.e164, _account.e164);
      expect(
        nativeCalls.where((call) => call.method == 'configureBackend'),
        isEmpty,
      );
      expect(
        tester
            .widget<CupertinoTextFormFieldRow>(
              find.byType(CupertinoTextFormFieldRow).at(1),
            )
            .controller!
            .text,
        'unsaved-token',
      );
      expect(
        find.text('Server reception ready'),
        findsNothing,
        reason: 'The request alone does not mean reception is ready',
      );
      state.iosBackend.updateStatus({
        ...nativeState,
        'takeoverPending': true,
        'restoringAccounts': [second.e164],
      });
      await tester.pump();
      expect(find.text('Restoring server reception'), findsOneWidget);
      final button = tester.widget<CupertinoButton>(
        find.widgetWithText(CupertinoButton, 'Restore server reception'),
      );
      expect(button.onPressed, isNull);
      state.iosBackend.updateStatus({
        ...nativeState,
        'receptionRestoreErrors': {second.e164: 'handoff_pending'},
      });
      await tester.pumpAndSettle();
      expect(find.text('Retry restoration'), findsOneWidget);
      expect(
        find.text('Reception was not restored. Try again'),
        findsOneWidget,
      );
      state.iosBackend.updateStatus({
        ...nativeState,
        'restorableAccounts': [],
        'restoringAccounts': [],
        'receptionRestoreErrors': {},
      });
      state.voice.updateAccountStatus(
        second.accountId,
        'online',
        owner: 'server',
      );
      await tester.pumpAndSettle();
      expect(find.text('Server reception ready'), findsOneWidget);
      expect(find.text('Restore server reception'), findsNothing);
      expect(find.text('Retry restoration'), findsNothing);
      expect(tester.takeException(), isNull);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'another phone has a clear status without an unsafe restoration button',
    (tester) async {
      nativeState['otherDeviceAccounts'] = [_account.e164];
      final state = await stateWith([_account]);
      state.voice.updateAccountStatus(
        _account.accountId,
        'paused',
        owner: 'server',
      );
      await openSettings(tester, state);
      expect(find.text('Reception is on another phone'), findsOneWidget);
      expect(find.text('Restore server reception'), findsNothing);
      expect(
        nativeCalls.where((call) => call.method == 'releaseLocalAccount'),
        isEmpty,
      );
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'server accounts expose reauthentication when their state expires',
    (tester) async {
      final state = await stateWith([_account]);
      await openSettings(tester, state);
      expect(find.text('Sign in again'), findsNothing);
      final expired = _account.copyWith(loginExpired: true);
      state.accounts = [expired];
      state.current = expired;
      state.flash(null);
      await tester.pumpAndSettle();
      await tapAction(tester, 'Sign in again');
      expect(state.addingAccount, true);
      expect(state.loginMobile, _account.mobile);
      expect(find.text('Open settings'), findsOneWidget);
      expect(requests, isEmpty);
      await closeSettings(tester, state);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
