import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';

void main() {
  test('iOS uses manual roaming instead of automatic device verification', () {
    expect(usesAutomaticDeviceVerification(TargetPlatform.iOS), isFalse);
    expect(usesAutomaticDeviceVerification(TargetPlatform.android), isTrue);
  });

  test('CMCC SDK failure continues through the network fallback', () async {
    final result = await requestDeviceVerificationToken(() async {
      throw PlatformException(
        code: 'cmcc_sdk_error',
        message: 'com.cmi.jegotrip',
      );
    });

    expect(result.token, isEmpty);
    expect(result.detail, 'cmcc_sdk_error com.cmi.jegotrip');
  });
}
