import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;

import '../crypto/codec.dart';
import 'trust.dart';

class ApiException implements Exception {
  ApiException(this.code, this.message);
  final String code;
  final String message;

  bool get isAuthenticationFailure {
    if (code == '401' || code == '403') return true;
    final detail = '$code $message'.toLowerCase().replaceAll(RegExp(r'\s'), '');
    return const [
      'tokeninvalid',
      'invalidtoken',
      'tokenexpired',
      'expiredtoken',
      'token失效',
      'token过期',
      'token不正确',
      '登录失效',
      '登录过期',
      '请先登录',
      '重新登录',
      '未登录',
    ].any(detail.contains);
  }

  @override
  String toString() => '$code $message';
}

class CloudClient {
  CloudClient({this.token, http.Client? httpClient}) : _http = httpClient;

  static const baseUrl = 'https://app3.jegotrip.com.cn/api/';
  static const lang = 'zh_CN';

  String? token;
  http.Client? _http;
  Future<http.Client>? _opening;
  bool _closed = false;

  void close() {
    _closed = true;
    _http?.close();
    _http = null;
  }

  Future<http.Client> _client() {
    if (_closed) throw StateError('HTTP client is closed');
    final existing = _http;
    if (existing != null) return Future.value(existing);
    return _opening ??= TrustedClient.build()
        .then<http.Client>((inner) {
          if (_closed) {
            inner.close(force: true);
            throw StateError('HTTP client is closed');
          }
          return _http = _WrappedClient(IOClient(inner));
        })
        .whenComplete(() => _opening = null);
  }

  Uri _uri(String path) {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final auth = token != null && token!.isNotEmpty
        ? 'token=$token'
        : 'n_token=$guestToken';
    return Uri.parse('$baseUrl$path?lang=$lang&$auth&${signQuery(ts)}');
  }

