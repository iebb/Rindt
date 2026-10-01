import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

bool get supportsIosBackend =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// Configuration stays in the native Keychain so PushKit can reconnect before
/// Flutter starts. No backend credentials are included in account exports.
class IosBackend extends ChangeNotifier {
  static const _channel = MethodChannel('rinkx/voice');
  Map<String, dynamic> _value = {};

  String get url => '${_value['url'] ?? ''}';
  String get token => '${_value['token'] ?? ''}';
  String get deviceId => '${_value['deviceId'] ?? ''}';
  bool get configured => url.isNotEmpty;
  bool get connected => _value['connected'] == true;
  bool get callkitEnabled => _value['callkitEnabled'] != false;
  bool get hasApnsToken => '${_value['apnsToken'] ?? ''}'.isNotEmpty;
  bool get hasVoipToken => '${_value['voipToken'] ?? ''}'.isNotEmpty;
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
    final granted = await _channel.invokeMethod<bool>('requestPushPermissions');
    if (granted == false) {
      throw PlatformException(code: 'notifications_denied');
    }
    await refresh();
  }
}
