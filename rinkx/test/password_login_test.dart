import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/ui/login_page.dart';

class _PasswordState extends AppState {
  final submitted = <(String, String, String)>[];
  final response = Completer<bool>();

  @override
  Future<void> bootstrap() async {}

  @override
  Future<bool> loginPassword(String country, String mobile, String password) {
    submitted.add((country, mobile, password));
    busy = true;
    notifyListeners();
    return response.future.whenComplete(() {
      busy = false;
      notifyListeners();
    });
  }
}

void main() {
  testWidgets(
    'password keyboard submits once and keeps the same field validation',
    (tester) async {
      const channel = MethodChannel('rinkx/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final state = _PasswordState();
      await state.ready;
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
          home: LoginPage(state: state),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Welcome to Rindt'), findsOneWidget);
      await tester.tap(find.text('Use password'));
      await tester.pumpAndSettle();
      final fields = find.byType(CupertinoTextField);
      await tester.enterText(fields.at(1), 'test-password');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(state.submitted, isEmpty);
      expect(state.notice, 'Enter an 11-digit mobile number');
      await tester.enterText(fields.at(0), '13800000001');
      await tester.enterText(fields.at(1), 'test-password');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(state.submitted, [('86', '13800000001', 'test-password')]);
      await tester.tap(fields.at(1));
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(state.submitted, hasLength(1));
      state.response.complete(false);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}