  Future<Map<String, dynamic>> _decode(
    http.Response resp,
    bool encrypted,
    String path,
  ) async {
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      debugPrint('RindtApi $path: HTTP ${resp.statusCode}');
      throw ApiException('${resp.statusCode}', resp.body);
    }
    final data =
        jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    if (kDebugMode && '${data['code']}' != '0' && data['code'] is num) {
      debugPrint('RindtApi $path: code=${data['code']}');
    }
    if (encrypted) {
      final decrypted = decryptBody(data);
      if (decrypted.isNotEmpty) {
        try {
          data['body'] = jsonDecode(decrypted);
        } catch (_) {
          data['body'] = decrypted;
        }
      }
    }
    return data;
  }

  Map<String, dynamic> _check(Map<String, dynamic> data) {
    if ('${data['code']}' != '0') {
      throw ApiException('${data['code']}', '${data['msg'] ?? ''}');
    }
    final body = data['body'];
    if (body is Map<String, dynamic>) return body;
    if (body is Map) return Map<String, dynamic>.from(body);
    return <String, dynamic>{'value': body};
  }

  Future<Map<String, dynamic>> post(
    String path,
    Object payload, {
    required bool encrypted,
  }) async {
    final cli = await _client();
    final raw = payload is String ? payload : jsonEncode(payload);
    final body = encrypted ? encryptBody(raw) : payload;
    final resp = await cli.post(
      _uri(path),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
      body: jsonEncode(body),
    );
    return _decode(resp, encrypted, path);
  }

  Future<Map<String, dynamic>> get(String path) async {
    final cli = await _client();
    final resp = await cli.get(_uri(path));
    return _decode(resp, false, path);
  }

  Future<Map<String, dynamic>> sendCode(String country, String mobile) =>
      _checkWrap(
        post('user/v1/getCodeNumber', {
          'country_code': country,
          'mobile': mobile,
          'sendType': 1,
        }, encrypted: true),
      );

  /// Aliyun slider token → SMS. type "3" = login (PhoneLoginByAuthCode).
  Future<Map<String, dynamic>> getCodeByImgCode({
    required String country,
    required String mobile,
    required String captchaVerifyParam,
    String type = '3',
    String checkImgType = '0',
    String signKey = 'wuyouxing&key',
  }) {
    final cc = country.replaceAll('+', '');
    final ts = DateTime.now().millisecondsSinceEpoch;
    final raw =
        'country_code=$cc&imgCodeToken=$captchaVerifyParam&mobile=$mobile'
        '&sign_key=$signKey&&timeStamp=$ts&type=$type';
    final sign = sha1.convert(utf8.encode(raw)).toString().toUpperCase();
    return _checkWrap(
      post('user/v1/getCodeByImgCode', {
        'country_code': cc,
        'deviceId': '',
        'imgCodeToken': captchaVerifyParam,
        'mobile': mobile,
        'sign': sign,
        'timeStamp': '$ts',
        'type': type,
        'sceneId': 'vq25q9sr',
        'checkImgType': checkImgType,
      }, encrypted: true),
    );
  }

  Future<Map<String, dynamic>> loginByCode(
    String country,
    String mobile,
    String code,
  ) async {
    final body = await _checkWrap(
      post('user/v1/phoneCodeLogin', {
        'country_code': country,
        'mobile': mobile,
        'verify_code': code,
      }, encrypted: true),
    );
    token = '${body['token'] ?? ''}';
    return body;
  }

  Future<Map<String, dynamic>> loginByPassword({
    required String country,
    required String countryName,
    required String mobile,
    required String passwordMd5,
  }) async {
    final body = await _checkWrap(
      post('user/v1/phoneCodeLogin', {
        'country_code': country,
        'country_name': countryName,
        'mobile': mobile,
        'password': passwordMd5,
        'p_token': '',
        'open_id': '',
      }, encrypted: true),
    );
    token = '${body['token'] ?? ''}';
    return body;
  }

  Future<Map<String, dynamic>> getUser() =>
      _checkWrap(post('service/user/v1/getUser', '', encrypted: true));

  Future<Map<String, dynamic>> openVoipStatus() =>
      _checkWrap(post('service/voip/v1/openVoipStatus', '', encrypted: false));

  Future<Map<String, dynamic>> getProfile() =>
      _checkWrap(post('service/voip/v1/getProfile', '', encrypted: false));

  Future<Map<String, dynamic>> hasForbidCallPhone(String phone) => _checkWrap(
    post('service/voip/v1/hasForbidCallPhone', {
      'phone': phone,
    }, encrypted: false),
  );

  Future<Set<String>> freeLoginNumbers() async {
    final body = _check(
      await post('voip/v1/needNotLogin', '', encrypted: false),
    );
    final list = body['list'];
    if (list is! List) return const {};
    return list
        .whereType<Map>()
        .map((item) {
          final country =
              '${item['country_code'] ?? item['countryCode'] ?? ''}';
          final mobile = '${item['mobile'] ?? ''}';
          return '$country$mobile';
        })
        .where((number) => number.isNotEmpty)
        .toSet();
  }

  Future<Map<String, dynamic>> applyFreeAccount({
    required String number,
    required String deviceId,
    Map<String, String> deviceInfo = const {},
  }) => _checkWrap(
    post('voip/v1/applyFreeAccount', {
      'uuId': deviceId,
      'dialNumber': number,
      'gpsLongitude': '',
      'gpsLatitude': '',
      'model': deviceInfo['model'] ?? '',
      'deviceName': deviceInfo['deviceName'] ?? '',
      'msisdn': deviceInfo['msisdn'] ?? '',
      'version': deviceInfo['version'] ?? '',
      'imei': deviceId,
      'imsi': deviceInfo['imsi'] ?? '',
    }, encrypted: true),
  );

  Future<void> recoverFreeAccount({
    required String username,
    required String deviceId,
  }) async {
    await _checkWrap(
      post('voip/v1/recoveryFreeAccount', {
        'uuId': deviceId,
        'sipUserName': username,
      }, encrypted: true),
    );
  }

  Future<Map<String, dynamic>> getShowPhoneInfo() =>
      _checkWrap(post('service/voip/v1/getShowPhoneInfo', '', encrypted: true));

  Future<Map<String, dynamic>> getCallStatus(String deviceId) => _checkWrap(
    post('service/voip/v1/getCallStatus', {
      'device_id': deviceId,
    }, encrypted: false),
  );

  Future<void> primeIpVerification() async {
    final cli = await _client();
    await cli
        .get(Uri.parse('https://www.google.com/maps'))
        .timeout(const Duration(seconds: 10));
  }

  Future<Map<String, dynamic>> verificationTrustfulDevice({
    required String ssoToken,
    required String deviceId,
  }) => post('service/voip/v1/verificationTrustfulDevice', {
    'sso_token': ssoToken,
    'equipment_type': '1',
    'device_id': deviceId,
  }, encrypted: false);

  Future<Map<String, dynamic>> securityVerify(String deviceId) => _checkWrap(
    post('service/voip/v1/securityVerify', {
      'deviceId': deviceId,
    }, encrypted: true),
  );

  Future<Map<String, dynamic>> syncDevice({
    required String deviceId,
    required String userId,
    required Map<String, String> deviceInfo,
  }) => _checkWrap(
    post('device/v1/sync', {
      // The provider protocol used here was checked against JegoTrip 8.9.7.0.
      'app_version': 'V8.9.7',
      'app_version_code': 8970,
      'device_id': deviceId,
      'imei': deviceId,
      'userId': userId,
      'os_type': '0',
      'os_version': deviceInfo['osVersion'] ?? '',
      'device_type': deviceInfo['model'] ?? '',
      'terminalBrand': deviceInfo['brand'] ?? '',
      'terminalModel': deviceInfo['model'] ?? '',
    }, encrypted: true),
  );

  Future<Map<String, dynamic>> setVoip(String csForward, String deviceId) =>
      _checkWrap(
        post('service/voip/v1/setVoip', {
          'cs_forward': csForward,
          'device_id': deviceId,
        }, encrypted: true),
      );

  Future<Map<String, dynamic>> csbToken(String accountId) => _checkWrap(
    post('service/voip/v1/csb/token', {
      'accountId': accountId,
    }, encrypted: true),
  );

  Future<Map<String, dynamic>> _checkWrap(
    Future<Map<String, dynamic>> f,
  ) async => _check(await f);
}

class _WrappedClient extends http.BaseClient {
  _WrappedClient(this._inner);
  final http.Client _inner;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);
  @override
  void close() {
    _inner.close();
    super.close();
  }
}
