import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../models/account.dart';

bool get supportsIosBackend =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// Configuration stays in the native Keychain so PushKit can reconnect before
/// Flutter starts. No backend credentials are included in account exports.
class IosBackend extends ChangeNotifier {
  IosBackend({http.Client? client}) : _client = client ?? http.Client();

  static const _channel = MethodChannel('rinkx/voice');
  final http.Client _client;
  Map<String, dynamic> _value = {};

  String get url => '${_value['url'] ?? ''}';
  String get token => '${_value['token'] ?? ''}';
  String get deviceId => '${_value['deviceId'] ?? ''}';
  bool get configured => url.isNotEmpty;
  List<String> get accountNumbers =>
      (_value['accounts'] as List? ?? const []).whereType<String>().toList();
  bool get hasIncomingPreferences =>
      _value['incomingAccountsConfigured'] == true ||
      (configured && _value['incomingAccounts'] is List);
  List<String> get incomingAccounts =>
      (_value['incomingAccounts'] as List? ?? accountNumbers)
          .whereType<String>()
          .toList();
  String get preparingAccount => '${_value['preparingAccount'] ?? ''}';
  Map<String, String> get incomingRoutes => {
    for (final entry in (_value['incomingRoutes'] as Map? ?? const {}).entries)
      if (entry.key is String && entry.value is String)
        entry.key as String: entry.value as String,
  };

