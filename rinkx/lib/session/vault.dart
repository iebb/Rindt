import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../app_theme.dart';
import '../models/account.dart';
import '../voice/recordings.dart';

class Vault {
  Future<void> _dataWork = Future<void>.value();
  final _migratedHistory = <String, String?>{};
  String? _historyOwnership;
  static const _accountsKey = 'rinkx.accounts';
  static const _activeKey = 'rinkx.active';
  static const _defaultOutgoingKey = 'rinkx.default_outgoing_e164';
  static const _aliasesKey = 'rinkx.account_aliases.e164';
  static const _accountsBackupKey = 'rinkx.accounts.before_e164';
  static const _deviceKey = 'rinkx.device_id';
  static const _localeKey = 'rinkx.locale';
  static const _themeModeKey = 'rinkx.theme_mode';

  String _messagesKey(String accountKey) => 'rinkx.messages.$accountKey';
  String _callsKey(String accountKey) => 'rinkx.calls.$accountKey';
  String _deletedMessagesKey(String accountKey) =>
      'rinkx.deleted_messages.$accountKey';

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

  Future<T> _withIdentity<T>(
    Future<T> Function(SharedPreferences, _VaultIdentity) action,
  ) {
    final next = _dataWork.then((_) async {
      final p = await _prefs;
      return action(p, await _migrateIdentity(p));
    });
    _dataWork = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  List<SavedAccount> _decodeAccounts(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    return (jsonDecode(raw) as List)
        .map((e) => SavedAccount.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  String _encodeAccounts(List<SavedAccount> accounts) => jsonEncode(
    accounts.map((a) => a.toJson(includeLocalState: true)).toList(),
  );

  SavedAccount _mergeDuplicate(SavedAccount older, SavedAccount newer) {
    // Keep credentials from one login snapshot. An incomplete import must not
    // erase a usable snapshot, and fields from two sessions must not be mixed.
    final credentials = newer.httpToken.isNotEmpty ? newer : older;
    return credentials.copyWith(
      label: newer.label.isNotEmpty ? newer.label : older.label,
      avatarUrl: newer.avatarUrl.isNotEmpty ? newer.avatarUrl : older.avatarUrl,
      jochenUrl: newer.jochenUrl.isNotEmpty ? newer.jochenUrl : older.jochenUrl,
      pendingJochenSync:
          newer.pendingJochenSync ||
          (newer.jochenUrl.isEmpty && older.pendingJochenSync),
    );
  }

  List<SavedAccount> _uniqueAccounts(List<SavedAccount> values) {
    final result = <String, SavedAccount>{};
    for (final account in values) {
      final previous = result[account.accountKey];
      result[account.accountKey] = previous == null
          ? account
          : _mergeDuplicate(previous, account);
    }
    return result.values.toList();
  }

  void _rememberAliases(
    _VaultIdentity identity,
    Iterable<SavedAccount> values,
  ) {
    for (final account in values) {
      for (final alias in {
        account.mobile,
        account.mobile.trim(),
        account.accountId,
      }) {
        if (alias.isNotEmpty && alias != account.accountKey) {
          identity.aliases
              .putIfAbsent(alias, () => <String>{})
              .add(account.accountKey);
        }
      }
    }
  }

  String _encodeAliases(_VaultIdentity identity) => jsonEncode({
    for (final key in (identity.aliases.keys.toList()..sort()))
      key: identity.aliases[key]!.toList()..sort(),
  });

  Future<void> _saveAliases(
    SharedPreferences p,
    _VaultIdentity identity,
  ) async {
    final encoded = _encodeAliases(identity);
    if (p.getString(_aliasesKey) != encoded) {
      await p.setString(_aliasesKey, encoded);
    }
  }

  String? _resolve(
    String key,
    _VaultIdentity identity, {
    bool archived = false,
  }) {
    if (identity.accounts.any((a) => a.accountKey == key)) return key;
    final owners = identity.aliases[key];
    if (owners?.length != 1) return null;
    final owner = owners!.single;
    return archived || identity.accounts.any((a) => a.accountKey == owner)
        ? owner
        : null;
  }

  bool _ambiguous(String key, _VaultIdentity identity) =>
      !identity.accounts.any((a) => a.accountKey == key) &&
      (identity.aliases[key]?.length ?? 0) > 1;

  String _historyAccountKey(String key, _VaultIdentity identity) =>
      _resolve(key, identity, archived: true) ?? key;

  Future<_VaultIdentity> _migrateIdentity(SharedPreferences p) async {
    final original = p.getString(_accountsKey);
    final originalAccounts = _decodeAccounts(original);
    final rawAliases = p.getString(_aliasesKey);
    final aliases = rawAliases == null
        ? <String, Set<String>>{}
        : <String, Set<String>>{
            for (final entry in (jsonDecode(rawAliases) as Map).entries)
              '${entry.key}': (entry.value as List).whereType<String>().toSet(),
          };
    final identity = _VaultIdentity(_uniqueAccounts(originalAccounts), aliases);
    _rememberAliases(identity, originalAccounts);
    if (original != null && !p.containsKey(_accountsBackupKey)) {
      await p.setString(_accountsBackupKey, original);
    }
    await _saveAliases(p, identity);
    if (identity.accounts.length != originalAccounts.length) {
      await p.setString(_accountsKey, _encodeAccounts(identity.accounts));
    }
    for (final selection in [_activeKey, _defaultOutgoingKey]) {
      final value = p.getString(selection);
      if (value == null) continue;
      final resolved = _resolve(value, identity);
      if (resolved != null && resolved != value) {
        await p.setString(selection, resolved);
      }
    }
    if (!p.containsKey(_defaultOutgoingKey)) {
      final previous = p.getString(_activeKey);
      final resolved = previous == null ? null : _resolve(previous, identity);
      if (resolved != null) await p.setString(_defaultOutgoingKey, resolved);
    }
    await _migrateHistory(p, identity);
    return identity;
  }

  List<Map<String, dynamic>> _readRows(SharedPreferences p, String key) {
    final raw = p.getString(key);
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return decoded
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  String? _explicitRowOwner(Map<String, dynamic> row, _VaultIdentity identity) {
    for (final field in ['accountKey', 'account', 'accountE164', 'e164']) {
      final value = row[field];
      if (value is! String || value.isEmpty) continue;
      final resolved = _resolve(value, identity, archived: true);
      if (resolved != null) return resolved;
      if (value.startsWith('+')) return value;
    }
    return null;
  }

  Future<void> _migrateHistory(
    SharedPreferences p,
    _VaultIdentity identity,
  ) async {
    final ownership = jsonEncode([
      identity.accounts.map((account) => account.accountKey).toList()..sort(),
      _encodeAliases(identity),
    ]);
    if (_historyOwnership != ownership) {
      _migratedHistory.clear();
      _historyOwnership = ownership;
    }
    final sources = <String, String?>{};
    final keys = p.getKeys();
    for (final prefix in ['rinkx.messages.', 'rinkx.calls.']) {
      final legacy = <String, List<Map<String, dynamic>>>{};
      for (final key in keys.where((key) => key.startsWith(prefix))) {
        final alias = key.substring(prefix.length);
        if (alias.startsWith('+')) continue;
        final raw = p.getString(key);
        if (_migratedHistory.containsKey(key) && _migratedHistory[key] == raw) {
          continue;
        }
        sources[key] = raw;
        final fallback = _resolve(alias, identity, archived: true);
        for (final row in _readRows(p, key)) {
          final owner = _explicitRowOwner(row, identity) ?? fallback;
          if (owner != null &&
              identity.accounts.any((a) => a.accountKey == owner)) {
            legacy.putIfAbsent(owner, () => []).add(row);
          }
        }
      }
      for (final entry in legacy.entries) {
        final key = '$prefix${entry.key}';
        final existing = _readRows(p, key);
        // Canonical records are newer than their legacy copies. Keep their
        // edits/read state, while preserving answered calls and recordings.
        final merged = prefix == 'rinkx.messages.'
            ? _filterDeletedMessages(
                p,
                entry.key,
                _mergeMessages(entry.value, existing),
              )
            : _mergeCalls(entry.value, existing);
        final encoded = jsonEncode(merged);
        if (p.getString(key) != encoded && !await p.setString(key, encoded)) {
          throw StateError('Could not migrate history');
        }
      }
    }
    // Android can append to legacy keys after startup. Cache only successful
    // migrations, and revisit sources when their contents or ownership change.
    _migratedHistory.addAll(sources);
  }

  Future<List<SavedAccount>> loadAll() =>
      _withIdentity((_, identity) async => List.of(identity.accounts));

  /// Old Android events may still carry a provider ID or a national number.
  /// An ambiguous alias never resolves to the currently selected account.
  Future<String?> resolveAccountKey(String key) =>
      _withIdentity((_, identity) async => _resolve(key, identity));

  Future<bool> updatePhoneLoginToken(String e164, String token) =>
      _withIdentity((p, identity) async {
        final key = _resolve(e164, identity);
        if (key == null) return false;
        final index = identity.accounts.indexWhere((a) => a.accountKey == key);
        identity.accounts[index] = identity.accounts[index].copyWith(
          phoneLoginToken: token,
        );
        await p.setString(_accountsKey, _encodeAccounts(identity.accounts));
        return true;
      });

  Future<void> saveAll(List<SavedAccount> accounts) =>
      _withIdentity((p, identity) async {
        _rememberAliases(identity, accounts);
        identity.accounts = _uniqueAccounts(accounts);
        await _saveAliases(p, identity);
        await p.setString(_accountsKey, _encodeAccounts(identity.accounts));
        await _migrateHistory(p, identity);
      });

  Future<void> upsert(SavedAccount account) =>
      _withIdentity((p, identity) async {
        _rememberAliases(identity, [account]);
        final index = identity.accounts.indexWhere(
          (a) => a.accountKey == account.accountKey,
        );
        if (index < 0) {
          identity.accounts.add(account);
        } else {
          identity.accounts[index] = _mergeDuplicate(
            identity.accounts[index],
            account,
          );
        }
        await _saveAliases(p, identity);
        await p.setString(_accountsKey, _encodeAccounts(identity.accounts));
        await p.setString(_activeKey, account.accountKey);
        await _migrateHistory(p, identity);
      });

  Future<void> remove(String e164) => _withIdentity((p, identity) async {
    final key = _resolve(e164, identity);
    if (key == null) return;
    identity.accounts.removeWhere((a) => a.accountKey == key);
    await p.setString(_accountsKey, _encodeAccounts(identity.accounts));
    if (p.getString(_activeKey) == key) await p.remove(_activeKey);
    if (p.getString(_defaultOutgoingKey) == key) {
      await p.remove(_defaultOutgoingKey);
    }
    // History and its alias ownership deliberately survive account removal.
  });

  Future<void> setActive(String? e164) => _withIdentity((p, identity) async {
    if (e164 == null) {
      await p.remove(_activeKey);
    } else {
      final key = _resolve(e164, identity);
      if (key != null) await p.setString(_activeKey, key);
    }
  });

  SavedAccount? _activeAccount(SharedPreferences p, _VaultIdentity identity) {
    final selected = p.getString(_activeKey);
    final key = selected == null ? null : _resolve(selected, identity);
    for (final account in identity.accounts) {
      if (account.accountKey == key) return account;
    }
    return identity.accounts.isEmpty ? null : identity.accounts.first;
  }

  Future<SavedAccount?> active() =>
      _withIdentity((p, identity) async => _activeAccount(p, identity));

  Future<String?> loadDefaultOutgoingE164() =>
      _withIdentity((p, identity) async {
        final stored = p.getString(_defaultOutgoingKey);
        final resolved = stored == null ? null : _resolve(stored, identity);
        if (resolved != null) return resolved;
        final fallback = _activeAccount(p, identity)?.accountKey;
        if (fallback != null) await p.setString(_defaultOutgoingKey, fallback);
        return fallback;
      });

  Future<void> saveDefaultOutgoingE164(String? e164) =>
      _withIdentity((p, identity) async {
        if (e164 == null) {
          await p.remove(_defaultOutgoingKey);
        } else {
          final key = _resolve(e164, identity);
          if (key != null) await p.setString(_defaultOutgoingKey, key);
        }
      });

  Future<List<Map<String, dynamic>>> loadMessages(String accountKey) =>
      _withIdentity(
        (p, identity) async => _ambiguous(accountKey, identity)
            ? []
            : _filterDeletedMessages(
                p,
                _historyAccountKey(accountKey, identity),
                _readRows(
                  p,
                  _messagesKey(_historyAccountKey(accountKey, identity)),
                ),
              ),
      );

  Future<List<Map<String, dynamic>>> saveMessage(
    String accountKey,
    Map<String, dynamic> message,
  ) => saveMessages(accountKey, [message]);

  Future<List<Map<String, dynamic>>> saveMessages(
    String accountKey,
    List<Map<String, dynamic>> incoming,
  ) => _withIdentity((p, identity) async {
    final owner = _historyAccountKey(accountKey, identity);
    final key = _messagesKey(owner);
    final merged = _mergeMessages(
      _readRows(p, key),
      incoming.where((row) => '${row['messageId'] ?? ''}'.isNotEmpty).toList(),
    );
    final deleted = (p.getStringList(_deletedMessagesKey(owner)) ?? []).toSet();
    var messages = merged;
    if (deleted.isNotEmpty) {
      final previousCount = deleted.length;
      for (final row in merged) {
        final identities = _messageIdentities(row);
        if (identities.any(deleted.contains)) deleted.addAll(identities);
      }
      if (deleted.length != previousCount) {
        await p.setStringList(_deletedMessagesKey(owner), deleted.toList());
      }
      messages = _filterDeletedMessages(p, owner, merged);
    }
    await p.setString(key, jsonEncode(messages));
    return _ambiguous(accountKey, identity) ? [] : messages;
  });

  Set<String> _messageIdentities(Map<String, dynamic> row) => {
    if ('${row['messageId'] ?? ''}'.isNotEmpty) 'id:${row['messageId']}',
    for (final alias in (row['messageAliases'] as List? ?? const []))
      if (alias is String && alias.isNotEmpty) 'id:$alias',
    if ('${row['messageKey'] ?? ''}'.isNotEmpty) 'key:${row['messageKey']}',
  };

  List<Map<String, dynamic>> _filterDeletedMessages(
    SharedPreferences p,
    String accountKey,
    List<Map<String, dynamic>> rows,
  ) {
    final deleted = (p.getStringList(_deletedMessagesKey(accountKey)) ?? [])
        .toSet();
    if (deleted.isEmpty) return rows;
    return rows
        .where((row) => !_messageIdentities(row).any(deleted.contains))
        .toList();
  }

  /// Deletion stays on this device. Remember all known delivery identities so
  /// history import and Jochen replay cannot restore a message the user removed.
  Future<List<Map<String, dynamic>>> deleteMessages(
    String accountKey,
    Iterable<String> messageIds,
  ) => _withIdentity((p, identity) async {
    if (_ambiguous(accountKey, identity)) return [];
    final owner = _historyAccountKey(accountKey, identity);
    final selected = messageIds.where((id) => id.isNotEmpty).toSet();
    final deleted = (p.getStringList(_deletedMessagesKey(owner)) ?? []).toSet();
    final rows = _readRows(p, _messagesKey(owner));
    for (final row in rows) {
      if (selected.contains('${row['messageId']}') ||
          (row['messageAliases'] as List? ?? const []).any(selected.contains)) {
        deleted.addAll(_messageIdentities(row));
      }
    }
    deleted.addAll(selected.map((id) => 'id:$id'));
    // Persist tombstones first; a failed second write must not resurrect rows.
    if (!await p.setStringList(_deletedMessagesKey(owner), deleted.toList())) {
      throw StateError('Could not save message deletion');
    }
    final remaining = _filterDeletedMessages(p, owner, rows);
    if (!await p.setString(_messagesKey(owner), jsonEncode(remaining))) {
      throw StateError('Could not save messages');
    }
    return remaining;
  });

  List<Map<String, dynamic>> _mergeMessages(
    List<Map<String, dynamic>> first,
    List<Map<String, dynamic>> second,
  ) {
    final result = <Map<String, dynamic>>[];
    final rows = [...first, ...second];
    var addedIncoming = 0;
    for (var source = 0; source < rows.length; source++) {
      final row = rows[source];
      final id = '${row['messageId'] ?? ''}';
      final stableKey = '${row['messageKey'] ?? ''}';
      final index = result.indexWhere(
        (old) => id.isNotEmpty
            ? '${old['messageId'] ?? ''}' == id ||
                  (old['messageAliases'] as List? ?? const []).contains(id) ||
                  (stableKey.isNotEmpty && old['messageKey'] == stableKey)
            : jsonEncode(old) == jsonEncode(row),
      );
      if (index < 0) {
        if (source < first.length) {
          result.add(Map.of(row));
        } else {
          result.insert(addedIncoming++, Map.of(row));
        }
      } else {
        final previous = result[index];
        final aliases = <String>{
          '${previous['messageId'] ?? ''}',
          id,
          ...(previous['messageAliases'] as List? ?? const [])
              .whereType<String>(),
          ...(row['messageAliases'] as List? ?? const []).whereType<String>(),
        }..remove('');
        result[index] = {
          ...previous,
          ...row,
          if ('${previous['messageId'] ?? ''}'.isNotEmpty)
            'messageId': previous['messageId'],
          if (aliases.length > 1) 'messageAliases': aliases.toList(),
          if (stableKey.isEmpty && previous['messageKey'] != null)
            'messageKey': previous['messageKey'],
          if (previous['read'] == true || row['read'] == true) 'read': true,
        };
      }
    }
    return _sortHistory(result, _messageTime);
  }

  Future<List<Map<String, dynamic>>> loadCalls(String accountKey) =>
      _withIdentity(
        (p, identity) async => _ambiguous(accountKey, identity)
            ? []
            : _readRows(p, _callsKey(_historyAccountKey(accountKey, identity))),
      );

  Future<List<Map<String, dynamic>>> saveOutgoingCall(
    String accountKey,
    String number,
  ) => saveCall(accountKey, {
    'number': number,
    'time': DateTime.now().millisecondsSinceEpoch,
  });

  Future<List<Map<String, dynamic>>> saveCall(
    String accountKey,
    Map<String, dynamic> record,
  ) => _withIdentity((p, identity) async {
    final key = _callsKey(_historyAccountKey(accountKey, identity));
    final calls = _mergeCalls(_readRows(p, key), [record]);
    await p.setString(key, jsonEncode(calls));
    return _ambiguous(accountKey, identity) ? [] : calls;
  });

  List<Map<String, dynamic>> _mergeCalls(
    List<Map<String, dynamic>> first,
    List<Map<String, dynamic>> second,
  ) {
    final result = <Map<String, dynamic>>[];
    final rows = [...first, ...second];
    var addedIncoming = 0;
    for (var source = 0; source < rows.length; source++) {
      final row = rows[source];
      final id = '${row['id'] ?? ''}';
      final serverId = '${row['serverCallId'] ?? ''}';
      final callUUID = '${row['callUUID'] ?? ''}';
      final index = result.indexWhere(
        (old) =>
            (id.isNotEmpty && '${old['id'] ?? ''}' == id) ||
            (callUUID.isNotEmpty && old['callUUID'] == callUUID) ||
            (serverId.isNotEmpty &&
                '${old['serverCallId'] ?? ''}' == serverId) ||
            (id.isEmpty &&
                serverId.isEmpty &&
                jsonEncode(old) == jsonEncode(row)),
      );
      if (index < 0) {
        if (source < first.length) {
          result.add(Map.of(row));
        } else {
          result.insert(addedIncoming++, Map.of(row));
        }
      } else {
        final previous = result[index];
        if (row['status'] == 'missed' && previous['connectedTime'] != null) {
          continue;
        }
        result[index] = {
          ...previous,
          ...row,
          if (previous['id'] != null) 'id': previous['id'],
          if (recordingIdsForCall(previous).isNotEmpty ||
              recordingIdsForCall(row).isNotEmpty)
            'recordingIds': {
              ...recordingIdsForCall(previous),
              ...recordingIdsForCall(row),
            }.toList(),
        };
      }
    }
    return _sortHistory(result, _callTime);
  }

  List<Map<String, dynamic>> _sortHistory(
    List<Map<String, dynamic>> rows,
    int Function(Map<String, dynamic>) timestamp,
  ) {
    final indexed = rows.indexed.toList();
    indexed.sort((a, b) {
      final byTime = timestamp(b.$2).compareTo(timestamp(a.$2));
      return byTime == 0 ? a.$1.compareTo(b.$1) : byTime;
    });
    return indexed.map((entry) => entry.$2).toList();
  }

  int _callTime(Map<String, dynamic> call) {
    final value = call['time'] ?? 0;
    return value is int ? value : int.tryParse('$value') ?? 0;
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

class _VaultIdentity {
  _VaultIdentity(this.accounts, this.aliases);
  List<SavedAccount> accounts;
  final Map<String, Set<String>> aliases;
}
