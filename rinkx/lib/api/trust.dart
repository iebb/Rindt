import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

class TrustedClient {
  static const _host = 'app3.jegotrip.com.cn';
  static const _leafSha256 =
      'dfd57f56eaa70eda906d8a993f826c5ed10b2471da7f4a73f36ee9b3b42a4f0e';

  /// The server omits its private CA, so trust and pin its exact leaf.
  static Future<HttpClient> build() async {
    final ctx = SecurityContext(withTrustedRoots: true);
    final leaf = await rootBundle.load('assets/certs/jegotrip-leaf.pem');
    ctx.setTrustedCertificatesBytes(leaf.buffer.asUint8List());
    final jc = HttpClient(context: ctx);
    jc.badCertificateCallback = (cert, host, port) =>
        host == _host && sha256.convert(cert.der).toString() == _leafSha256;
    return jc;
  }
}
