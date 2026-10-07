import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DialState extends AppState {
  final dialedNumbers = <String>[];

  // This test exercises the dialer states, not startup asset or account I/O.
  @override
  Future<void> bootstrap() async {}

  @override
  Future<bool> dial(String number) async {
    dialedNumbers.add(number);
    return false;
  }
}

void main() {
  for (final size in [const Size(320, 667), const Size(390, 844)]) {
    testWidgets(
      'dialpad retains digits through connection changes at ${size.width} x ${size.height}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SharedPreferences.setMockInitialValues({});
        const channel = MethodChannel('rinkx/voice');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => switch (call.method) {
            'getBackend' => {'deviceId': 'test-device'},
            _ => null,
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final state = _DialState();
        await state.ready;
        const account = SavedAccount(
          mobile: '13800000001',
          countryCode: '86',
          httpToken: 'test-token',
          accountId: 'first',
        );
        state.accounts = [account];
        state.current = account;
        state.voice.status = 'offline';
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
        await tester.tap(find.byIcon(CupertinoIcons.phone));
        await tester.pumpAndSettle();
        final dialIcon = find.byIcon(CupertinoIcons.phone_fill);
        CupertinoButton dialButton() => tester.widget<CupertinoButton>(
          find
              .ancestor(of: dialIcon, matching: find.byType(CupertinoButton))
              .first,
        );
        String number() => tester
            .widget<CupertinoTextField>(find.byType(CupertinoTextField))
            .controller!
            .text;
        Color? dialColor() =>
            (tester
                        .widget<Container>(
                          find
                              .ancestor(
                                of: dialIcon,
                                matching: find.byType(Container),
                              )
                              .first,
                        )
                        .decoration!
                    as BoxDecoration)
                .color;
        final fieldFinder = find.byType(CupertinoTextField);
        final field = tester.widget<CupertinoTextField>(fieldFinder);
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          var clipboard = '+852 1234-5678';
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            return switch (call.method) {
              'Clipboard.getData' => {'text': clipboard},
              'Clipboard.hasStrings' => {'value': clipboard.isNotEmpty},
              _ => null,
            };
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          expect(field.readOnly, isFalse);
          expect(field.keyboardType, TextInputType.none);
          await tester.longPress(fieldFinder);
          await tester.pumpAndSettle();
          expect(find.text('Paste'), findsOneWidget);
          await tester.tap(find.text('Paste'));
          await tester.pumpAndSettle();
          expect(number(), '+852 1234-5678');
          expect(state.dialedNumbers, isEmpty);
          expect(dialButton().onPressed, isNull);
          await tester.tap(find.text('9'));
          await tester.pump();
          expect(number(), '+852 1234-56789');
          await tester.tap(find.byIcon(CupertinoIcons.delete_left));
          await tester.pump();
          expect(number(), '+852 1234-5678');

          // Pasting replaces the selection, not the entire phone number.
          clipboard = '9876';
          final editable = tester.state<EditableTextState>(
            find.byType(EditableText),
          );
          editable.widget.focusNode.requestFocus();
          await tester.pump();
          field.controller!.selection = const TextSelection(
            baseOffset: 5,
            extentOffset: 9,
          );
          await tester.pumpAndSettle();
          expect(editable.showToolbar(), isTrue);
          await tester.pumpAndSettle();
          // On compact screens, Cupertino places Paste on the next menu page.
          if (find.text('Paste').evaluate().isEmpty) {
            await tester.tap(
              find.byWidgetPredicate(
                (widget) =>
                    widget is CustomPaint &&
                    widget.painter.runtimeType.toString() ==
                        '_RightCupertinoChevronPainter',
              ),
            );
            await tester.pumpAndSettle();
          }
          await tester.tap(find.text('Paste'));
          await tester.pumpAndSettle();
          expect(number(), '+852 9876-5678');
          field.controller!.clear();
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
        } else {
          expect(field.readOnly, isTrue);
        }
        expect(find.textContaining('Voice disconnected'), findsOneWidget);
        expect(dialButton().onPressed, isNull);
        expect(dialColor(), CupertinoColors.systemGrey3);
        await tester.tap(find.text('1'));
        await tester.tap(find.text('0'));
        await tester.tap(find.text('8'));
        await tester.pump();
        expect(number(), '108');
        await tester.tap(dialIcon);
        expect(state.dialedNumbers, isEmpty);

        Future<void> router(String value, {String detail = ''}) async {
          state.voice.loggedIn = value == 'online';
          state.voice.status = value;
          state.voice.updateAccountStatus('first', value, detail: detail);
          await tester.pumpAndSettle();
        }

        await router('connecting');
        expect(find.textContaining('connecting…'), findsOneWidget);
        expect(find.text('Retry'), findsNothing);
        expect(dialButton().onPressed, isNull);
        await tester.tap(find.text('6'));
        await tester.pump();
        expect(number(), '1086');

        await router('offline', detail: 'Connection lost');
        expect(find.textContaining('connection failed'), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);
        expect(dialButton().onPressed, isNull);
        await tester.tap(find.byIcon(CupertinoIcons.delete_left));
        await tester.pump();
        expect(number(), '108');

        await router('online');
        expect(find.textContaining('Calls available'), findsOneWidget);
        expect(dialButton().onPressed, isNotNull);
        expect(dialColor(), CupertinoColors.activeGreen);
        await tester.tap(find.byIcon(CupertinoIcons.chat_bubble_2));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(CupertinoIcons.phone));
        await tester.pumpAndSettle();
        expect(number(), '108');
        await tester.tap(dialIcon);
        expect(state.dialedNumbers, ['108']);
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          final paired = account.copyWith(
            jochenUrl: 'https://jochen.example',
            sipPasswordEnc: 'synthetic-encrypted-sip',
          );
          state.accounts = [paired];
          state.current = paired;
          state.iosBackend.updateStatus({
            'url': paired.jochenUrl,
            'connected': true,
          });
          await router('failed');
          expect(find.textContaining('Retrying automatically'), findsOneWidget);
          expect(find.text('Retry'), findsNothing);
          state.iosBackend.updateStatus({
            'url': paired.jochenUrl,
            'connected': false,
            'connectionState': 'failed',
          });
          state.flash(null);
          await tester.pumpAndSettle();
          expect(find.textContaining('Retrying automatically'), findsNothing);
          expect(find.text('Retry connection'), findsOneWidget);
          expect(find.textContaining('Jochen disconnected'), findsOneWidget);
          expect(find.text('Prepare calls'), findsOneWidget);
          expect(find.text('Take over locally'), findsNothing);
          expect(dialButton().onPressed, isNotNull);
          state.voice.updateAccountStatus('first', 'online', owner: 'local');
          state.iosBackend.updateStatus({
            'url': paired.jochenUrl,
            'connected': false,
            'localAccounts': [paired.e164],
          });
          state.flash(null);
          await tester.pumpAndSettle();
          expect(
            find.textContaining('Local reception enabled'),
            findsOneWidget,
          );
          expect(find.text('Restore server reception'), findsNothing);
          expect(find.text('Retry connection'), findsOneWidget);
          expect(find.text('Take over locally'), findsNothing);
          expect(find.text('Prepare calls'), findsOneWidget);
          state.voice.updateAccountStatus('first', 'paused', owner: 'server');
          state.iosBackend.updateStatus({
            'url': paired.jochenUrl,
            'connected': true,
            'restorableAccounts': [paired.e164],
            'returningAccounts': [paired.e164],
          });
          state.flash(null);
          await tester.pumpAndSettle();
          expect(find.text('Restore server reception'), findsOneWidget);
          expect(find.text('Server reception paused'), findsOneWidget);
          expect(find.text('Retry connection'), findsNothing);
          expect(number(), '108');
        }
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
