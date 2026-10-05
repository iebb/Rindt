import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../app_theme.dart';
import '../models/account.dart';

class Vault {
  Future<void> _messageWrite = Future<void>.value();
  static const _accountsKey = 'rinkx.accounts';
  static const _activeKey = 'rinkx.active';
  static const _deviceKey = 'rinkx.device_id';
  static const _localeKey = 'rinkx.locale';
  static const _themeModeKey = 'rinkx.theme_mode';

  String _messagesKey(String accountKey) => 'rinkx.messages.$accountKey';
  String _callsKey(String accountKey) => 'rinkx.calls.$accountKey';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  Future<String?> loadLocale() async {
    final code = (await _prefs).getString(_localeKey);
    return code == 'en' || code == 'zh' ? code : null;
  }

  Future<void> saveLocale(String code) async {
    if (code != 'en' && code != 'zh') return;
    await (await _prefs).setString(_localeKey, code);
  }

  Future<AppThemeMode> loadThemeMode() async =>
      switch ((await _prefs).getString(_themeModeKey)) {
        'light' => AppThemeMode.light,
        'dark' => AppThemeMode.dark,
        _ => AppThemeMode.system,
      };

  Future<void> saveThemeMode(AppThemeMode mode) async {
    await (await _prefs).setString(_themeModeKey, mode.name);
  }

  Future<String> deviceId() async {
    final p = await _prefs;
    var id = p.getString(_deviceKey);
    if (id == null || id.isEmpty) {
      id = newDeviceId();
      await p.setString(_deviceKey, id);
    }
    return id;
  }

  String newDeviceId() => const Uuid().v4().toUpperCase();

