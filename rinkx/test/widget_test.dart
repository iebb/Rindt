import 'package:flutter/foundation.dart';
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
    'iOS starts without accounts and can configure Jochen before sign-in',
    (tester) async {
      await tester.pumpWidget(const RindtApp());
      await tester.pumpAndSettle();
      expect(find.textContaining('Sign in'), findsWidgets);
      await tester.tap(find.text('Jochen server'));
      await tester.pumpAndSettle();
      expect(find.text('Direct connection'), findsOneWidget);

      final fields = find.byType(CupertinoTextFormFieldRow);
      await tester.enterText(fields.at(0), 'https://jochen.example.com');
      await tester.enterText(fields.at(1), 'test-device-access-token');
      tester.testTextInput.hide();
      await tester.scrollUntilVisible(
        find.text('Save and connect'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Save and connect'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final configured = requests.lastWhere(
        (call) => call.method == 'configureBackend',
      );
      expect(configured.arguments['accounts'], isEmpty);
      expect(configured.arguments['url'], 'https://jochen.example.com');
      expect(configured.arguments['deviceId'], 'test-device');
      expect(find.text('Connected to Jochen'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
