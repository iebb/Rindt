import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';

void main() {
  test('iOS uses manual roaming instead of automatic device verification', () {
    expect(usesAutomaticDeviceVerification(TargetPlatform.iOS), isFalse);
    expect(usesAutomaticDeviceVerification(TargetPlatform.android), isTrue);
  });
}