  String stableDeviceId(String e164) {
    final hex = sha256
        .convert(utf8.encode('rinkx/device/v1:${e164.trim()}'))
        .toString()
        .substring(0, 32)
        .toUpperCase();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  Future<List<SavedAccount>> loadAll() async {
    final p = await _prefs;
    return _decodeAccounts(p.getString(_accountsKey));
  }

  List<SavedAccount> _decodeAccounts(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    final list = jsonDecode(raw) as List;
    return list
        .map((e) => SavedAccount.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  /// Refresh a credential without selecting or recreating an account. A user
  /// may switch accounts or log out while the network request is in flight.
  Future<bool> updatePhoneLoginToken(String mobile, String token) async {
    final p = await _prefs;
    final all = _decodeAccounts(p.getString(_accountsKey));
    final index = all.indexWhere((account) => account.mobile == mobile);
    if (index < 0) return false;
    all[index] = all[index].copyWith(phoneLoginToken: token);
    // No asynchronous gap between reading the current list and updating the
    // preferences cache, and no write to the selected-account preference.
    await p.setString(
      _accountsKey,
      jsonEncode(
        all.map((account) => account.toJson(includeLocalState: true)).toList(),
      ),
    );
    return true;
  }

  Future<void> saveAll(List<SavedAccount> accounts) async {
    final p = await _prefs;
    await p.setString(
      _accountsKey,
      jsonEncode(
        accounts.map((a) => a.toJson(includeLocalState: true)).toList(),
      ),
    );
  }

  Future<void> upsert(SavedAccount account) async {
    final all = await loadAll();
    final i = all.indexWhere((a) => a.mobile == account.mobile);
    if (i >= 0) {
      all[i] = account;
    } else {
      all.add(account);
    }
    await saveAll(all);
    await setActive(account.mobile);
  }

  Future<void> remove(String mobile) async {
    final all = await loadAll();
    all.removeWhere((a) => a.mobile == mobile);
    await saveAll(all);
    final p = await _prefs;
    if (p.getString(_activeKey) == mobile) {
      await p.remove(_activeKey);
    }
  }

  Future<void> setActive(String? mobile) async {
    final p = await _prefs;
    if (mobile == null) {
      await p.remove(_activeKey);
    } else {
      await p.setString(_activeKey, mobile);
    }
  }

  Future<SavedAccount?> active() async {
    final p = await _prefs;
    final mobile = p.getString(_activeKey);
    final all = await loadAll();
    if (mobile == null) return all.isEmpty ? null : all.first;
    for (final a in all) {
      if (a.mobile == mobile) return a;
    }
    return all.isEmpty ? null : all.first;
  }

  Future<List<Map<String, dynamic>>> loadMessages(String accountKey) async {
    final p = await _prefs;
    final raw = p.getString(_messagesKey(accountKey));
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return decoded
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<List<Map<String, dynamic>>> saveMessage(
    String accountKey,
    Map<String, dynamic> message,
  ) => saveMessages(accountKey, [message]);

  Future<List<Map<String, dynamic>>> saveMessages(
    String accountKey,
    List<Map<String, dynamic>> incoming,
  ) {
    // Backfill and live delivery can overlap while account sync completes.
    // Serialize each read/merge/write so neither replaces the other's messages.
    final write = _messageWrite.then(
      (_) => _saveMessages(accountKey, incoming),
    );
    _messageWrite = write.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return write;
  }

  Future<List<Map<String, dynamic>>> _saveMessages(
    String accountKey,
    List<Map<String, dynamic>> incoming,
  ) async {
    final messages = await loadMessages(accountKey);
    for (final message in incoming) {
      final id = '${message['messageId'] ?? ''}';
      if (id.isEmpty) continue;
      final existing = messages.indexWhere(
        (item) => '${item['messageId']}' == id,
      );
      if (existing >= 0) {
        messages[existing] = {...messages[existing], ...message};
      } else {
        messages.add(message);
      }
    }
    messages.sort((a, b) => _messageTime(b).compareTo(_messageTime(a)));
    if (messages.length > 500) messages.removeRange(500, messages.length);
    final p = await _prefs;
    await p.setString(_messagesKey(accountKey), jsonEncode(messages));
    return messages;
  }

  Future<List<Map<String, dynamic>>> loadCalls(String accountKey) async {
    final p = await _prefs;
    final raw = p.getString(_callsKey(accountKey));
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return decoded
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<List<Map<String, dynamic>>> saveOutgoingCall(
    String accountKey,
    String number,
  ) async {
    final calls = await loadCalls(accountKey);
    calls.insert(0, {
      'number': number,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    if (calls.length > 50) calls.removeRange(50, calls.length);
    final p = await _prefs;
    await p.setString(_callsKey(accountKey), jsonEncode(calls));
    return calls;
  }

  Future<List<Map<String, dynamic>>> saveCall(
    String accountKey,
    Map<String, dynamic> record,
  ) async {
    final calls = await loadCalls(accountKey);
    final serverCallId = '${record['serverCallId'] ?? ''}';
    final index = calls.indexWhere(
      (call) =>
          call['id'] == record['id'] ||
          (serverCallId.isNotEmpty && call['serverCallId'] == serverCallId),
    );
    if (index < 0) {
      calls.insert(0, record);
    } else {
      final existing = calls[index];
      // A replayed missed-call event must not replace an answered call.
      if (record['status'] == 'missed' && existing['connectedTime'] != null) {
        return calls;
      }
      calls[index] = {...existing, ...record, 'id': existing['id']};
    }
    calls.sort((a, b) => (b['time'] as int).compareTo(a['time'] as int));
    final p = await _prefs;
    await p.setString(_callsKey(accountKey), jsonEncode(calls));
    return calls;
  }

  int _messageTime(Map<String, dynamic> message) {
    final value = message['sentTime'] ?? message['time'] ?? 0;
    return value is int ? value : int.tryParse('$value') ?? 0;
  }

  String exportJson(List<SavedAccount> accounts) =>
      const JsonEncoder.withIndent('  ').convert({
        'app': 'rindt',
        'accounts': accounts.map((a) => a.toJson()).toList(),
      });

  Future<int> importJson(String raw) async {
    final decoded = jsonDecode(raw);
    final items = decoded is Map && decoded['accounts'] is List
        ? decoded['accounts'] as List
        : decoded is List
        ? decoded
        : decoded is Map
        ? [decoded]
        : <dynamic>[];
    var n = 0;
    for (final item in items) {
      if (item is Map) {
        await upsert(SavedAccount.fromJson(Map<String, dynamic>.from(item)));
        n++;
      }
    }
    return n;
  }
}
