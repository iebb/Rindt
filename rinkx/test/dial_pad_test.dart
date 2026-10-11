import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _State extends AppState {
  @override
  Future<void> bootstrap() async {}
}

void main() {
  testWidgets(
    '连续点不同数字不会漏字，长号码始终显示光标',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final tones = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('rinkx/voice');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'playDialTone') {
          tones.add(call.arguments['digit'] as String);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final state = _State();
      await state.ready;
      addTearDown(state.dispose);
      await tester.pumpWidget(
        CupertinoApp(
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
      await tester.tap(find.byIcon(CupertinoIcons.phone));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<CupertinoTextField>(find.byType(CupertinoTextField))
          .controller!;
      const digits = '123456789012345678901234567890';
      for (final digit in digits.split('')) {
        final circle = find
            .ancestor(
              of: find.text(digit),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Container &&
                    widget.decoration is BoxDecoration &&
                    (widget.decoration as BoxDecoration).shape ==
                        BoxShape.circle,
              ),
            )
            .first;
        final rect = tester.getRect(circle);
        await tester.tapAt(Offset(rect.right + 4, rect.center.dy));
        await tester.pump(const Duration(milliseconds: 15));
      }
      await tester.pumpAndSettle();
      expect(controller.text, digits);
      expect(tones.join(), digits);
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editor.widget.focusNode.hasFocus, isTrue);
      final caret = editor.renderEditable.getLocalRectForCaret(
        controller.selection.extent,
      );
      expect(
        caret.right,
        lessThanOrEqualTo(editor.renderEditable.size.width + 1),
      );
      expect(caret.left, greaterThanOrEqualTo(0));
      controller.selection = const TextSelection.collapsed(offset: 3);
      await tester.pump();
      await tester.tap(find.text('5'));
      await tester.pumpAndSettle();
      expect(controller.text, '1235${digits.substring(3)}');
      expect(controller.selection.baseOffset, 4);
      await tester.longPress(find.byIcon(CupertinoIcons.delete_left));
      await tester.pumpAndSettle();
      expect(controller.text, isEmpty);
      await tester.longPress(find.text('0'));
      await tester.pumpAndSettle();
      expect(controller.text, '+');
      expect(tones.last, '0');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.android}),
  );
}
