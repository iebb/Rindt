import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/router_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late RouterSession session;

  setUp(() {
    session = RouterSession();
  });

  tearDown(() async {
    await session.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'iOS account restoration does not require Android service methods',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      // iOS has no native background-session handler. These calls must not
      // throw MissingPluginException and interrupt the rest of bootstrap.
      await session.startBackgroundSession();
      await session.setBackgroundStatus('loginExpired');
    },
  );

  test('Android starts its service and reports connection state', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await session.startBackgroundSession();
    await session.setBackgroundStatus('loginExpired');

    expect(calls.map((call) => call.method), [
      'startBackgroundSession',
      'backgroundStatus',
    ]);
    expect(calls.last.arguments, {'state': 'loginExpired'});
  });
}
