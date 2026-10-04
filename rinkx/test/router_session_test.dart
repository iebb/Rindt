import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/router_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> event(
    Map<String, dynamic> value, {
    String method = 'callState',
  }) async {
    final done = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, value)),
      (_) => done.complete(),
    );
    await done.future;
  }

  setUp(() {
    rootBundle.clear();
    messenger.setMockMessageHandler(
      'flutter/assets',
      (_) async => ByteData.sublistView(
        Uint8List.fromList(
          utf8.encode(
            '-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----',
          ),
        ),
      ),
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMessageHandler('flutter/assets', null);
    rootBundle.clear();
  });

  test(
    'call errors accept Android and iOS fields without showing raw details',
    () async {
      final voice = RouterSession();
      for (final field in ['error', 'description']) {
        await event({
          'callId': 20,
          'state': 'incoming',
          'accountKey': 'account',
        });
        await event({'callId': 20, 'state': 'ended', field: 'Connection lost'});
        expect(voice.lastError, 'Connection lost');
      }
      await event({'callId': 21, 'state': 'incoming', 'accountKey': 'account'});
      await event({
        'callId': 21,
        'state': 'ended',
        'error': '',
        'details': '{"reason":1000}',
      });
      expect(voice.lastError, isNull);
      await voice.dispose();
    },
  );

  test(
    'an old login cannot overwrite a new session for the same account',
    () async {
      final voice = RouterSession();
      final oldReply = Completer<Map<String, dynamic>>();
      final oldStarted = Completer<void>();
      var loginCount = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'login') return null;
        if (++loginCount == 1) {
          oldStarted.complete();
          return oldReply.future;
        }
        return {'loggedIn': true, 'status': 'online'};
      });
      Future<bool> login() => voice.login(
        e164: '+8613800000001',
        csbToken: 'synthetic',
        sipPwd: 'synthetic',
        accountKey: 'account',
      );
      final old = login();
      await oldStarted.future;
      await voice.logout();
      expect(await login(), isTrue);
      oldReply.complete({'loggedIn': false, 'status': 'failed'});
      expect(await old, isFalse);
      expect(voice.loggedIn, isTrue);
      expect(voice.accountStatuses['account']!.state, 'online');
      await voice.dispose();
    },
  );

  test('connection updates retain independent authentication state', () async {
    final voice = RouterSession();
    await event({
      'accountKey': 'one',
      'state': 'online',
      'authExpired': true,
    }, method: 'accountStatus');
    expect(voice.accountStatuses['one']!.online, isTrue);
    expect(voice.accountStatuses['one']!.authExpired, isTrue);
    await event({
      'accountKey': 'one',
      'state': 'reconnecting',
      'errorCode': 'connection_failed',
    }, method: 'accountStatus');
    expect(voice.accountStatuses['one']!.connecting, isTrue);
    expect(voice.accountStatuses['one']!.authExpired, isTrue);
    await event({
      'accountKey': 'one',
      'state': 'online',
    }, method: 'accountStatus');
    expect(voice.accountStatuses['one']!.authExpired, isTrue);
    await event({
      'accountKey': 'one',
      'state': 'online',
      'authExpired': false,
    }, method: 'accountStatus');
    expect(voice.accountStatuses['one']!.authExpired, isFalse);
    await voice.dispose();
  });

  test(
    'native media path updates remain separate from CallKit presentation',
    () async {
      final voice = RouterSession();
      for (final mode in [
        'local',
        'direct_pending',
        'direct_mobile',
        'relay_pending',
        'relay',
      ]) {
        await event({
          'callId': 27,
          'state': 'connected',
          'mediaMode': mode,
          'systemIncomingPresentation': true,
        });
        expect(voice.callMediaMode, mode);
        expect(voice.showInAppCall, isTrue);
      }
      await event({'callId': 27, 'state': 'connected'});
      expect(
        voice.callMediaMode,
        isEmpty,
        reason: 'Android sends no media mode',
      );
      await voice.dispose();
    },
  );

  test('login waiting states do not become connection failures', () async {
    final voice = RouterSession();
    for (final state in [
      'offline',
      'connecting',
      'registering',
      'reconnecting',
    ]) {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => {'loggedIn': false, 'status': state},
      );
      expect(
        await voice.login(
          e164: '+8613800000001',
          csbToken: '',
          sipPwd: '',
          accountKey: 'account',
        ),
        isFalse,
      );
      final status = voice.accountStatuses['account']!;
      expect(status.state, state);
      expect(status.detail, isEmpty);
      expect(status.failed, isFalse);
      expect(voice.lastError, isNull);
    }
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'loggedIn': false,
        'status': 'offline',
        'detail': 'Connection lost',
      },
    );
    await voice.login(
      e164: '+8613800000001',
      csbToken: '',
      sipPwd: '',
      accountKey: 'account',
    );
    expect(voice.accountStatuses['account']!.failed, isTrue);
    expect(voice.lastError, 'Connection lost');
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('accountStatus', {
          'accountKey': 'account',
          'state': 'online',
        }),
      ),
      (_) {},
    );
    expect(voice.loggedIn, isTrue);
    expect(voice.lastError, isNull);
    await voice.dispose();
  });

  test('keypad feedback stays local and does not block remote DTMF', () async {
    final voice = RouterSession();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'playDialTone') {
        throw PlatformException(code: 'sound_unavailable');
      }
      return null;
    });
    await voice.playDialTone('1');
    expect(calls.map((c) => c.method), ['playDialTone']);
    expect(voice.lastError, isNull);
    calls.clear();
    await voice.sendDtmf('#');
    expect(calls.map((c) => c.method), ['playDialTone', 'sendDtmf']);
    expect(calls.every((c) => c.arguments['digit'] == '#'), true);
    expect(voice.lastError, isNull);
    await voice.dispose();
  });

  test(
    'late speaker reply does not overwrite the system audio route',
    () async {
      final voice = RouterSession();
      final entered = Completer<void>();
      final reply = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) {
        entered.complete();
        return reply.future;
      });
      final pending = voice.setSpeaker(true);
      await entered.future;
      await event({'callId': 1, 'state': 'connected', 'speaker': false});
      reply.complete(true);
      await pending;
      expect(voice.speaker, false);
      await voice.dispose();
    },
  );

  test('late login replies retain newer terminal account events', () async {
    for (final latestState in ['online', 'offline']) {
      for (final failReply in [false, true]) {
        final voice = RouterSession();
        final entered = Completer<void>();
        final response = Completer<Map<String, dynamic>>();
        messenger.setMockMethodCallHandler(channel, (_) {
          entered.complete();
          return response.future;
        });
        final pending = voice.login(
          e164: '+8613800000001',
          csbToken: '',
          sipPwd: '',
          accountKey: 'account',
        );
        await entered.future;
        await event({
          'accountKey': 'account',
          'state': latestState,
          'detail': latestState == 'offline' ? 'Connection lost' : '',
        }, method: 'accountStatus');
        if (failReply) {
          response.completeError(PlatformException(code: 'stale_login_error'));
        } else {
          response.complete({
            'loggedIn': latestState != 'online',
            'status': latestState == 'online' ? 'offline' : 'online',
          });
        }
        expect(await pending, latestState == 'online');
        expect(voice.status, latestState);
        expect(voice.accountStatuses['account']!.state, latestState);
        expect(
          voice.lastError,
          latestState == 'offline' ? 'Connection lost' : null,
        );
        await voice.dispose();
      }
    }
  });

  test(
    'registration progress does not discard a successful login reply',
    () async {
      final voice = RouterSession();
      final entered = Completer<void>();
      final response = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(channel, (_) {
        entered.complete();
        return response.future;
      });
      final pending = voice.login(
        e164: '+8613800000001',
        csbToken: '',
        sipPwd: '',
        accountKey: 'account',
      );
      await entered.future;
      await event({
        'accountKey': 'account',
        'state': 'registering',
      }, method: 'accountStatus');
      response.complete({'loggedIn': true, 'status': 'registered'});
      expect(await pending, isTrue);
      expect(voice.accountStatuses['account']!.online, isTrue);
      await voice.dispose();
    },
  );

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
