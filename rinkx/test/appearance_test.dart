import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/app_theme.dart';
import 'package:rinkx/main.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AppearanceState extends AppState {
  @override
  Future<void> bootstrap() async {
    themeMode = await vault.loadThemeMode();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const account = SavedAccount(
    mobile: '13800000001',
    countryCode: '86',
    httpToken: 'test-token',
    accountId: 'appearance-test',
  );

  test('appearance persists independently of saved accounts', () async {
    SharedPreferences.setMockInitialValues({});
    final vault = Vault();
    expect(await vault.loadThemeMode(), AppThemeMode.system);
    await vault.upsert(account);
    for (final mode in AppThemeMode.values) {
      await vault.saveThemeMode(mode);
      expect(await Vault().loadThemeMode(), mode);
      expect((await vault.active())!.toJson(), account.toJson());
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('rinkx.theme_mode', 'unknown');
    expect(await vault.loadThemeMode(), AppThemeMode.system);
  });

  testWidgets(
    'appearance follows system or saved choice without resetting the dialer',
    (tester) async {
      SharedPreferences.setMockInitialValues({'rinkx.theme_mode': 'dark'});
      const channel = MethodChannel('rinkx/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final state = _AppearanceState();
      await state.ready;
      state.accounts = [account];
      state.current = account;
      await tester.pumpWidget(RindtApp(state: state));
      await tester.pumpAndSettle();
      BuildContext appContext() => tester.element(find.byType(HomePage));
      expect(CupertinoTheme.brightnessOf(appContext()), Brightness.dark);
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      for (final digit in ['1', '0', '8', '6']) {
        await tester.tap(find.text(digit));
      }
      await tester.pump();
      await tester.tap(find.byIcon(CupertinoIcons.person_2));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Appearance'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      final nativeBefore = List<String>.of(calls);
      await tester.tap(find.text('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CupertinoActionSheetAction, 'Light mode'),
      );
      await tester.pumpAndSettle();
      expect(CupertinoTheme.brightnessOf(appContext()), Brightness.light);
      expect(await Vault().loadThemeMode(), AppThemeMode.light);
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      final field = tester.widget<CupertinoTextField>(
        find.byType(CupertinoTextField),
      );
      expect(field.controller!.text, '1086');
      expect(state.current, same(account));
      expect(
        calls,
        nativeBefore,
        reason: 'Appearance must not reconnect accounts',
      );

      await state.setThemeMode(AppThemeMode.system);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(CupertinoTheme.brightnessOf(appContext()), Brightness.dark);
      final digit = tester.widget<Text>(find.text('1'));
      expect(digit.style!.color!.computeLuminance(), greaterThan(0.8));
      expect(
        CupertinoTheme.of(
          appContext(),
        ).scaffoldBackgroundColor.computeLuminance(),
        lessThan(0.1),
      );
      state.voice
        ..callId = 7
        ..callState = 'connected'
        ..callNumber = '10086';
      state.flash(null);
      await tester.pump();
      expect(find.byType(ActiveCallOverlay), findsOneWidget);
      await state.setThemeMode(AppThemeMode.light);
      await tester.pump();
      expect(find.byType(ActiveCallOverlay), findsOneWidget);
      expect(state.voice.callId, 7);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