  Future<void> setIncomingAccounts(List<String> accounts) async {
    if (!supportsIosBackend) return;
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'setIncomingAccounts',
      {'accounts': accounts},
    );
    if (result != null) updateStatus(result);
  }

  bool get connected => _value['connected'] == true;
  List<String> get localAccounts =>
      (_value['localAccounts'] as List? ?? const [])
          .whereType<String>()
          .toList();
  DateTime? outgoingReadyUntil(String account) {
    final values = _value['outgoingReadyUntil'];
    final value = values is Map ? values[account] : null;
    return value is num && value > 0
        ? DateTime.fromMillisecondsSinceEpoch(value.toInt())
        : null;
  }

  bool get takeoverPending => _value['takeoverPending'] == true;
  List<String> get restorableAccounts =>
      (_value['restorableAccounts'] as List? ?? const [])
          .whereType<String>()
          .toList();
  List<String> get restoringAccounts =>
      (_value['restoringAccounts'] as List? ?? const [])
          .whereType<String>()
          .toList();
  List<String> get otherDeviceAccounts =>
      (_value['otherDeviceAccounts'] as List? ?? const [])
          .whereType<String>()
          .toList();
  Map<String, String> get receptionRestoreErrors => {
    for (final entry
        in (_value['receptionRestoreErrors'] as Map? ?? const {}).entries)
      if (entry.key is String && entry.value is String)
        entry.key as String: entry.value as String,
  };
  List<String> get returningAccounts =>
      (_value['returningAccounts'] as List? ?? const [])
          .whereType<String>()
          .toList();
  bool get callkitEnabled => _value['callkitEnabled'] != false;
  bool get hasApnsToken => '${_value['apnsToken'] ?? ''}'.isNotEmpty;
  bool get hasVoipToken => '${_value['voipToken'] ?? ''}'.isNotEmpty;
  String get connectionState =>
      '${_value['connectionState'] ?? (connected ? 'connected' : 'disconnected')}';
  String get errorCode => '${_value['errorCode'] ?? ''}';
  String get pushErrorCode => '${_value['pushErrorCode'] ?? ''}';
  String get callkitErrorCode => '${_value['callkitErrorCode'] ?? ''}';
  String get notificationAuthorization =>
      '${_value['notificationAuthorization'] ?? 'notDetermined'}';
  bool get notificationsAllowed => const {
    'authorized',
    'provisional',
    'ephemeral',
  }.contains(notificationAuthorization);
  String get status =>
      '${_value['pushError'] ?? _value['callkitError'] ?? _value['status'] ?? ''}';

  void updateStatus(Map<String, dynamic> value) {
    _value = value;
    notifyListeners();
  }

  static String? normalizeUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    final local =
        uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && local)) return null;
    return uri.replace(path: '').toString();
  }

  Future<void> refresh() async {
    if (!supportsIosBackend) return;
    _value =
        await _channel.invokeMapMethod<String, dynamic>('getBackend') ?? {};
    notifyListeners();
  }

  Future<void> configure({
    required String url,
    required String token,
    required String deviceId,
    required List<String> accounts,
    required bool callkitEnabled,
  }) async {
    if (!supportsIosBackend) return;
    final value = await _channel
        .invokeMapMethod<String, dynamic>('configureBackend', {
          'url': url,
          'token': token,
          'deviceId': deviceId,
          'accounts': accounts,
          'callkitEnabled': callkitEnabled,
        });
    if (value == null) {
      await refresh();
    } else {
      _value = value;
      notifyListeners();
    }
  }

  Future<void> initialize() async {
    if (!supportsIosBackend) return;
    await _channel.invokeMethod<dynamic>('initialize');
  }

  Future<void> syncAccounts(List<String> accounts) async {
    if (!supportsIosBackend) return;
    await _channel.invokeMethod<void>('syncBackendAccounts', {
      'accounts': accounts,
    });
  }

  Future<void> requestNotifications() async {
    if (!supportsIosBackend) return;
    final value = await _channel.invokeMapMethod<String, dynamic>(
      'requestPushPermissions',
    );
    if (value != null) updateStatus(value);
  }

  Future<void> openNotificationSettings() async {
    await _channel.invokeMethod<bool>('openNotificationSettings');
  }

  Future<void> acknowledgeMessage(Map<String, dynamic> message) async {
    final id = '${message['deliveryId'] ?? ''}';
    if (!supportsIosBackend || id.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('acknowledgeMessage', {
        'deliveryId': id,
      });
    } on PlatformException {
      /* Push remains the fallback when acknowledgement fails. */
    }
  }

  Future<bool> claimMessagePresentation(
    String messageId, {
    String account = '',
    String messageKey = '',
  }) async {
    if (!supportsIosBackend) return true;
    return await _channel.invokeMethod<bool>('claimMessagePresentation', {
          'messageId': messageId,
          'account': account,
          'messageKey': messageKey,
        }) ??
        false;
  }

  Future<List<SavedAccount>> fetchAccounts(String url, String token) =>
      _accountsRequest(url, token, 'GET', '/api/mobile/bootstrap');

  Future<String> provisionDevice(String url) async {
    final normalized = normalizeUrl(url);
    if (normalized == null) throw PlatformException(code: 'invalid_url');
    final pairing = await _channel.invokeMapMethod<String, dynamic>(
      'prepareBackendPairing',
      {'url': normalized},
    );
    if (pairing == null ||
        pairing['token'] is! String ||
        pairing['deviceId'] is! String) {
      throw PlatformException(code: 'invalid_configuration');
    }
    final key = pairing['token'] as String;
    try {
      final request =
          http.Request('POST', Uri.parse('$normalized/api/mobile/device-token'))
            ..followRedirects = false
            ..headers.addAll({
              'Authorization': 'Bearer $key',
              'Content-Type': 'application/json',
            })
            ..body = jsonEncode({
              'device_id': pairing['deviceId'],
              'name': 'iPhone',
              'environment': pairing['environment'],
              'apns_token': pairing['apnsToken'],
              'voip_token': pairing['voipToken'],
            });
      final response = await (() async => http.Response.fromStream(
        await _client.send(request),
      ))().timeout(const Duration(seconds: 15));
      if (response.statusCode == 404) {
        throw PlatformException(code: 'server_update_required');
      }
      if (response.statusCode == 429) {
        throw PlatformException(code: 'registration_limit');
      }
      if (response.statusCode != 200) {
        throw PlatformException(code: 'connection_failed');
      }
      final value = jsonDecode(utf8.decode(response.bodyBytes));
      if (value is! Map ||
          value['device_key'] != key ||
          value['device_id'] != pairing['deviceId']) {
        throw PlatformException(code: 'invalid_response');
      }
      return key;
    } on PlatformException {
      rethrow;
    } catch (_) {
      throw PlatformException(code: 'connection_failed');
    }
  }

  Future<List<SavedAccount>> uploadAccounts(
    String url,
    String token,
    List<SavedAccount> accounts,
  ) => _accountsRequest(
    url,
    token,
    'POST',
    '/api/mobile/accounts/import',
    accounts: accounts,
  );

  Future<List<SavedAccount>> _accountsRequest(
    String url,
    String token,
    String method,
    String path, {
    List<SavedAccount>? accounts,
  }) async {
    final normalized = normalizeUrl(url);
    if (normalized == null) throw PlatformException(code: 'invalid_url');
    if (token.trim().isEmpty) throw PlatformException(code: 'invalid_token');
    try {
      final request = http.Request(method, Uri.parse('$normalized$path'))
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer ${token.trim()}',
          'Content-Type': 'application/json',
        });
      if (accounts != null) {
        request.body = jsonEncode({
          'accounts': accounts.map((a) => a.toJson()).toList(),
        });
      }
      final response = await (() async => http.Response.fromStream(
        await _client.send(request),
      ))().timeout(const Duration(seconds: 20));
      if (response.statusCode == 404) {
        throw PlatformException(code: 'server_update_required');
      }
      Map<String, dynamic> value;
      try {
        value = Map<String, dynamic>.from(
          jsonDecode(utf8.decode(response.bodyBytes)) as Map,
        );
      } catch (_) {
        throw PlatformException(code: 'invalid_response');
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw PlatformException(
          code:
              '${value['code'] ?? (response.statusCode == 401 ? 'invalid_token' : 'server_error')}',
        );
      }
      if (value['accounts'] is! List) {
        throw PlatformException(code: 'invalid_response');
      }
      final result = (value['accounts'] as List)
          .map(
            (item) =>
                SavedAccount.fromJson(Map<String, dynamic>.from(item as Map)),
          )
          .toList();
      if (result.any((a) => a.mobile.isEmpty || a.countryCode.isEmpty)) {
        throw PlatformException(code: 'invalid_response');
      }
      return result;
    } on PlatformException {
      rethrow;
    } catch (_) {
      throw PlatformException(code: 'connection_failed');
    }
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }
}
