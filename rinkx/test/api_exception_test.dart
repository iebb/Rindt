import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';

void main() {
  test('classifies authentication failures', () {
    expect(ApiException('401', '').isAuthenticationFailure, isTrue);
    expect(
      ApiException('429', '传入的token 不正确或已过期').isAuthenticationFailure,
      isTrue,
    );
    expect(
      ApiException('429', 'Too Many Requests').isAuthenticationFailure,
      isFalse,
    );
    expect(
      ApiException('100', 'token expired').isAuthenticationFailure,
      isTrue,
    );
    expect(ApiException('100', '请先登录').isAuthenticationFailure, isTrue);
    expect(
      ApiException('500', 'server error').isAuthenticationFailure,
      isFalse,
    );
  });
}
