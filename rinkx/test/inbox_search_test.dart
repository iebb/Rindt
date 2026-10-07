import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/home_page.dart';

class _InboxState extends AppState {
  @override
  Future<void> bootstrap() async {}
}

const first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: '',
  accountId: 'first',
);
const second = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: '',
  accountId: 'second',
);

Widget _inbox(_InboxState state) => CupertinoApp(
  locale: const Locale('en'),
  localizationsDelegates: const [
    L10n.delegate,
    GlobalCupertinoLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalMaterialLocalizations.delegate,
  ],
  supportedLocales: L10n.supportedLocales,
  home: HomePage(state: state),
);

void main() {
  testWidgets(
    'search finds older contents, opens the match, and copies selected text',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        if (call.method == 'Clipboard.hasStrings') return {'value': false};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final state = _InboxState();
      await state.ready;
      state.accounts = [first, second];
      state.current = first;
      const foundText = 'Your Needle verification code is 246810';
      state.records = [
        for (var i = 39; i >= 0; i--)
          {
            'messageId': 'message-$i',
            'userId': '+86 10086',
            'displayName': 'Service Center',
            'text': i == 18 ? foundText : 'Message $i without the search term',
            'sentTime': i + 1,
          },
      ];
      await tester.pumpWidget(_inbox(state));
      await tester.pumpAndSettle();
      expect(find.text('Message 39 without the search term'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Image &&
              widget.image is AssetImage &&
              (widget.image as AssetImage).assetName ==
                  'assets/images/default_call_avatar.png',
        ),
        defaultTargetPlatform == TargetPlatform.iOS
            ? findsOneWidget
            : findsNothing,
      );
      final search = find.byType(CupertinoSearchTextField);
      await tester.enterText(search, 'needle');
      await tester.pumpAndSettle();
      expect(find.text(foundText), findsOneWidget);
      expect(find.text('Message 39 without the search term'), findsNothing);
      tester.testTextInput.hide();
      await tester.tap(find.text(foundText));
      await tester.pumpAndSettle();
      expect(find.byType(SelectableText), findsWidgets);
      expect(find.text(foundText).hitTestable(), findsOneWidget);
      // Search opened in the middle of a long thread, rather than at its oldest message.
      expect(
        find.text('Message 0 without the search term').hitTestable(),
        findsNothing,
      );
      await tester.longPress(find.text(foundText));
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, isNotNull);
      expect(copied, isNotEmpty);
      expect(foundText, contains(copied));
      final threadScroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      threadScroll.position.jumpTo(-100);
      await tester.pumpAndSettle();
      expect(
        find.text('Message 17 without the search term').hitTestable(),
        findsOneWidget,
      );
      threadScroll.position.jumpTo(0);
      await tester.pumpAndSettle();
      final matchedTop = tester.getTopLeft(find.text(foundText)).dy;
      state.records = [
        {
          'messageId': 'message-40',
          'userId': '+86 10086',
          'text': 'A later SMS',
          'sentTime': 41,
        },
        ...state.records,
      ];
      state.flash(null);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text(foundText)).dy, matchedTop);
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(
        tester.widget<CupertinoSearchTextField>(search).controller!.text,
        'needle',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      state.dispose();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets(
    'search covers sender and formatted numbers, updates live, and clears on account switch',
    (tester) async {
      tester.view.physicalSize = const Size(320, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = _InboxState();
      await state.ready;
      state.accounts = [first, second];
      state.current = first;
      state.records = [
        {
          'messageId': 'one',
          'userId': '+86 10086',
          'displayName': 'Service Center',
          'text': 'First inbox message',
          'sentTime': 1,
        },
      ];
      await tester.pumpWidget(_inbox(state));
      await tester.pumpAndSettle();
      final search = find.byType(CupertinoSearchTextField);
      await tester.enterText(search, 'SERVICE');
      await tester.pumpAndSettle();
      expect(find.text('First inbox message'), findsOneWidget);
      await tester.enterText(search, '100-86');
      await tester.pumpAndSettle();
      expect(find.text('First inbox message'), findsOneWidget);
      await tester.enterText(search, 'new arrival');
      await tester.pumpAndSettle();
      expect(find.text('No results'), findsOneWidget);
      state.records = [
        {
          'messageId': 'live',
          'userId': '10010',
          'text': 'New arrival received now',
          'sentTime': 2,
        },
        ...state.records,
      ];
      state.flash(null);
      await tester.pumpAndSettle();
      expect(find.text('New arrival received now'), findsOneWidget);
      state.current = second;
      state.records = [
        {
          'messageId': 'other',
          'userId': '12345',
          'text': 'Second inbox message',
          'sentTime': 3,
        },
      ];
      state.flash(null);
      await tester.pumpAndSettle();
      expect(
        tester.widget<CupertinoSearchTextField>(search).controller!.text,
        isEmpty,
      );
      expect(find.text('Second inbox message'), findsOneWidget);
      expect(find.text('First inbox message'), findsNothing);
      expect(find.text('New arrival received now'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      state.dispose();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
