import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/voice/dial_number.dart';

void main() {
  test('iOS normalizes mainland trunk prefixes and explicit area codes', () {
    expect(normalizeIosDialNumber('0755 1234-5678'), '+8675512345678');
    expect(normalizeIosDialNumber('01095588'), '+861095588');
    expect(normalizeIosDialNumber('+86 (0755) 95566'), '+8675595566');
    expect(normalizeIosDialNumber('0086 0755 95566'), '+8675595566');
    expect(needsMainlandAreaCode('075595566'), isFalse);
    expect(needsMainlandAreaCode('+8675595566'), isFalse);
  });

  test('iOS expands only unprefixed mainland service hotlines', () {
    for (final number in ['95555', '95588', '95566', '95338']) {
      expect(needsMainlandAreaCode(number), isTrue);
      expect(normalizeIosDialNumber(number), '+86755$number');
      expect(normalizeIosDialNumber('+86$number'), '+86755$number');
      expect(normalizeIosDialNumber('0086$number'), '+86755$number');
    }
    for (final number in ['10086', '10010', '10000', '13800138000']) {
      expect(needsMainlandAreaCode(number), isFalse);
      expect(normalizeIosDialNumber(number), '+86$number');
    }
    expect(normalizeIosDialNumber('+85212345678'), '+85212345678');
    expect(
      normalizeIosDialNumber('12345678', countryCode: '852'),
      '+85212345678',
    );
    expect(needsMainlandAreaCode('95555', countryCode: '852'), isFalse);
    expect(normalizeIosDialNumber(''), '');
  });

  test('existing Android dial normalization remains unchanged', () {
    expect(normalizeDialNumber('95555'), '+8695555');
    expect(normalizeDialNumber('075512345678'), '+8675512345678');
  });
}
