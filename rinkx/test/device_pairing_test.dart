import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rinkx/voice/ios_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final key = 'rindt_${List.filled(43, 'a').join()}';
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'prepareBackendPairing');
          return {
            'deviceId': 'phone',
            'token': key,
            'environment': 'production',
            'apnsToken': 'ab' * 32,
            'voipToken': 'cd' * 32,
          };
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test(
    'device registration uses its private header and validates the identity returned',
    () async {
      var requests = 0;
      final backend = IosBackend(
        client: MockClient((request) async {
          requests++;
          expect(
            request.url.toString(),
            'https://example.test/api/mobile/device-token',
          );
          expect(request.followRedirects, false);
          expect(request.headers['Authorization'], 'Bearer $key');
          final body = jsonDecode(request.body) as Map;
          expect(body['device_id'], 'phone');
          expect(body['environment'], 'production');
          expect(body.containsKey('accounts'), false);
          return http.Response(
            jsonEncode({
              'device_key': requests == 1 ? key : 'another-key',
              'device_id': 'phone',
            }),
            200,
          );
        }),
      );
      addTearDown(backend.dispose);
      expect(await backend.provisionDevice('https://example.test'), key);
      await expectLater(
        backend.provisionDevice('https://example.test'),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'invalid_response',
          ),
        ),
      );
      expect(backend.configured, false);
    },
  );

  test(
    'device registration refuses insecure servers and old server responses',
    () async {
      final backend = IosBackend(
        client: MockClient((_) async => http.Response('Not found', 404)),
      );
      addTearDown(backend.dispose);
      await expectLater(
        backend.provisionDevice('http://example.test'),
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'invalid_url'),
        ),
      );
      await expectLater(
        backend.provisionDevice('https://example.test'),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'server_update_required',
          ),
        ),
      );
    },
  );
}
