import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:rinkx/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SmsState extends AppState {
  @override
  Future<void> bootstrap() async {}
}

const _first = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: '',
  accountId: 'first',
);
const _second = SavedAccount(
  mobile: '13800000002',
  countryCode: '86',
  httpToken: '',
  accountId: 'second',
);

Map<String, dynamic> _message(String id, String sender, int time) => {
  'messageId': id,
  'messageKey': 'stable-$id',
  'userId': sender,
  'text': 'Message $id',
  'sentTime': time,
};

Future<_SmsState> _showInbox(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final state = _SmsState();
  await state.ready;
  state.accounts = [_first, _second];
  state.current = _first;
  await state.vault.saveAll(state.accounts);
  state.records = await state.vault.saveMessages(_first.e164, [
    _message('one', '10086', 1),
    _message('two', '10086', 2),
    _message('three', '10010', 3),
  ]);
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
  addTearDown(state.dispose);
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'deletion survives history import, aliases, relaunch and account removal',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': jsonEncode([_first.toJson(), _second.toJson()]),
        'rinkx.messages.first': jsonEncode([_message('local', '10086', 1)]),
      });
      final vault = Vault();
      await vault.loadAll();
      await vault.saveMessage(_first.e164, {
        ..._message('local', '10086', 1),
        'messageId': 'server',
      });
      await vault.saveMessage(_second.e164, _message('local', '10086', 1));
      expect(await vault.deleteMessages(_first.e164, ['local']), isEmpty);
      // A newly discovered transport ID must also remain deleted on later replay
      // even when that transport omits the stable key in its next event.
      expect(
        await vault.saveMessage(_first.e164, {
          ..._message('local', '10086', 1),
          'messageId': 'new-server-id',
        }),
        isEmpty,
      );
      expect(
        await vault.saveMessage(_first.e164, {
          'messageId': 'new-server-id',
          'text': 'replayed without stable key',
        }),
        isEmpty,
      );
      expect(
        await vault.saveMessage(_first.e164, {'messageId': 'server'}),
        isEmpty,
      );
      await vault.remove(_first.e164);
      await vault.upsert(_first);
      expect(await Vault().loadMessages(_first.e164), isEmpty);
      expect(await vault.loadMessages(_second.e164), hasLength(1));
      final remaining = await vault.saveMessage(
        _first.e164,
        _message('new', '10086', 2),
      );
      expect(remaining.single['messageId'], 'new');
    },
  );

  test(
    'queued delete and incoming delivery preserve an unselected message',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.saveMessage(_first.e164, _message('old', '10086', 1));
      await Future.wait([
        vault.deleteMessages(_first.e164, ['old']),
        vault.saveMessage(_first.e164, _message('new', '10086', 2)),
        vault.saveMessage(_first.e164, _message('old', '10086', 1)),
      ]);
      expect(
        (await vault.loadMessages(_first.e164)).single['messageId'],
        'new',
      );
    },
  );

  testWidgets(
    'left swipe search result deletes only that SMS and keeps the query',
    (tester) async {
      final state = await _showInbox(tester);
      final search = find.byType(CupertinoSearchTextField);
      await tester.enterText(search, 'one');
      await tester.pumpAndSettle();
      await tester.drag(find.text('Message one'), const Offset(-650, 0));
      await tester.pumpAndSettle();
      expect(find.text('Message one'), findsNothing);
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      expect(
        state.records.map((row) => row['messageId']),
        unorderedEquals(['two', 'three']),
      );
      expect(
        tester.widget<CupertinoSearchTextField>(search).controller!.text,
        'one',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'batch selection confirms count and excludes a new SMS in the selected thread',
    (tester) async {
      final state = await _showInbox(tester);
      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Message two'));
      await tester.pumpAndSettle();
      expect(find.text('2 selected'), findsOneWidget);
      state.records = await state.vault.saveMessage(
        _first.e164,
        _message('new', '10086', 4),
      );
      state.flash(null);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Delete 2 messages?'), findsOneWidget);
      expect(state.records, hasLength(4));
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(state.records, hasLength(4));
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Delete'));
      await tester.pumpAndSettle();
      expect(
        state.records.map((row) => row['messageId']),
        unorderedEquals(['new', 'three']),
      );
      expect(find.text('0 selected'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'long press on a message retains Copy and adds single message Delete',
    (tester) async {
      final state = await _showInbox(tester);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.hasStrings' ? {'value': false} : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.tap(find.text('Message two'));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Message one'));
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Message one'), findsNothing);
      expect(find.text('Message two'), findsOneWidget);
      expect(state.records, hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'account switch during confirmation cancels deletion and clears selection',
    (tester) async {
      final state = await _showInbox(tester);
      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select All'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      state.current = _second;
      state.records = await state.vault.saveMessage(
        _second.e164,
        _message('other', '10086', 1),
      );
      state.flash(null);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Delete'));
      await tester.pumpAndSettle();
      expect(state.records.single['messageId'], 'other');
      expect(await state.vault.loadMessages(_first.e164), hasLength(3));
      expect(find.text('0 selected'), findsNothing);
      expect(find.text('Select'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'replayed deleted SMS is acknowledged without displaying another banner',
    (tester) async {
      final state = await _showInbox(tester);
      const channel = MethodChannel('rinkx/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'claimMessagePresentation' ? true : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await state.deleteMessages(_first.e164, ['one']);
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('smsMessage', {
            ..._message('one', '10086', 1),
            'accountKey': _first.e164,
            'messageId': 'server-replay',
            'deliveryId': 'delivery-replay',
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(state.records, hasLength(2));
      expect(state.toast, isNull);
      expect(calls, contains('claimMessagePresentation'));
      expect(calls, contains('acknowledgeMessage'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'Android does not expose the iOS deletion controls',
    (tester) async {
      final state = await _showInbox(tester);
      expect(find.text('Select'), findsNothing);
      expect(find.byType(Dismissible), findsNothing);
      await tester.drag(find.text('Message three'), const Offset(-650, 0));
      await tester.pumpAndSettle();
      expect(state.records, hasLength(3));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.android}),
  );
}
