import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'incoming call overlay follows app and CallKit presentation ownership',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      rootBundle.clear();
      const channel = MethodChannel('rinkx/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final acknowledgements = <int>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'acknowledgeCallPresentation') {
          acknowledgements.add((call.arguments as Map)['callId'] as int);
          return null;
        }
        return switch (call.method) {
          'getBackend' => {'deviceId': 'test-device'},
          _ => {'capacity': 0},
        };
      });
      final state = AppState();
      await state.ready;
      const first = SavedAccount(
        mobile: '13800000001',
        countryCode: '86',
        httpToken: '',
        accountId: 'first',
      );
      const second = SavedAccount(
        mobile: '13800000002',
        countryCode: '86',
        httpToken: '',
        accountId: 'second',
      );
      state.accounts = [first, second];
      state.current = first;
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
          builder: (context, child) => ListenableBuilder(
            listenable: state,
            builder: (context, _) => Stack(
              children: [
                child!,
                if (state.voice.inCall) ActiveCallOverlay(state: state),
              ],
            ),
          ),
          home: const CupertinoPageScaffold(
            child: Center(child: Text('Account verification form')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> call(String status, {bool system = false}) =>
          messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('callState', {
                'callId': 99,
                'state': status,
                'systemIncomingPresentation': system,
                'accountKey': 'second',
                'number': '10086',
              }),
            ),
            (_) {},
          );
      await call('incoming');
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsOneWidget);
      expect(state.current, first);
      expect(acknowledgements, contains(99));
      acknowledgements.clear();
      // A late VoIP push takes presentation before its native callback finishes.
      await call('incoming', system: true);
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsNothing);
      expect(acknowledgements, isEmpty);
      expect(state.voice.inCall, isTrue);
      // A failed system report restores the same, still-answerable call.
      await call('incoming');
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsOneWidget);
      await call('connecting', system: true);
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsNothing);
      await call('connected', system: true);
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsOneWidget);
      await call('ended');
      await tester.pumpAndSettle();
      expect(find.text(second.display), findsNothing);
      expect(find.text('Account verification form'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      state.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'open SMS conversation updates live and closes when switching accounts',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      rootBundle.clear();
      const channel = MethodChannel('rinkx/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
          'getBackend' => {'deviceId': 'test-device'},
          'claimMessagePresentation' => false,
          _ => {'capacity': 0},
        },
      );
      final state = AppState();
      await state.ready;
      const first = SavedAccount(
        mobile: '13800000001',
        countryCode: '86',
        httpToken: '',
        accountId: 'first',
      );
      const second = SavedAccount(
        mobile: '13800000002',
        countryCode: '86',
        httpToken: '',
        accountId: 'second',
      );
      state.accounts = [first, second];
      state.current = first;
      state.records = await state.vault.saveMessage('first', {
        'messageId': 'before',
        'userId': '10086',
        'text': 'Before opening',
        'sentTime': 1,
      });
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
      await tester.tap(find.text('Before opening'));
      await tester.pumpAndSettle();
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('smsMessage', {
            'messageId': 'after',
            'accountKey': first.e164,
            'userId': '10086',
            'text': 'Arrived while reading',
            'sentTime': 2,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(find.text('Arrived while reading'), findsOneWidget);
      state.current = second;
      state.records = [
        {
          'messageId': 'other',
          'userId': '10010',
          'text': 'Other account inbox',
          'sentTime': 3,
        },
      ];
      state.flash(null);
      await tester.pumpAndSettle();
      expect(find.text('Before opening'), findsNothing);
      expect(find.text('Other account inbox'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      state.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
