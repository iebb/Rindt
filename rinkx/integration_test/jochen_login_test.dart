import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:rinkx/ui/jochen_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const fixtureUrl = String.fromEnvironment('RINDT_FIXTURE_URL');
const token = 'rindt-simulator-only-pairing-token';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Jochen login restores an empty phone, requests permission, syncs credentials, and shows each SMS once',
    (tester) async {
      await (await SharedPreferences.getInstance()).clear();
      final state = AppState();
      await state.ready;
      final client = http.Client();
      Widget application() => CupertinoApp(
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
              if (state.toast != null) IncomingToast(state: state),
            ],
          ),
        ),
        home: JochenSettingsPage(state: state),
      );
      try {
        await tester.pumpWidget(application());
        await tester.pumpAndSettle();
        final fields = find.byType(CupertinoTextFormFieldRow);
        await tester.enterText(fields.at(0), fixtureUrl);
        await tester.enterText(fields.at(1), token);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(CupertinoButton, 'Sign in with Jochen'),
        );
        // First install presents the real iOS notification permission dialog.
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 120),
        );
        expect(state.current, isNotNull);
        expect(state.current!.deviceId, 'fixture-original-device');
        expect(state.current!.jochenUrl, fixtureUrl);
        expect(state.iosBackend.connected, isTrue);
        expect(
          state.iosBackend.notificationAuthorization,
          isNot('notDetermined'),
        );
        expect(find.text('Connected'), findsWidgets);
        expect(find.byIcon(CupertinoIcons.refresh), findsNothing);
        final headers = {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        };
        final id = 'onboarding-${DateTime.now().microsecondsSinceEpoch}';
        for (var i = 0; i < 2; i++) {
          await client.post(
            Uri.parse('$fixtureUrl/__fixture/event'),
            headers: headers,
            body: jsonEncode({
              'type': 'sms',
              'event_id': id,
              'text': 'Only once',
            }),
          );
          await tester.pump(const Duration(milliseconds: 300));
        }
        expect(state.records.where((m) => m['messageId'] == id).length, 1);
        expect(find.text('Only once'), findsOneWidget);
        state.dismissToast();
        final renewed = state.current!.copyWith(
          httpToken: 'renewed-fixture-token',
          pendingJochenSync: true,
        );
        state.accounts = [renewed];
        state.current = renewed;
        await state.vault.saveAll(state.accounts);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.pumpWidget(application());
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.widgetWithText(CupertinoButton, 'Sync to Jochen'),
        );
        await tester.tap(
          find.widgetWithText(CupertinoButton, 'Sync to Jochen'),
        );
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 30),
        );
        expect(state.current!.pendingJochenSync, isFalse);
        final response = await client.get(
          Uri.parse('$fixtureUrl/api/mobile/bootstrap'),
          headers: headers,
        );
        expect(
          (jsonDecode(response.body)['accounts'] as List).single['http_token'],
          'renewed-fixture-token',
        );
        await state.disconnectJochen();
        expect(state.current, isNull);
        expect(
          (jsonDecode(
                    (await client.get(
                      Uri.parse('$fixtureUrl/api/mobile/bootstrap'),
                      headers: headers,
                    )).body,
                  )['accounts']
                  as List)
              .length,
          1,
        );
      } finally {
        if (state.iosBackend.configured && !state.voice.inCall) {
          await state.disconnectJochen();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        state.dispose();
        client.close();
      }
    },
    skip: fixtureUrl.isEmpty,
  );
}
