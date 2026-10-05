import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/call_history_page.dart';
import 'package:rinkx/ui/recordings_page.dart';
import 'package:rinkx/voice/recordings.dart';
import 'package:rinkx/voice/router_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _State extends AppState {
  @override
  Future<void> bootstrap() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> requests;
  late List<Map<String, dynamic>> files;
  const account = SavedAccount(
    mobile: '13800000001',
    countryCode: '86',
    httpToken: 'test',
  );

  Future<void> event(
    Map<String, dynamic> data, {
    String method = 'callState',
  }) async {
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, data)),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    requests = [];
    files = [
      {
        'id': 'old.wav',
        'createdAt': 1700000000000,
        'duration': 12,
        'size': 384044,
        'ready': true,
      },
      {
        'id': 'new.wav',
        'createdAt': 1700000005000,
        'duration': 20,
        'size': 640044,
        'account': account.e164,
        'number': '10086',
        'ready': true,
      },
    ];
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add(call);
      return switch (call.method) {
        'listRecordings' => files,
        'startRecording' => 'new.wav',
        'stopRecording' => 'new.wav',
        'dial' => {'callId': 2, 'state': 'dialing'},
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'recording clock follows native segments, not call duration or responses',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final voice = RouterSession();
      final startedAt = DateTime.now().millisecondsSinceEpoch - 65000;
      await event({
        'callId': 1,
        'callUUID': 'one',
        'state': 'connected',
        'recording': true,
        'recordingPath': 'one.wav',
        'recordingStartedAt': startedAt,
      });
      expect(voice.recordingDuration.inSeconds, 65);
      expect(voice.callDuration.inSeconds, 0);
      await event({
        'callId': 1,
        'callUUID': 'one',
        'state': 'connected',
        'recording': true,
        'recordingPath': 'one.wav',
        'recordingStartedAt': startedAt,
        'speaker': true,
      });
      expect(voice.recordingDuration.inSeconds, 65);
      await event({'callId': 1, 'state': 'connected', 'recording': false});
      expect(voice.recordingDuration, Duration.zero);
      await event({
        'callId': 1,
        'state': 'connected',
        'recording': true,
        'recordingPath': 'two.wav',
        'recordingStartedAt': DateTime.now().millisecondsSinceEpoch - 3000,
      });
      expect(voice.recordingDuration.inSeconds, 3);
      await event({'callId': 1, 'state': 'ended'});
      expect(voice.recordingDuration, Duration.zero);
      await event({'callId': 2, 'callUUID': 'two', 'state': 'connected'});
      expect(voice.recordingDuration, Duration.zero);
      final pending = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (_) => pending.future);
      final start = voice.startRecording();
      await event({
        'callId': 2,
        'state': 'connected',
        'recording': true,
        'recordingPath': 'three.wav',
        'recordingStartedAt': DateTime.now().millisecondsSinceEpoch - 2000,
      });
      // An interruption arrives before the start method result is delivered.
      await event({'callId': 2, 'state': 'connected', 'recording': false});
      pending.complete('three.wav');
      expect(await start, false);
      expect(voice.recordingDuration, Duration.zero);
      await voice.dispose();
    },
  );

  test(
    'late finalization attaches every segment to the correct ended call',
    () async {
      final state = _State();
      await state.ready;
      state.accounts = [account];
      state.current = account;
      await state.vault.saveAll([account]);
      await event({
        'callId': 1,
        'callUUID': 'call-one',
        'accountKey': account.e164,
        'state': 'incoming',
        'number': '10086',
      });
      await event({
        'callId': 1,
        'callUUID': 'call-one',
        'accountKey': account.e164,
        'state': 'connected',
        'recordingIds': ['first.wav'],
        'recording': true,
      });
      await event({
        'callId': 1,
        'state': 'ended',
        'recordingIds': ['first.wav'],
      });
      await event({
        'callId': 2,
        'callUUID': 'call-two',
        'accountKey': account.e164,
        'state': 'incoming',
        'number': '10010',
      });
      await event({
        'id': 'second.wav',
        'callUUID': 'call-one',
        'accountKey': account.e164,
      }, method: 'recordingSaved');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final history = await state.vault.loadCalls(account.e164);
      final first = history.singleWhere(
        (call) => call['callUUID'] == 'call-one',
      );
      final second = history.singleWhere(
        (call) => call['callUUID'] == 'call-two',
      );
      expect(recordingIdsForCall(first), ['first.wav', 'second.wav']);
      expect(first['status'], 'completed');
      expect(recordingIdsForCall(second), isEmpty);
      expect(state.voice.recording, false);
      expect(state.voice.recordingPath, isNull);
      state.dispose();
    },
  );

  test(
    'late start response cannot mark a replacement call as recording',
    () async {
      final voice = RouterSession();
      final pending = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (_) => pending.future);
      await event({'callId': 1, 'state': 'connected', 'callUUID': 'one'});
      final start = voice.startRecording();
      await event({'callId': 1, 'state': 'ended'});
      await event({'callId': 2, 'state': 'connected', 'callUUID': 'two'});
      pending.complete('old.wav');
      expect(await start, false);
      expect(voice.recording, false);
      expect(voice.recordingPath, isNull);
      await voice.dispose();
    },
  );

  test(
    'outgoing method response cannot inherit recordings or UUID from the previous call',
    () async {
      final voice = RouterSession();
      final records = <Map<String, dynamic>>[];
      final subscription = voice.callRecords.listen(records.add);
      await event({
        'callId': 1,
        'state': 'connected',
        'callUUID': 'one',
        'recordingIds': ['first.wav'],
      });
      await event({'callId': 1, 'state': 'ended'});
      await voice.dial('+8613800000001');
      await Future<void>.delayed(Duration.zero);
      expect(recordingIdsForCall(records.last), isEmpty);
      expect(records.last['callUUID'], isNull);
      await event({'callId': 2, 'state': 'connected', 'callUUID': 'two'});
      expect(records.last['callUUID'], 'two');
      await subscription.cancel();
      await voice.dispose();
    },
  );

  test(
    'history updates preserve all recording segments and normalize old sandbox paths',
    () async {
      final state = _State();
      await state.ready;
      await state.vault.saveCall(account.e164, {
        'id': 'one',
        'callUUID': 'stable',
        'recordingPath': '/old/container/recordings/first.wav',
      });
      await state.vault.saveCall(account.e164, {
        'id': 'other',
        'callUUID': 'stable',
        'recordingIds': ['second.wav'],
      });
      await state.vault.saveCall(account.e164, {
        'id': 'one',
        'recordingIds': [],
      });
      final history = await state.vault.loadCalls(account.e164);
      expect(history, hasLength(1));
      expect(
        recordingIdsForCall(history.single),
        containsAll(['first.wav', 'second.wav']),
      );
      state.dispose();
    },
  );

  Future<void> open(WidgetTester tester, _State state, Widget page) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          L10n.delegate,
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: L10n.supportedLocales,
        home: page,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'recordings are reachable with empty call history and support preview and export',
    (tester) async {
      tester.view.physicalSize = const Size(320, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = _State();
      await state.ready;
      await open(
        tester,
        state,
        CallHistoryPage(
          state: state,
          onSelectNumber: (_) =>
              fail('Recording action must not select a phone number'),
        ),
      );
      await tester.tap(find.text('Recordings'));
      await tester.pumpAndSettle();
      expect(find.text('Call recording'), findsOneWidget);
      expect(find.text('10086'), findsOneWidget);
      await tester.tap(find.text('Play').first);
      await tester.pumpAndSettle();
      expect(requests.last.method, 'previewRecording');
      expect(requests.last.arguments, {'id': 'old.wav'});
      await tester.tap(find.text('Export').first);
      await tester.pumpAndSettle();
      expect(requests.last.method, 'shareRecording');
      expect(requests.last.arguments, {'id': 'old.wav'});
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'call-specific recordings exclude other files and disable actions during calls',
    (tester) async {
      final state = _State();
      await state.ready;
      await open(
        tester,
        state,
        RecordingsPage(state: state, recordingIds: {'new.wav'}),
      );
      expect(find.text('Call recording'), findsNothing);
      expect(find.text('10086'), findsOneWidget);
      state.voice
        ..callId = 99
        ..callState = 'connected';
      state.flash(null);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoButton>(
              find.widgetWithText(CupertinoButton, 'Play'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<CupertinoButton>(
              find.widgetWithText(CupertinoButton, 'Export'),
            )
            .onPressed,
        isNull,
      );
      expect(find.text('Play or export after the call ends'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
