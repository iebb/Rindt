import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/crypto/codec.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:rinkx/voice/dial_number.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const hongKong = SavedAccount(
    mobile: '61234567',
    countryCode: '852',
    httpToken: 'hk-http',
    accountId: 'hk-id',
  );
  const macau = SavedAccount(
    mobile: '61234567',
    countryCode: '853',
    httpToken: 'mo-http',
    accountId: 'mo-id',
  );
  String accountsJson(List<SavedAccount> accounts) => jsonEncode(
    accounts.map((a) => a.toJson(includeLocalState: true)).toList(),
  );

  test(
    'stable SMS identity merges local and server replay without losing read state',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.saveMessage('+8613800000001', {
        'messageId': 'local-index-0',
        'messageKey': 'stable',
        'text': 'hello',
        'read': true,
      });
      await vault.saveMessage('+8613800000001', {
        'messageId': 'server-index-1',
        'messageKey': 'stable',
        'text': 'hello',
        'read': false,
      });
      await vault.saveMessage('+8613800000001', {
        'messageId': 'server-index-1',
        'text': 'hello',
        'read': false,
      });
      final rows = await vault.loadMessages('+8613800000001');
      expect(rows, hasLength(1));
      expect(rows.single['messageId'], 'local-index-0');
      expect(rows.single['messageKey'], 'stable');
      expect(rows.single['read'], true);
      await vault.saveMessage('+8613800000002', {
        'messageId': 'server-index-1',
        'messageKey': 'stable',
        'text': 'other number',
      });
      expect(
        (await vault.loadMessages('+8613800000002')).single['text'],
        'other number',
      );
    },
  );

  test(
    'account identity includes country code without changing API fields',
    () {
      const formatted = SavedAccount(
        mobile: ' 61234567 ',
        countryCode: ' +852 ',
        httpToken: 'fixture',
      );
      expect(formatted.accountKey, '+85261234567');
      expect(formatted.e164, formatted.accountKey);
      expect(formatted.mobile, ' 61234567 ');
      expect(formatted.countryCode, ' +852 ');
      expect(hongKong.accountKey, isNot(macau.accountKey));
    },
  );

  test(
    'country-code collisions cannot replace remove or refresh another account',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.upsert(hongKong);
      await vault.upsert(macau);
      await vault.setActive(hongKong.e164);
      expect((await vault.loadAll()).length, 2);
      expect(
        await vault.updatePhoneLoginToken(macau.e164, 'macau-new'),
        isTrue,
      );
      expect(
        await vault.updatePhoneLoginToken(macau.mobile, 'ambiguous'),
        isFalse,
      );
      await vault.remove(macau.mobile);
      await vault.setActive(macau.mobile);
      expect((await vault.active())!.e164, hongKong.e164);
      expect((await vault.loadAll()).first.phoneLoginToken, isEmpty);
      expect((await vault.loadAll()).last.phoneLoginToken, 'macau-new');
      expect(await vault.resolveAccountKey('hk-id'), hongKong.e164);
      expect(await vault.resolveAccountKey(hongKong.mobile), isNull);
      await vault.remove(macau.e164);
      expect((await vault.loadAll()).single.e164, hongKong.e164);
    },
  );

  test(
    'legacy active and history migrate once without deleting old storage',
    () async {
      final original = accountsJson([hongKong]);
      final sms = jsonEncode([
        {'messageId': 'legacy', 'time': 1, 'accountKey': 'hk-id'},
      ]);
      final call = jsonEncode([
        {'id': 'old-call', 'number': '+85260000000', 'time': 2},
      ]);
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': original,
        'rinkx.active': hongKong.mobile,
        'rinkx.messages.hk-id': sms,
        'rinkx.calls.${hongKong.mobile}': call,
      });
      final vault = Vault();
      expect((await vault.active())!.e164, hongKong.e164);
      expect(await vault.loadDefaultOutgoingE164(), hongKong.e164);
      expect(
        (await vault.loadMessages(hongKong.e164)).single['messageId'],
        'legacy',
      );
      expect((await vault.loadCalls(hongKong.e164)).single['id'], 'old-call');
      await vault.loadAll();
      expect((await vault.loadMessages('hk-id')).length, 1);
      final p = await SharedPreferences.getInstance();
      expect(p.getString('rinkx.active'), hongKong.e164);
      expect(p.getString('rinkx.accounts.before_e164'), original);
      expect(p.getString('rinkx.messages.hk-id'), sms);
      expect(p.getString('rinkx.calls.${hongKong.mobile}'), call);
    },
  );

  test(
    'ambiguous legacy history keeps unassigned rows and migrates explicit owners',
    () async {
      final raw = jsonEncode([
        {'messageId': 'unassigned', 'time': 1},
        {'messageId': 'hongkong', 'time': 2, 'accountKey': 'hk-id'},
        {'messageId': 'macau', 'time': 3, 'accountKey': macau.e164},
      ]);
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong, macau]),
        'rinkx.messages.${hongKong.mobile}': raw,
      });
      final vault = Vault();
      expect(
        (await vault.loadMessages(hongKong.e164)).map((r) => r['messageId']),
        ['hongkong'],
      );
      expect(
        (await vault.loadMessages(macau.e164)).map((r) => r['messageId']),
        ['macau'],
      );
      expect(await vault.loadMessages(hongKong.mobile), isEmpty);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'rinkx.messages.${hongKong.mobile}',
        ),
        raw,
      );
    },
  );

  test(
    'removing an old account cannot assign its legacy history to another country',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong]),
        'rinkx.messages.${hongKong.mobile}': jsonEncode([
          {'messageId': 'hk-only', 'time': 1},
        ]),
      });
      final vault = Vault();
      await vault.loadAll();
      await vault.remove(hongKong.e164);
      await vault.upsert(macau);
      expect(await vault.loadMessages(macau.e164), isEmpty);
      expect(
        (await vault.loadMessages(hongKong.e164)).single['messageId'],
        'hk-only',
      );
      expect(await vault.resolveAccountKey(macau.mobile), isNull);
    },
  );

  test(
    'migration keeps canonical read state and answered call recordings',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong]),
        'rinkx.messages.hk-id': jsonEncode([
          {'messageId': 'same', 'time': 1, 'read': false},
        ]),
        'rinkx.messages.${hongKong.e164}': jsonEncode([
          {'messageId': 'same', 'time': 1, 'read': true},
        ]),
        'rinkx.calls.hk-id': jsonEncode([
          {
            'id': 'answered',
            'serverCallId': 'server-call',
            'time': 1,
            'connectedTime': 2,
            'status': 'completed',
            'recordingPath': '/existing.wav',
          },
        ]),
        'rinkx.calls.${hongKong.e164}': jsonEncode([
          {
            'id': 'missed-copy',
            'serverCallId': 'server-call',
            'time': 1,
            'status': 'missed',
          },
        ]),
      });
      final vault = Vault();
      expect((await vault.loadMessages(hongKong.e164)).single['read'], true);
      final call = (await vault.loadCalls(hongKong.e164)).single;
      expect(call['status'], 'completed');
      expect(call['recordingPath'], '/existing.wav');
      expect((await vault.loadCalls(hongKong.e164)).length, 1);
    },
  );

  test(
    'exact duplicate accounts keep one coherent latest credential snapshot',
    () async {
      final older = hongKong.copyWith(
        phoneLoginToken: 'old-router',
        sipPasswordEnc: 'old-sip',
        label: 'Home',
        jochenUrl: 'https://fixture.invalid',
        pendingJochenSync: true,
      );
      final newer = hongKong.copyWith(
        httpToken: 'new-http',
        accountId: 'new-provider-id',
      );
      final original = accountsJson([older, newer]);
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': original,
        'rinkx.messages.hk-id': jsonEncode([
          {'messageId': 'prior-provider-id', 'time': 1},
        ]),
      });
      final vault = Vault();
      final account = (await vault.loadAll()).single;
      expect(account.httpToken, 'new-http');
      expect(account.phoneLoginToken, isEmpty);
      expect(account.sipPasswordEnc, isEmpty);
      expect(account.label, 'Home');
      expect(account.jochenUrl, 'https://fixture.invalid');
      expect(account.pendingJochenSync, true);
      expect(await vault.resolveAccountKey('hk-id'), hongKong.e164);
      expect(
        (await vault.loadMessages(hongKong.e164)).single['messageId'],
        'prior-provider-id',
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          'rinkx.accounts.before_e164',
        ),
        original,
      );
    },
  );

  test(
    'default outgoing is independent of viewing account and survives restart',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong, macau]),
        'rinkx.active': macau.e164,
      });
      final vault = Vault();
      expect(await vault.loadDefaultOutgoingE164(), macau.e164);
      await vault.setActive(hongKong.e164);
      expect(await vault.loadDefaultOutgoingE164(), macau.e164);
      await vault.saveDefaultOutgoingE164(hongKong.e164);
      expect(await Vault().loadDefaultOutgoingE164(), hongKong.e164);
      await vault.remove(hongKong.e164);
      expect(await vault.loadDefaultOutgoingE164(), macau.e164);
    },
  );

  test(
    'migration fixes default outgoing before first subsequent account switch',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong, macau]),
        'rinkx.active': 'mo-id',
      });
      final vault = Vault();
      await vault.setActive(hongKong.e164);
      expect((await vault.active())!.e164, hongKong.e164);
      expect(await vault.loadDefaultOutgoingE164(), macau.e164);
    },
  );

  test(
    'legacy Android history keys route safely to canonical account storage',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.saveAll([hongKong, macau]);
      await Future.wait([
        vault.saveMessage('hk-id', {'messageId': 'android-hk', 'time': 1}),
        vault.saveMessage('mo-id', {'messageId': 'android-mo', 'time': 2}),
      ]);
      expect(
        (await vault.loadMessages(hongKong.e164)).single['messageId'],
        'android-hk',
      );
      expect(
        (await vault.loadMessages(macau.e164)).single['messageId'],
        'android-mo',
      );
      await vault.saveMessage('unknown-account', {
        'messageId': 'unknown',
        'time': 3,
      });
      expect(
        (await vault.loadMessages('unknown-account')).single['messageId'],
        'unknown',
      );
    },
  );

  test(
    'migration picks up later Android writes and newly resolved accounts',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong]),
        'rinkx.messages.hk-id': jsonEncode([
          {'messageId': 'first', 'time': 1},
        ]),
        'rinkx.calls.mo-id': jsonEncode([
          {'id': 'waiting-for-account', 'time': 1},
        ]),
      });
      final vault = Vault();
      expect((await vault.loadMessages(hongKong.e164)).length, 1);
      expect(await vault.loadCalls(macau.e164), isEmpty);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'rinkx.messages.hk-id',
        jsonEncode([
          {'messageId': 'first', 'time': 1},
          {'messageId': 'later', 'time': 2},
        ]),
      );
      expect(
        (await vault.loadMessages(hongKong.e164)).map((r) => r['messageId']),
        ['later', 'first'],
      );
      await vault.upsert(macau);
      expect(
        (await vault.loadCalls(macau.e164)).single['id'],
        'waiting-for-account',
      );
      await vault.saveMessage(hongKong.e164, {'messageId': 'live', 'time': 3});
      expect((await vault.loadMessages(hongKong.e164)).length, 3);
      expect((await Vault().loadMessages(hongKong.e164)).length, 3);
    },
  );

  test(
    'migration and later incoming messages retain histories beyond old limit',
    () async {
      SharedPreferences.setMockInitialValues({
        'rinkx.accounts': accountsJson([hongKong]),
        'rinkx.messages.hk-id': jsonEncode([
          for (var i = 0; i < 600; i++) {'messageId': 'old-$i', 'time': i},
        ]),
      });
      final vault = Vault();
      expect((await vault.loadMessages(hongKong.e164)).length, 600);
      await vault.saveMessage(hongKong.e164, {'messageId': 'new', 'time': 601});
      expect((await vault.loadMessages(hongKong.e164)).length, 601);
    },
  );

  test(
    'bulk import preserves distinct country identities and incomplete snapshot metadata',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.upsert(
        hongKong.copyWith(
          jochenUrl: 'https://fixture.invalid',
          pendingJochenSync: true,
        ),
      );
      expect(
        await vault.importJson(
          jsonEncode({
            'accounts': [hongKong.toJson(), macau.toJson()],
          }),
        ),
        2,
      );
      expect((await vault.loadAll()).map((a) => a.e164), [
        hongKong.e164,
        macau.e164,
      ]);
      await vault.importJson(
        jsonEncode({
          'mobile': hongKong.mobile,
          'country_code': '852',
          'label': 'Renamed',
        }),
      );
      final restored = (await vault.loadAll()).first;
      expect(restored.httpToken, hongKong.httpToken);
      expect(restored.label, 'Renamed');
      expect(restored.jochenUrl, 'https://fixture.invalid');
      expect(restored.pendingJochenSync, true);
      expect((await vault.active())!.e164, hongKong.e164);
    },
  );

  test(
    'overlapping history and live SMS writes retain both deliveries',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await Future.wait([
        vault.saveMessages('account-a', [
          {'messageId': 'history', 'sentTime': 1},
        ]),
        vault.saveMessage('account-a', {'messageId': 'live', 'sentTime': 2}),
      ]);
      expect(
        (await vault.loadMessages('account-a')).map((row) => row['messageId']),
        ['live', 'history'],
      );
    },
  );

  test('persists a supported locale', () async {
    SharedPreferences.setMockInitialValues({});
    final vault = Vault();

    await vault.saveLocale('zh');

    expect(await vault.loadLocale(), 'zh');
  });

  test('stores outgoing call history per account with newest first', () async {
    SharedPreferences.setMockInitialValues({});
    final vault = Vault();

    await vault.saveOutgoingCall('account-a', '+8613800100186');
    await vault.saveOutgoingCall('account-a', '+8613912345678');

    final calls = await vault.loadCalls('account-a');
    expect(calls.map((call) => call['number']), [
      '+8613912345678',
      '+8613800100186',
    ]);
    expect(await vault.loadCalls('account-b'), isEmpty);
  });

  test(
    'new calls win equal timestamps and repeated reads keep their order',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      await vault.saveCall('account-a', {
        'id': 'first',
        'time': 1000,
        'number': '+85260000001',
      });
      await vault.saveCall('account-a', {
        'id': 'second',
        'time': 1000,
        'number': '+85260000002',
      });
      expect((await vault.loadCalls('account-a')).map((r) => r['id']), [
        'second',
        'first',
      ]);
      expect((await vault.loadCalls('account-a')).map((r) => r['id']), [
        'second',
        'first',
      ]);
    },
  );

  test('persists expired login state', () async {
    SharedPreferences.setMockInitialValues({});
    final vault = Vault();
    const account = SavedAccount(
      mobile: '13800138000',
      countryCode: '86',
      httpToken: 'expired',
      loginExpired: true,
    );

    await vault.saveAll([account]);

    expect((await vault.loadAll()).single.loginExpired, isTrue);
  });

  test(
    'credential refresh preserves the selected account and metadata',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      const first = SavedAccount(
        mobile: 'account-a',
        countryCode: '86',
        httpToken: 'http-a',
        phoneLoginToken: 'old-router-token',
        label: 'First account',
        csForward: '2',
      );
      const selected = SavedAccount(
        mobile: 'account-b',
        countryCode: '86',
        httpToken: 'http-b',
      );
      await vault.saveAll([first, selected]);
      await vault.setActive(selected.mobile);

      expect(
        await vault.updatePhoneLoginToken(first.mobile, 'fresh-router-token'),
        isTrue,
      );

      expect((await vault.active())!.mobile, selected.mobile);
      final accounts = await vault.loadAll();
      expect(
        accounts.first.toJson(),
        first.copyWith(phoneLoginToken: 'fresh-router-token').toJson(),
      );
      expect(accounts.last.toJson(), selected.toJson());
    },
  );

  test(
    'credential refresh preserves every account Jochen association',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      const first = SavedAccount(
        mobile: 'account-a',
        countryCode: '86',
        httpToken: 'http-a',
        jochenUrl: 'https://first.example',
        pendingJochenSync: true,
      );
      const second = SavedAccount(
        mobile: 'account-b',
        countryCode: '86',
        httpToken: 'http-b',
        jochenUrl: 'https://second.example',
      );
      await vault.saveAll([first, second]);
      await vault.setActive(second.mobile);

      expect(await vault.updatePhoneLoginToken(first.mobile, 'fresh'), isTrue);

      final stored = await vault.loadAll();
      expect(
        stored.first.toJson(includeLocalState: true),
        first
            .copyWith(phoneLoginToken: 'fresh')
            .toJson(includeLocalState: true),
      );
      expect(
        stored.last.toJson(includeLocalState: true),
        second.toJson(includeLocalState: true),
      );
      expect((await vault.active())!.mobile, second.mobile);
    },
  );

  test('a late credential refresh cannot restore a removed account', () async {
    SharedPreferences.setMockInitialValues({});
    final vault = Vault();
    const account = SavedAccount(
      mobile: 'account-a',
      countryCode: '86',
      httpToken: 'http-a',
    );
    await vault.upsert(account);
    await vault.remove(account.mobile);

    expect(
      await vault.updatePhoneLoginToken(account.mobile, 'late-router-token'),
      isFalse,
    );
    expect(await vault.loadAll(), isEmpty);
    expect(await vault.active(), isNull);
  });

  test(
    'missed-call replay deduplicates by server ID and keeps original order',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      final older = <String, dynamic>{
        'id': 'local-id',
        'serverCallId': 'server-a',
        'number': '+8613800138000',
        'time': 1000,
        'status': 'missed',
      };
      final newer = <String, dynamic>{
        ...older,
        'id': 'second-local-id',
        'serverCallId': 'server-b',
        'time': 2000,
      };
      await vault.saveCall('account-a', newer);
      await vault.saveCall('account-a', older);
      await vault.saveCall('account-a', {...older, 'id': 'replayed-id'});

      final calls = await vault.loadCalls('account-a');
      expect(calls.map((call) => call['serverCallId']), [
        'server-b',
        'server-a',
      ]);
      expect(calls.last['id'], 'local-id');
      expect(await vault.loadCalls('account-b'), isEmpty);
      await vault.saveCall('account-b', older);
      expect(await vault.loadCalls('account-a'), calls);
      expect(await vault.loadCalls('account-b'), [older]);
    },
  );

  test(
    'missed-call replay preserves an answered call and its recording',
    () async {
      SharedPreferences.setMockInitialValues({});
      final vault = Vault();
      final answered = <String, dynamic>{
        'id': 'local-id',
        'serverCallId': 'server-a',
        'number': '+8613800138000',
        'time': 1000,
        'connectedTime': 2000,
        'endTime': 12000,
        'duration': 10,
        'status': 'completed',
        'recordingPath': '/recordings/call.wav',
      };
      await vault.saveCall('account-a', answered);

      final saved = await vault.saveCall('account-a', {
        'id': 'missed:server-a',
        'serverCallId': 'server-a',
        'number': '+8613800138000',
        'time': 1000,
        'status': 'missed',
        'duration': 0,
      });

      expect(saved, [answered]);
      expect(await vault.loadCalls('account-a'), [answered]);
    },
  );

  test('derives a stable opaque device ID from E.164', () {
    final vault = Vault();

    final first = vault.stableDeviceId('+8613800138000');

    expect(vault.stableDeviceId('+8613800138000'), first);
    expect(vault.stableDeviceId('+8613800138001'), isNot(first));
    expect(
      first,
      matches(RegExp(r'^[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}$')),
    );
  });

  test('hashes login passwords with the official salt', () {
    expect(loginPasswordHash('secret123'), '955d74b8c4e8bca46133edc812fdcbf1');
  });

  test('normalizes dial numbers like the official client', () {
    expect(normalizeDialNumber('13800100186'), '+8613800100186');
    expect(normalizeDialNumber('008613800100186'), '+8613800100186');
    expect(normalizeDialNumber('8613800100186'), '+8613800100186');
    expect(normalizeDialNumber('+8613800100186'), '+8613800100186');
    expect(normalizeDialNumber('013800100186'), '+8613800100186');
  });
}
