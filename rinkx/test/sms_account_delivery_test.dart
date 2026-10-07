import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DelayedVault extends Vault {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<Map<String, dynamic>>> saveMessage(
    String accountKey,
    Map<String, dynamic> message,
  ) async {
    entered.complete();
    await release.future;
    return super.saveMessage(accountKey, message);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'an SMS being saved cannot replace the newly selected account inbox',
    () async {
      SharedPreferences.setMockInitialValues({});
      const channel = MethodChannel('rinkx/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => {'capacity': 0});
      final vault = _DelayedVault();
      final state = AppState(vault: vault);
      await state.ready;
      const first = SavedAccount(
        mobile: '13800000001',
        countryCode: '86',
        httpToken: '',
        accountId: 'first',
      );
      const second = SavedAccount(
        mobile: '13800000002',
        countryCode: '86',
        httpToken: '',
        accountId: 'second',
      );
      state.accounts = [first, second];
      state.current = first;
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('smsMessage', {
            'messageId': 'first-message',
            'accountKey': first.e164,
            'text': 'first inbox',
            'source': 'history',
          }),
        ),
        (_) {},
      );
      await vault.entered.future;
      state.current = second;
      state.records = [
        {'messageId': 'second-message'},
      ];
      vault.release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(state.records.single['messageId'], 'second-message');
      expect(
        (await vault.loadMessages(first.e164)).single['messageId'],
        'first-message',
      );
      state.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    },
  );
}
