import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/crypto/codec.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:rinkx/voice/dial_number.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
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
