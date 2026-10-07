import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://jochen.example';
const _account = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'synthetic-token',
  accountId: 'account-one',
  sipPasswordEnc: 'synthetic-sip-password',
  jochenUrl: _url,
);

class _TokenClient extends CloudClient {
  final response = Completer<Map<String, dynamic>>();
  int requests = 0;
  @override
  Future<Map<String, dynamic>> csbToken(String accountId) {
    requests++;
    return response.future;
  }

  @override
  void close() {}
}

class _InteractionState extends AppState {
  final client = _TokenClient();
  final forwarding = <bool>[];
  final dialed = <String>[];
  @override
  Future<void> bootstrap() async {}
  @override
  CloudClient createAccountClient(SavedAccount account) => client;
  @override
  Future<bool> setForward(bool enabled, {SavedAccount? account}) async {
    forwarding.add(enabled);
    return true;
  }

  @override
  Future<bool> dial(String number) async {
    dialed.add(number);
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Completer<Map<String, dynamic>> takeover;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    rootBundle.clear();
    calls = [];
    takeover = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'getBackend' => <String, dynamic>{},
        'takeOverAccount' => takeover.future,
        'releaseLocalAccount' => {
          'url': _url,
          'connected': true,
          'accounts': [_account.e164],
        },
        _ => null,
      };
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<_InteractionState> open(
    WidgetTester tester,
    SavedAccount account,
  ) async {
    final state = _InteractionState();
    await state.ready;
    state.accounts = [account];
    state.current = account;
    await state.vault.saveAll([account]);
    if (account.jochenUrl.isNotEmpty) {
      state.iosBackend.updateStatus({
        'url': _url,
        'accounts': [account.e164],
        'connected': true,
        'connectionState': 'connected',
      });
    }
    state.voice.updateAccountStatus(
      account.accountId,
      'online',
      owner: 'server',
    );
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
    return state;
  }

  Future<void> close(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    state.dispose();
  }

  for (final size in [const Size(320, 667), const Size(390, 844)]) {
    testWidgets(
      'prepare calls keeps the dialpad usable at ${size.width} x ${size.height}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = await open(tester, _account);
        await tester.tap(find.byIcon(CupertinoIcons.phone));
        await tester.pumpAndSettle();
        final field = find.byType(CupertinoTextField);
        CupertinoButton dialButton() => tester.widget<CupertinoButton>(
          find
              .ancestor(
                of: find.byIcon(CupertinoIcons.phone_fill),
                matching: find.byType(CupertinoButton),
              )
              .first,
        );
        await tester.enterText(field, '95566');
        await tester.pump();
        final reminder = find.text('Remember to include the local area code.');
        expect(reminder, findsOneWidget);
        expect(
          tester.widget<Text>(reminder).style!.color,
          CupertinoColors.destructiveRed.resolveFrom(tester.element(reminder)),
        );
        expect(dialButton().onPressed, isNotNull);
        await tester.tap(find.text('Prepare calls'));
        await tester.pump();
        expect(state.client.requests, 1);
        expect(state.busy, true);
        expect(find.text('Preparing calls…'), findsOneWidget);
        expect(dialButton().onPressed, isNull);
        await tester.tap(find.text('1'));
        await tester.pump();
        expect(
          tester.widget<CupertinoTextField>(field).controller!.text,
          '955661',
        );
        expect(state.dialed, isEmpty);
        state.client.response.complete({'token': 'fresh-router-token'});
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          if (calls.any((call) => call.method == 'takeOverAccount')) break;
        }
        final request = calls.singleWhere(
          (call) => call.method == 'takeOverAccount',
        );
        expect(request.arguments['purpose'], 'outgoing');
        expect(request.arguments['e164'], _account.e164);
        expect(dialButton().onPressed, isNull);
        state.iosBackend.updateStatus({
          'url': _url,
          'accounts': [_account.e164],
          'connected': true,
          'preparingAccount': _account.e164,
        });
        await tester.pump();
        expect(find.text('Preparing calls…'), findsOneWidget);
        await tester.runAsync(() async {
          takeover.complete({
            'loggedIn': true,
            'status': 'online',
            'owner': 'local',
          });
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          dialButton().onPressed,
          isNull,
          reason: 'Native handoff is still preparing',
        );
        state.iosBackend.updateStatus({
          'url': _url,
          'accounts': [_account.e164],
          'connected': true,
          'localAccounts': [_account.e164],
          'outgoingReadyUntil': {
            _account.e164: DateTime.now()
                .add(const Duration(seconds: 120))
                .millisecondsSinceEpoch,
          },
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(state.busy, false);
        expect(
          find.textContaining('Ready to call. Return to server in '),
          findsOneWidget,
        );
        expect(find.text('Restore server reception'), findsOneWidget);
        expect(find.text('Preparing calls…'), findsNothing);
        expect(dialButton().onPressed, isNotNull);
        expect(
          tester.widget<CupertinoTextField>(field).controller!.text,
          '955661',
        );
        await tester.enterText(field, '10086');
        await tester.pump();
        expect(reminder, findsNothing);
        await tester.tap(find.text('Restore server reception'));
        await tester.pumpAndSettle();
        expect(
          calls.where((call) => call.method == 'releaseLocalAccount'),
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
        await close(tester, state);
      },
      variant: TargetPlatformVariant({TargetPlatform.iOS}),
    );
  }

  for (final trusted in [true, false]) {
    testWidgets(
      'hosting confirmation respects trusted=$trusted',
      (tester) async {
        final account = _account.copyWith(
          jochenUrl: '',
          authenticationCode: trusted ? '1' : '',
          csForward: '1',
        );
        final state = await open(tester, account);
        await tester.tap(find.byIcon(CupertinoIcons.person_2));
        await tester.pumpAndSettle();
        final toggle = find.byType(CupertinoSwitch).first;
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        if (trusted) {
          expect(find.byType(CupertinoAlertDialog), findsNothing);
          expect(state.forwarding, [true]);
        } else {
          expect(find.byType(CupertinoAlertDialog), findsOneWidget);
          expect(state.forwarding, isEmpty);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(state.forwarding, isEmpty);
        }
        expect(tester.takeException(), isNull);
        await close(tester, state);
      },
      variant: TargetPlatformVariant({TargetPlatform.iOS}),
    );
  }
}
