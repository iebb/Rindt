import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:rinkx/main.dart';

void main() {
  const voice = MethodChannel('rinkx/voice');
  final requests = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    requests.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(voice, (call) async {
          requests.add(call);
          return switch (call.method) {
            'getBackend' => {'deviceId': 'test-device', 'url': ''},
            'syncSmsAccounts' => {'capacity': 0},
            'configureBackend' => {
              ...Map<String, dynamic>.from(call.arguments as Map),
              'connected': true,
            },
            _ => null,
          };
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(voice, null);
  });

  testWidgets(
    'iOS offers Jochen login before phone login and validates its fields',
    (tester) async {
      await tester.pumpWidget(const RindtApp());
      await tester.pumpAndSettle();
      expect(find.textContaining('Sign in'), findsWidgets);
      await tester.tap(find.text('Sign in with Jochen'));
      await tester.pumpAndSettle();
      expect(find.text('Phone sign-in'), findsNothing);
      expect(find.text('Enable notifications'), findsNothing);
      expect(find.byIcon(CupertinoIcons.refresh), findsNothing);

      final fields = find.byType(CupertinoTextFormFieldRow);
      await tester.enterText(fields.at(0), 'https://jochen.example.com');
      tester.testTextInput.hide();
      await tester.tap(
        find.widgetWithText(CupertinoButton, 'Sign in with Jochen'),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Get device key'), findsOneWidget);
      expect(
        requests.where((call) => call.method == 'prepareBackendPairing'),
        hasLength(1),
      );
      expect(
        requests.where((call) => call.method == 'configureBackend'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
