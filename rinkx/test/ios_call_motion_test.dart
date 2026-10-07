import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/ui/call_page.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:rinkx/ui/motion.dart';

class _State extends AppState {
  @override
  Future<void> bootstrap() async {}
}

void main() {
  testWidgets(
    'call transitions preserve CallKit ownership and disable outgoing controls',
    (tester) async {
      const channel = MethodChannel('rinkx/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      final requests = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        requests.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final state = _State();
      await state.ready;
      var underneathTaps = 0;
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
              Center(
                child: CupertinoButton(
                  onPressed: () => underneathTaps++,
                  child: const Text('Home'),
                ),
              ),
              ActiveCallOverlay(state: state),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      state.voice
        ..callId = 1
        ..callState = 'incoming'
        ..callNumber = '10086'
        ..systemIncomingPresentation = true;
      state.flash(null);
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(requests, isNot(contains('acknowledgeCallPresentation')));

      // A failed/unavailable system presentation can still show the fallback.
      state.voice.systemIncomingPresentation = false;
      state.flash(null);
      await tester.pump();
      final transition = find
          .ancestor(
            of: find.byType(CallPage),
            matching: find.byType(FadeTransition),
          )
          .first;
      expect(tester.widget<FadeTransition>(transition).opacity.value, 0);
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester.widget<FadeTransition>(transition).opacity.value,
        inExclusiveRange(0, 1),
      );
      await tester.pumpAndSettle();
      expect(find.text('Answer').hitTestable(), findsOneWidget);
      final avatar = tester.widget<Image>(find.byType(Image).first);
      expect(avatar.image, isA<AssetImage>());
      expect(
        (avatar.image as AssetImage).assetName,
        'assets/images/default_call_avatar.png',
      );

      // Answering transitions must not leave the former Answer button active.
      state.voice.callState = 'connected';
      state.flash(null);
      await tester.pump();
      expect(find.text('Answer').hitTestable(), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('End call').hitTestable(), findsOneWidget);
      expect(find.text('Answer'), findsNothing);
      state.voice
        ..callState = 'ended'
        ..callId = null;
      state.flash(null);
      await tester.pump();
      expect(find.text('End call').hitTestable(), findsNothing);
      await tester.tap(find.text('Home'));
      expect(underneathTaps, 1);

      // A new call during the exit transition has only its own live controls.
      state.voice
        ..callId = 2
        ..callState = 'incoming'
        ..callNumber = '10010';
      state.flash(null);
      await tester.pump();
      expect(find.text('Answer').hitTestable(), findsOneWidget);
      expect(find.text('End call').hitTestable(), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('10086'), findsNothing);
      expect(find.text('10010'), findsOneWidget);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pump();
      state.voice
        ..callState = 'ended'
        ..callId = null;
      state.flash(null);
      await tester.pump();
      expect(find.byType(CallPage), findsNothing);
      expect(find.byType(IosContentTransition), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      state.dispose();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
