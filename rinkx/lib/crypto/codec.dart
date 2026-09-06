import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

const signSalt = 'jt97&^%!';
const secretKeyOnline = 'online_jego_app';
const secretValOnline = '03F0B33929245A16';
const guestToken = 'febca35e2fcb40f9ae9a290b1b141a98';

String loginPasswordHash(String password) =>
    md5.convert(utf8.encode('20150727*$password')).toString();

const _desedeMaterial =
    'AE6Jy6OrfB7ZkZg6WD/rQIZfNeFn+nrrXQCTfN7Cv3cAADoAAAAAAOPCv3cAAAAAAM35CFzU/wsIAAAA'
    'VNT/C8LWWgwUwXwDkMB8A+GrWgzEwXwDlFzAd3AgvncAAAAAZAYAAK8nVQwUwXwDZAAAAEAAAABn0/8'
    'LXNT/C9PAWgwUwXwDQAAAAATBfAMJTRN4SLuBCnzBfAMAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAABE'
    'WnGJorzX8xAuTW1+kKO3zOL5ESpEX3uYttX1BhgrP1RqgZmyzOcDID5dfY6gs8fc8gkhOlRvi6jG5QU'
    'WKDtPO7f8CyC1YQxQvmEMAAAAAASCwBckn0F6gAAAAGjT/ws=';

String sha1Sign(int timestampMs, {String salt = signSalt}) {
  final b = Uint8List.fromList(utf8.encode(salt));
  for (var i = 0; i < b.length; i++) {
    b[i] = (b[i] + i) & 0xff;
  }
  final ts = ByteData(8)..setUint64(0, timestampMs, Endian.big);
  final block = Uint8List(16);
  block.setRange(0, 8, b.sublist(0, 8));
  block.setRange(8, 16, ts.buffer.asUint8List());
  return sha1.convert(block).toString();
}

String signQuery(int timestampMs) =>
    'timestamp=$timestampMs&sign=${sha1Sign(timestampMs)}';

String _aesKey(String secretVal, String tsRand) {
  final digest = md5.convert(utf8.encode(secretVal + tsRand)).toString();
  return digest.substring(8, 24);
}

Uint8List _pkcs7Pad(Uint8List data, int block) {
  final n = block - (data.length % block);
  return Uint8List.fromList([...data, ...List.filled(n, n)]);
}

Uint8List _pkcs7Unpad(Uint8List data) {
  if (data.isEmpty) return data;
  final n = data.last;
  if (n <= 0 || n > data.length) return data;
  return Uint8List.sublistView(data, 0, data.length - n);
}

Uint8List _ecbCrypt({
  required BlockCipher engine,
  required Uint8List key,
  required Uint8List input,
  required bool encrypt,
}) {
  final padded = encrypt ? _pkcs7Pad(input, engine.blockSize) : input;
  engine.init(encrypt, KeyParameter(key));
  final out = Uint8List(padded.length);
  for (var offset = 0; offset < padded.length; offset += engine.blockSize) {
    engine.processBlock(padded, offset, out, offset);
  }
  return encrypt ? out : _pkcs7Unpad(out);
}

/// Safe base64 decode; returns null on invalid input.
Uint8List? _safeB64(String? s) {
  if (s == null || s.isEmpty) return null;
  try {
    return base64.decode(s);
  } catch (_) {
    return null;
  }
}

Map<String, String> encryptBody(
  String payload, {
  String secretKey = secretKeyOnline,
  String secretVal = secretValOnline,
}) {
  final ts = DateTime.now().millisecondsSinceEpoch;
  final rand = 100 + Random().nextInt(100);
  final tsRand = '$ts$rand';
  final sec = base64.encode(utf8.encode('$secretKey;$tsRand;01'));
  final key = utf8.encode(_aesKey(secretVal, tsRand));
  final body = base64.encode(
    _ecbCrypt(
      engine: AESEngine(),
      key: Uint8List.fromList(key),
      input: Uint8List.fromList(utf8.encode(payload)),
      encrypt: true,
    ),
  );
  return {'sec': sec, 'body': body};
}

/// Returns decrypted plaintext, or '' if the envelope isn't a valid
/// {sec, body} pair (e.g. server returned an unencrypted error envelope
/// like {code: "503", msg: "..."} with no body).
String decryptBody(Map? envelope, {String secretVal = secretValOnline}) {
  if (envelope == null) return '';
  final body = envelope['body'];
  final sec = envelope['sec'];
  if (body is! String || body.isEmpty || sec is! String || sec.isEmpty) {
    return '';
  }
  final secBytes = _safeB64(sec);
  final bodyBytes = _safeB64(body);
  if (secBytes == null || bodyBytes == null) return '';
  String tsRand;
  try {
    final secRaw = utf8.decode(secBytes);
    final parts = secRaw.split(';');
    tsRand = parts.length > 1 ? parts[1] : '';
  } catch (_) {
    return '';
  }
  if (tsRand.isEmpty) return '';
  final key = utf8.encode(_aesKey(secretVal, tsRand));
  try {
    final plain = _ecbCrypt(
      engine: AESEngine(),
      key: Uint8List.fromList(key),
      input: bodyBytes,
      encrypt: false,
    );
    return utf8.decode(plain, allowMalformed: true);
  } catch (_) {
    return '';
  }
}

String decryptSipPassword(String encrypted) {
  if (encrypted.isEmpty) return '';
  final key = Uint8List.fromList(utf8.encode(_desedeMaterial).sublist(0, 24));
  final bodyBytes = _safeB64(encrypted);
  if (bodyBytes == null) return '';
  try {
    final plain = _ecbCrypt(
      engine: DESedeEngine(),
      key: key,
      input: bodyBytes,
      encrypt: false,
    );
    return utf8.decode(plain, allowMalformed: true);
  } catch (_) {
    return '';
  }
}
