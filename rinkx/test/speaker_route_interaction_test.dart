import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/router_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> requests;
  late List<Completer<bool>> replies;

  Future<void> event(Map<String, dynamic> value) async {
    final delivered = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('callState', value),
      ),
      (_) => delivered.complete(),
    );
    await delivered.future;
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    requests = [];
    replies = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'setSpeaker') return null;
      requests.add(call);
      final response = Completer<bool>();
      replies.add(response);
      return response.future;
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'iOS speaker selection is serialized and follows native route updates',
    () async {
      final voice = RouterSession();
      await event({
        'callId': 1,
        'callUUID': 'first',
        'state': 'connected',
        'speaker': false,
      });
      final pending = voice.setSpeaker(true);
      await Future<void>.delayed(Duration.zero);
      expect(voice.speakerChanging, true);
      expect(voice.speakerTarget, true);
      expect(voice.speaker, false);
      await voice.setSpeaker(false);
      expect(requests, hasLength(1));
      await event({
        'callId': 1,
        'callUUID': 'first',
        'state': 'connected',
        'speaker': true,
      });
      expect(voice.speaker, true);
      expect(voice.speakerChanging, true);
      replies.single.complete(false);
      await pending;
      expect(
        voice.speaker,
        true,
        reason: 'A stale method reply must not replace the newer route event',
      );
      expect(voice.speakerChanging, false);
      expect(voice.speakerTarget, isNull);
      await voice.dispose();
    },
  );

  test(
    'old speaker failure cannot alter the next call or its pending selection',
    () async {
      final voice = RouterSession();
      await event({
        'callId': 1,
        'callUUID': 'first',
        'state': 'connected',
        'speaker': false,
      });
      final oldRequest = voice.setSpeaker(true);
      await Future<void>.delayed(Duration.zero);
      await event({'callId': 1, 'callUUID': 'first', 'state': 'ended'});
      expect(voice.speakerChanging, false);
      expect(voice.speakerTarget, isNull);
      await event({
        'callId': 2,
        'callUUID': 'second',
        'state': 'connected',
        'speaker': false,
      });
      final newRequest = voice.setSpeaker(true);
      await Future<void>.delayed(Duration.zero);
      expect(requests, hasLength(2));
      replies.first.completeError(
        PlatformException(code: 'speaker_failed', message: 'old call'),
      );
      await oldRequest;
      expect(voice.lastError, isNull);
      expect(voice.speakerChanging, true);
      expect(voice.speakerTarget, true);
      expect(voice.speaker, false);
      replies.last.complete(true);
      await newRequest;
      expect(voice.callId, 2);
      expect(voice.callState, 'connected');
      expect(voice.speaker, true);
      expect(voice.speakerChanging, false);
      await voice.dispose();
    },
  );

  test(
    'speaker override failure clears progress and preserves the current route',
    () async {
      final voice = RouterSession();
      await event({
        'callId': 1,
        'callUUID': 'first',
        'state': 'connected',
        'speaker': true,
      });
      final pending = voice.setSpeaker(false);
      await Future<void>.delayed(Duration.zero);
      replies.single.completeError(
        PlatformException(code: 'speaker_failed', message: 'Try again'),
      );
      await pending;
      expect(voice.speaker, true);
      expect(voice.callState, 'connected');
      expect(voice.speakerChanging, false);
      expect(voice.speakerTarget, isNull);
      expect(voice.lastError, 'Try again');
      await voice.dispose();
    },
  );
}
