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
