import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/main.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:rinkx/ui/login_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'fixture-first',
  accountId: 'first',
);
const _second = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: 'fixture-second',
  accountId: 'second',
);

class _NavigationState extends AppState {
  @override
  Future<void> bootstrap() async {}

  void finishLogin(SavedAccount account) {
    accounts = [
      for (final saved in accounts)
        if (saved.e164 != account.e164) saved,
      account,
    ];
    current = account;
    addingAccount = false;
    loginMobile = null;
    notifyListeners();
  }

  void setBusy(bool value) {
    busy = value;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const voice = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(voice, (call) async {
      return switch (call.method) {
        'appVersion' => {'version': '1.0.0', 'build': '1'},
        'getBackend' => {'deviceId': 'fixture-device', 'url': ''},
        _ => null,
      };
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(voice, null));

  Future<_NavigationState> mount(
    WidgetTester tester, {
    bool signedIn = true,
  }) async {
    final state = _NavigationState();
    await state.ready;
    if (signedIn) {
      state.accounts = [_first];
      state.current = _first;
    }
    await tester.pumpWidget(RindtApp(state: state));
    await tester.pumpAndSettle();
    return state;
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  int tab(WidgetTester tester) =>
      tester.widget<CupertinoTabBar>(find.byType(CupertinoTabBar)).currentIndex;

  String number(WidgetTester tester) => tester
      .widget<CupertinoTextField>(find.byType(CupertinoTextField))
      .controller!
      .text;

  Future<void> dialDraft(WidgetTester tester, String value) async {
    for (final digit in value.split('')) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    expect(number(tester), value);
  }

  testWidgets(
    'repeated add cancel and relogin preserve the existing home tab and dial draft',
    (tester) async {
      final state = await mount(tester);
      final home = tester.state(find.byType(HomePage));
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      await dialDraft(tester, '1086123');
      await tester.tap(find.byIcon(CupertinoIcons.person_2));
      await tester.pumpAndSettle();
      expect(tab(tester), 2);
      for (var attempt = 0; attempt < 3; attempt++) {
        if (attempt == 1) {
          state.beginRelogin(_first);
        } else {
          state.beginAddAccount();
        }
        await tester.pumpAndSettle();
        expect(find.byType(LoginPage), findsOneWidget);
        expect(
          tester.state(find.byType(HomePage, skipOffstage: false)),
          same(home),
        );
        final route = ModalRoute.of(tester.element(find.byType(LoginPage)))!;
        expect((route as PageRoute).fullscreenDialog, isTrue);
        await tester.tap(find.byIcon(CupertinoIcons.back));
        await tester.pumpAndSettle();
        expect(state.addingAccount, isFalse);
        expect(find.byType(LoginPage), findsNothing);
        expect(tester.state(find.byType(HomePage)), same(home));
        expect(tab(tester), 2);
      }
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      expect(number(tester), '1086123');
      await unmount(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'successful add and relogin return to the same home even while completion is busy',
    (tester) async {
      final state = await mount(tester);
      final home = tester.state(find.byType(HomePage));
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      await dialDraft(tester, '60001234');
      state.beginAddAccount();
      await tester.pumpAndSettle();
      state.setBusy(true);
      await tester.pump();
      state.finishLogin(_second);
      await tester.pumpAndSettle();
      expect(find.byType(LoginPage), findsNothing);
      expect(tester.state(find.byType(HomePage)), same(home));
      expect(tab(tester), 1);
      expect(number(tester), '60001234');
      expect(state.current, same(_second));
      state.setBusy(false);
      state.beginRelogin(_second);
      await tester.pumpAndSettle();
      state.finishLogin(_second.copyWith(httpToken: 'renewed-fixture'));
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(HomePage)), same(home));
      expect(number(tester), '60001234');
      await unmount(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'pending account operation blocks both cancel and route back navigation',
    (tester) async {
      final state = await mount(tester);
      state.beginAddAccount();
      await tester.pumpAndSettle();
      state.setBusy(true);
      await tester.pump();
      final navigator = Navigator.of(tester.element(find.byType(LoginPage)));
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await navigator.maybePop();
      await tester.pump(const Duration(milliseconds: 500));
      expect(state.addingAccount, isTrue);
      expect(find.byType(LoginPage), findsOneWidget);
      state.setBusy(false);
      await tester.pump();
      await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(state.addingAccount, isFalse);
      expect(find.byType(LoginPage), findsNothing);
      expect(find.byType(HomePage), findsOneWidget);
      await unmount(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'reduced motion removes account route transitions without resetting home',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final state = await mount(tester);
      final home = tester.state(find.byType(HomePage));
      state.beginAddAccount();
      await tester.pumpAndSettle();
      final route = ModalRoute.of(tester.element(find.byType(LoginPage)))!;
      expect(route.transitionDuration, Duration.zero);
      expect(route.reverseTransitionDuration, Duration.zero);
      state.cancelAddAccount();
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(HomePage)), same(home));
      await unmount(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'initial login cannot reveal an empty home and opens home after signing in',
    (tester) async {
      final state = await mount(tester, signedIn: false);
      expect(find.byType(HomePage, skipOffstage: false), findsNothing);
      final navigator = Navigator.of(tester.element(find.byType(LoginPage)));
      await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(find.byType(LoginPage), findsOneWidget);
      state.finishLogin(_first);
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsOneWidget);
      expect(find.byType(LoginPage), findsNothing);
      expect(find.byType(ActiveCallOverlay), findsOneWidget);
      await unmount(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
