import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/ios_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'backend address preserves port and accepts local simulator testing',
    () {
      expect(
        IosBackend.normalizeUrl(' https://example.com:8443/ '),
        'https://example.com:8443',
      );
      expect(
        IosBackend.normalizeUrl('http://127.0.0.1:8080'),
        'http://127.0.0.1:8080',
      );
      expect(
        IosBackend.normalizeUrl('http://localhost:8080/'),
        'http://localhost:8080',
      );
      expect(IosBackend.normalizeUrl('http://[::1]:8080'), 'http://[::1]:8080');
    },
  );

  test('backend addresses do not accept embedded credentials or routes', () {
    for (final value in [
      'example.com',
      'https://',
      'ftp://example.com',
      'http://example.com',
      'https://user:password@example.com',
      'https://example.com/config',
      'https://example.com/?token=secret',
      'https://example.com/#server',
    ]) {
      expect(IosBackend.normalizeUrl(value), isNull, reason: value);
    }
  });

  test(
    'backend configuration is native and remains unchanged on failure',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final backend = IosBackend();
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        backend.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(const MethodChannel('rinkx/voice'), null);
      });
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('rinkx/voice'), (
            call,
          ) async {
            calls++;
            if (call.method == 'getBackend') {
              return {'url': 'https://saved.example', 'connected': true};
            }
            throw PlatformException(
              code: 'unreachable',
              message: 'Server unavailable',
            );
          });
      await backend.refresh();
      expect(backend.connected, isTrue);
      await expectLater(
        backend.configure(
          url: 'https://new.example',
          token: 'test',
          deviceId: 'device',
          accounts: ['+8613800000000'],
          callkitEnabled: true,
        ),
        throwsA(isA<PlatformException>()),
      );
      expect(backend.url, 'https://saved.example');
      expect(calls, 2);
    },
  );

  test('Android never invokes the optional iOS backend channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final backend = IosBackend();
    await backend.refresh();
    expect(backend.configured, isFalse);
    backend.dispose();
  });
}
