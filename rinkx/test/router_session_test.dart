import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/router_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> event(Map<String, dynamic> value) async {
    final done = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('callState', value),
      ),
      (_) => done.complete(),
    );
    await done.future;
  }

  test(
    'incoming calls retain the receiving account, not the selected account',
    () async {
      final voice = RouterSession();
      final records = <Map<String, dynamic>>[];
      final subscription = voice.callRecords.listen(records.add);
      await event({
        'callId': 12,
        'state': 'incoming',
        'number': '10086',
        'accountKey': 'second-account',
      });
      await event({'callId': 12, 'state': 'connected'});
      expect(voice.callAccountKey, 'second-account');
      await event({'callId': 12, 'state': 'ended'});
      await Future<void>.delayed(Duration.zero);
      expect(records.last['accountKey'], 'second-account');
      expect(records.last['direction'], 'incoming');
      expect(records.last['status'], 'completed');
      expect(voice.inCall, isFalse);
      await subscription.cancel();
      await voice.dispose();
    },
  );

  test(
    'a late dial reply cannot revive a call already ended by CallKit',
    () async {
      final voice = RouterSession();
      final response = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(channel, (_) => response.future);
      final dial = voice.dial('10086');
      await event({
        'callId': 13,
        'state': 'dialing',
        'number': '10086',
        'accountKey': 'account',
      });
      await event({'callId': 13, 'state': 'ended'});
      response.complete({'callId': 13, 'state': 'dialing'});
      expect(await dial, isFalse);
      expect(voice.callState, 'ended');
      expect(voice.inCall, isFalse);
      messenger.setMockMethodCallHandler(channel, null);
      await voice.dispose();
    },
  );
}
