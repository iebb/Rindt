import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';

class _CallState extends AppState {
  @override
  Future<void> bootstrap() async {}
}

void main() {
  for (final size in [const Size(320, 667), const Size(390, 844)]) {
    testWidgets(
      'in-call keypad fits without scrolling at ${size.width} x ${size.height}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const channel = MethodChannel('rinkx/voice');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final requests = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          requests.add(call);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final state = _CallState();
        await state.ready;
        const account = SavedAccount(
          mobile: '13800000001',
          countryCode: '86',
          httpToken: 'test-token',
          accountId: 'first',
        );
        state.current = account;
        state.accounts = [account];
        state.voice
          ..callId = 9
          ..callState = 'connected'
          ..callNumber = '10086'
          ..recording = defaultTargetPlatform == TargetPlatform.iOS
          ..callMediaMode = defaultTargetPlatform == TargetPlatform.iOS
              ? 'direct_mobile'
              : '';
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
            home: Stack(
              children: [
                const SizedBox.expand(),
                ActiveCallOverlay(state: state),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        final keypadControl = find.byIcon(CupertinoIcons.square_grid_3x2);
        await tester.ensureVisible(keypadControl);
        await tester.tap(keypadControl);
        await tester.pump();
        expect(keypadControl.hitTestable(), findsNothing);
        expect(find.text('Record').hitTestable(), findsNothing);
        await tester.pumpAndSettle();
        expect(find.byType(SingleChildScrollView), findsNothing);
        expect(find.text('Earpiece'), findsNothing);
        expect(find.text('10086'), findsOneWidget);
        expect(find.textContaining('Connected'), findsOneWidget);
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          expect(find.text('Recording  00:00'), findsOneWidget);
        }
        expect(
          find.text('On-device audio'),
          defaultTargetPlatform == TargetPlatform.iOS
              ? findsOneWidget
              : findsNothing,
        );
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          for (final entry in {
            'direct_pending': 'Connecting on-device audio',
            'relay_pending': 'Connecting server audio',
            'relay': 'Server-relayed audio',
          }.entries) {
            state.voice.callMediaMode = entry.key;
            state.flash(null);
            await tester.pumpAndSettle();
            expect(find.text(entry.value), findsOneWidget);
            expect(find.text('On-device audio'), findsNothing);
          }
        }
        expect(find.text('Back to call').hitTestable(), findsOneWidget);
        expect(
          find.byIcon(CupertinoIcons.phone_down_fill).hitTestable(),
          findsOneWidget,
        );
        const digits = [
          '1',
          '2',
          '3',
          '4',
          '5',
          '6',
          '7',
          '8',
          '9',
          '*',
          '0',
          '#',
        ];
        for (final digit in digits) {
          final key = find.text(digit);
          expect(
            key.hitTestable(),
            findsOneWidget,
            reason: '$digit is visible',
          );
          final rect = tester.getRect(key);
          expect(rect.top, greaterThanOrEqualTo(0));
          expect(rect.bottom, lessThanOrEqualTo(size.height));
          await tester.tap(key);
        }
        await tester.pump();
        expect(
          requests
              .where((call) => call.method == 'sendDtmf')
              .map((call) => (call.arguments as Map)['digit']),
          digits,
        );
        expect(requests.where((call) => call.method == 'hangup'), isEmpty);
        await tester.tap(find.text('Back to call'));
        await tester.pump();
        expect(find.text('1').hitTestable(), findsNothing);
        await tester.pumpAndSettle();
        expect(find.text('Earpiece'), findsOneWidget);
        expect(find.text('#'), findsNothing);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pump();
        await tester.ensureVisible(keypadControl);
        await tester.tap(keypadControl);
        await tester.pump();
        await tester.pump();
        expect(find.text('Earpiece'), findsNothing);
        await tester.tap(find.byIcon(CupertinoIcons.phone_down_fill));
        await tester.pump();
        expect(requests.where((call) => call.method == 'hangup'), hasLength(1));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        state.dispose();
      },
      variant: TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }
}
