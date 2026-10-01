import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'queued SMS events preserve both messages and suppress duplicate/history toasts',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('rinkx/voice');
      messenger.setMockMethodCallHandler(channel, (_) async => {'capacity': 0});
      final state = AppState();
      await tester.pump();
      const account = SavedAccount(
        mobile: '13800000001',
        countryCode: '86',
        httpToken: '',
        accountId: 'local-account',
      );
      state.accounts = [account];
      state.current = account;
      Future<void> incoming(String id, {String source = 'live'}) =>
          messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('smsMessage', {
                'messageId': id,
                'text': id,
                'accountKey': account.e164,
                'source': source,
                'sentTime': id == 'first' ? 1 : 2,
              }),
            ),
            (_) {},
          );
      await incoming('first');
      await incoming('second');
      await tester.pump();
      expect((await state.vault.loadMessages('local-account')).length, 2);
      state.dismissToast();
      await incoming('first');
      await incoming('history', source: 'history');
      await tester.pump();
      expect(state.toast, isNull);
      expect((await state.vault.loadMessages('local-account')).length, 3);
      await tester.pump(const Duration(seconds: 4));
      state.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    },
  );
}
