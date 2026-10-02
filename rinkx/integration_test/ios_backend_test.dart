import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:rinkx/voice/ios_backend.dart';
import 'package:rinkx/voice/router_session.dart';

// Opt-in local integration run. The fixture has no real accounts, APNs key, or
// upstream connection. It uses Jochen's actual registration and WebSocket code.
// Start: ../justcall/.venv/bin/python ../justcall/tests/mobile_fixture.py
// Run: flutter test integration_test/ios_backend_test.dart -d <simulator-id>
//      --dart-define=RINDT_FIXTURE_URL=http://127.0.0.1:18081
// Add --dart-define=RINDT_CALLKIT=true to exercise the system call actions.
const fixtureUrl = String.fromEnvironment('RINDT_FIXTURE_URL');
const useCallKit = bool.fromEnvironment('RINDT_CALLKIT');
const fixtureToken = 'rindt-simulator-only-pairing-token';
const fixtureAccount = '+8613800000001';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native iOS preserves call control and SMS delivery during and after calls',
    (tester) async {
      if (fixtureUrl.isEmpty) return;
      await tester.pumpWidget(
        const CupertinoApp(
          home: CupertinoPageScaffold(
            child: Center(child: Text('Rindt local integration test')),
          ),
        ),
      );
      final voice = RouterSession();
      final backend = IosBackend();
      voice.onBackendStatus = (value) {
        backend.updateStatus(value);
        debugPrint('Fixture connection: ${backend.status}');
      };
      final messages = <Map<String, dynamic>>[];
      final incoming = Completer<void>();
      final ended = Completer<void>();
      final subscriptions = <StreamSubscription<dynamic>>[
        voice.messages.listen(messages.add),
        voice.changes.listen((_) {
          debugPrint(
            'Fixture call: ${voice.callState}; ${voice.lastError ?? ""}',
          );
          if (voice.incomingCall && !incoming.isCompleted) incoming.complete();
          if (voice.callState == 'ended' && !ended.isCompleted) {
            ended.complete();
          }
        }),
      ];
      final callId =
          'fixture-integration-${DateTime.now().microsecondsSinceEpoch}';
      final client = http.Client();
      final headers = {
        'Authorization': 'Bearer $fixtureToken',
        'Content-Type': 'application/json',
      };
      try {
        await client.post(
          Uri.parse('$fixtureUrl/__fixture/event'),
          headers: headers,
          body: jsonEncode({
            'type': 'call',
            'state': 'ended',
            'call_id': callId,
          }),
        );
        await backend.refresh();
        await backend.configure(
          url: fixtureUrl,
          token: fixtureToken,
          deviceId: backend.deviceId,
          accounts: [fixtureAccount],
          callkitEnabled: useCallKit,
        );
        await backend.initialize();
        final online = await voice
            .login(
              e164: fixtureAccount,
              csbToken: '',
              sipPwd: '',
              accountKey: 'fixture-account',
            )
            .timeout(const Duration(seconds: 20));
        expect(online, isTrue);
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (messages.length < 3 && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(messages.length, greaterThanOrEqualTo(3));
        expect(
          messages.every((message) => message['source'] == 'history'),
          isTrue,
        );
        // Switching the selected account must not remove the backend device
        // registration or break its background connection.
        await voice.logout();
        expect(
          await voice
              .login(
                e164: fixtureAccount,
                csbToken: '',
                sipPwd: '',
                accountKey: 'fixture-account',
              )
              .timeout(const Duration(seconds: 20)),
          isTrue,
        );
        final response = await client.post(
          Uri.parse('$fixtureUrl/__fixture/event'),
          headers: headers,
          body: jsonEncode({
            'type': 'call',
            'state': 'ringing',
            'call_id': callId,
          }),
        );
        expect(response.statusCode, 200);
        await incoming.future.timeout(const Duration(seconds: 10));
        expect(voice.callNumber, isNotEmpty);
        await voice.hangup();
        await ended.future.timeout(const Duration(seconds: 10));
        var delivered = false;
        final deliveryDeadline = DateTime.now().add(const Duration(seconds: 5));
        while (!delivered && DateTime.now().isBefore(deliveryDeadline)) {
          final status = await client.get(
            Uri.parse('$fixtureUrl/__fixture/status'),
            headers: headers,
          );
          final body = jsonDecode(status.body) as Map<String, dynamic>;
          delivered = (body['commands'] as List).any(
            (dynamic command) =>
                command['type'] == 'hangup_call' &&
                command['call_id'] == callId,
          );
          if (!delivered) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        expect(delivered, isTrue);
        expect(voice.inCall, isFalse);

        Future<void> waitUntil(bool Function() condition) async {
          final until = DateTime.now().add(const Duration(seconds: 10));
          while (!condition() && DateTime.now().isBefore(until)) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(condition(), isTrue, reason: 'Call/SMS state did not arrive');
        }

        // Exercise the real outgoing request ID, followed by synthetic provider
        // connection events. No external phone number is contacted by fixture.
        expect(
          await voice.dial('+85255551234').timeout(const Duration(seconds: 10)),
          isTrue,
        );
        final outgoingStatus =
            jsonDecode(
                  (await client.get(
                    Uri.parse('$fixtureUrl/__fixture/status'),
                    headers: headers,
                  )).body,
                )
                as Map<String, dynamic>;
        final outgoingCall = Map<String, dynamic>.from(
          (outgoingStatus['calls'] as List).single as Map,
        );
        await client.post(
          Uri.parse('$fixtureUrl/__fixture/event'),
          headers: headers,
          body: jsonEncode({...outgoingCall, 'state': 'connected'}),
        );
        await waitUntil(() => voice.connectedCall);
        final duringID = '$callId-during';
        for (var duplicate = 0; duplicate < 2; duplicate++) {
          await client.post(
            Uri.parse('$fixtureUrl/__fixture/event'),
            headers: headers,
            body: jsonEncode({
              'type': 'sms',
              'event_id': duringID,
              'text': 'SMS during call',
            }),
          );
        }
        await waitUntil(() => messages.any((m) => m['messageId'] == duringID));
        expect(messages.where((m) => m['messageId'] == duringID), hasLength(1));
        expect(voice.connectedCall, isTrue);
        await voice.hangup();
        await waitUntil(() => !voice.inCall);
        final afterID = '$callId-after';
        await client.post(
          Uri.parse('$fixtureUrl/__fixture/event'),
          headers: headers,
          body: jsonEncode({
            'type': 'sms',
            'event_id': afterID,
            'text': 'SMS after call',
          }),
        );
        await waitUntil(() => messages.any((m) => m['messageId'] == afterID));
        expect(messages.where((m) => m['messageId'] == afterID), hasLength(1));
        expect(voice.loggedIn, isTrue);
        await backend.configure(
          url: '',
          token: '',
          deviceId: backend.deviceId,
          accounts: [],
          callkitEnabled: true,
        );
        expect(backend.configured, isFalse);
      } finally {
        await client.post(
          Uri.parse('$fixtureUrl/__fixture/event'),
          headers: headers,
          body: jsonEncode({
            'type': 'call',
            'state': 'ended',
            'call_id': callId,
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (voice.inCall) await voice.hangup();
        if (backend.configured) {
          await backend.configure(
            url: '',
            token: '',
            deviceId: backend.deviceId,
            accounts: [],
            callkitEnabled: true,
          );
        }
        client.close();
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        await voice.dispose();
        backend.dispose();
      }
    },
    skip: fixtureUrl.isEmpty,
  );
}
