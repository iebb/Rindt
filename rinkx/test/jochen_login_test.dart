import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:rinkx/voice/ios_backend.dart';
import 'package:shared_preferences/shared_preferences.dart';

const serverUrl = 'https://jochen.example';
const serverAccount = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'server-http-token',
  accountId: 'account-one',
  deviceId: 'original-server-device',
  phoneUuid: 'original-server-device',
  sipPasswordEnc: 'server-sip-credential',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> nativeCalls;
  late Map<String, dynamic> nativeState;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    nativeCalls = [];
    nativeState = {'deviceId': 'test-device'};
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      switch (call.method) {
        case 'getBackend':
          return nativeState;
        case 'configureBackend':
          nativeState = {
            ...Map<String, dynamic>.from(call.arguments as Map),
            'connected': (call.arguments['url'] as String).isNotEmpty,
            'connectionState': 'connected',
          };
          return nativeState;
        case 'requestPushPermissions':
          nativeState = {...nativeState, 'notificationAuthorization': 'denied'};
          return nativeState;
        case 'claimMessagePresentation':
          return true;
        case 'login':
          return {'loggedIn': true, 'status': 'online'};
        case 'syncSmsAccounts':
          return {'capacity': 100};
        default:
          return null;
      }
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'selecting server accounts changes only this phone subscriptions',
    () async {
      final second = SavedAccount.fromJson({
        ...serverAccount.toJson(),
        'mobile': '13800000002',
        'user_id': '+8613800000002',
        'accountid': 'second',
      });
      final requests = <http.Request>[];
      final backend = IosBackend(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'accounts': [serverAccount.toJson(), second.toJson()],
            }),
            200,
          );
        }),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      await state.connectJochen(
        url: serverUrl,
        token: 'test-token',
        callkitEnabled: true,
        chooseNumbers: (accounts) async => {second.e164},
      );
      expect(state.accounts.map((a) => a.e164), [second.e164]);
      expect(nativeState['accounts'], [second.e164]);
      expect(requests.every((request) => request.method == 'GET'), true);
      state.dispose();
    },
  );

  test(
    'cancelling account selection leaves the existing server and accounts intact',
    () async {
      final second = SavedAccount.fromJson({
        ...serverAccount.toJson(),
        'mobile': '13800000002',
        'user_id': '+8613800000002',
      });
      final backend = IosBackend(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'accounts': [serverAccount.toJson(), second.toJson()],
            }),
            200,
          ),
        ),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      await expectLater(
        state.connectJochen(
          url: serverUrl,
          token: 'test-token',
          callkitEnabled: true,
          chooseNumbers: (_) async => null,
        ),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'operation_cancelled',
          ),
        ),
      );
      expect(state.accounts, isEmpty);
      expect(backend.configured, false);
      expect(nativeCalls.where((c) => c.method == 'configureBackend'), isEmpty);
      state.dispose();
    },
  );

  test(
    'Jochen login restores the account without direct login and keeps denied notifications separate',
    () async {
      final requests = <http.Request>[];
      final backend = IosBackend(
        client: MockClient((request) async {
          requests.add(request);
          expect(request.headers['Authorization'], 'Bearer pairing-token');
          expect(request.url.path, '/api/mobile/bootstrap');
          return http.Response(
            jsonEncode({
              'accounts': [serverAccount.toJson()],
            }),
            200,
          );
        }),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      await state.connectJochen(
        url: serverUrl,
        token: 'pairing-token',
        callkitEnabled: true,
      );
      expect(state.current!.httpToken, serverAccount.httpToken);
      expect(state.current!.deviceId, serverAccount.deviceId);
      expect(state.current!.jochenUrl, serverUrl);
      expect(backend.connected, isTrue);
      expect(backend.notificationsAllowed, isFalse);
      expect(requests.length, 1);
      final logins = nativeCalls.where((c) => c.method == 'login');
      expect(logins, isNotEmpty);
      expect(
        logins.every(
          (c) => c.arguments['password'] == '' && c.arguments['sipPwd'] == '',
        ),
        isTrue,
      );
      expect(
        nativeCalls.any((c) => c.method == 'requestPushPermissions'),
        isTrue,
      );
      expect((await state.vault.loadAll()).single.jochenUrl, serverUrl);
      await state.disconnectJochen();
      expect(await state.vault.loadAll(), isEmpty);
      expect(requests.length, 1);
      state.dispose();
    },
  );

  test(
    'lost upload response retains new credentials and does not restart competing direct login',
    () async {
      final backend = IosBackend(
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'accounts': [serverAccount.toJson()],
              }),
              200,
            );
          }
          final uploaded =
              (jsonDecode(request.body)['accounts'] as List).single;
          expect(uploaded['http_token'], 'new-http-token');
          expect(uploaded['device_id'], serverAccount.deviceId);
          expect(uploaded.containsKey('jochen_url'), isFalse);
          throw http.ClientException('lost upload response');
        }),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      final local = serverAccount.copyWith(
        httpToken: 'new-http-token',
        deviceId: 'phone-device',
      );
      state.accounts = [local];
      state.current = local;
      await state.vault.saveAll(state.accounts);
      await expectLater(
        state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
          upload: true,
        ),
        throwsA(isA<PlatformException>()),
      );
      final saved = (await state.vault.loadAll()).single;
      expect(saved.httpToken, 'new-http-token');
      expect(saved.pendingJochenSync, isTrue);
      expect(state.currentNeedsJochenSync, isTrue);
      expect(nativeCalls.where((c) => c.method == 'login'), isEmpty);
      state.dispose();
    },
  );

  for (final localBeforeConnection in [false, true]) {
    test(
      'empty server connects and accepts the first account, local before connection: $localBeforeConnection',
      () async {
        var remote = <SavedAccount>[];
        final requests = <http.Request>[];
        final backend = IosBackend(
          client: MockClient((request) async {
            requests.add(request);
            if (request.method == 'POST') {
              expect(request.url.path, '/api/mobile/accounts/import');
              final uploaded = jsonDecode(request.body)['accounts'] as List;
              expect(uploaded, hasLength(1));
              expect(uploaded.single['http_token'], serverAccount.httpToken);
              remote = [serverAccount];
            }
            return http.Response(
              jsonEncode({'accounts': remote.map((a) => a.toJson()).toList()}),
              200,
            );
          }),
        );
        final state = AppState(iosBackend: backend);
        await state.ready;
        if (localBeforeConnection) {
          state.accounts = [serverAccount];
          state.current = serverAccount;
          await state.vault.saveAll(state.accounts);
        }
        await state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
        );
        expect(backend.connected, true);
        expect(backend.accountNumbers, isEmpty);
        expect(state.current, localBeforeConnection ? serverAccount : isNull);
        expect(nativeCalls.where((c) => c.method == 'login'), isEmpty);
        if (!localBeforeConnection) {
          // Credentials obtained after pairing stay local until explicit upload.
          final local = serverAccount.copyWith(pendingJochenSync: true);
          state.accounts = [local];
          state.current = local;
          await state.vault.saveAll(state.accounts);
        }
        expect(state.accountsForJochenUpload(serverUrl), hasLength(1));
        await state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
          upload: true,
        );
        expect(requests.where((r) => r.method == 'POST'), hasLength(1));
        expect(state.current!.jochenUrl, serverUrl);
        expect(state.current!.pendingJochenSync, false);
        expect(backend.accountNumbers, [serverAccount.e164]);
        expect((await state.vault.active())!.e164, serverAccount.e164);
        final login = nativeCalls.lastWhere((c) => c.method == 'login');
        expect(login.arguments['password'], '');
        expect(login.arguments['sipPwd'], '');
        state.dispose();
      },
    );
  }

  for (final keepPending in [false, true]) {
    test(
      'syncing after the last server account is deleted keeps pairing and pending accounts: $keepPending',
      () async {
        var remote = [serverAccount];
        final backend = IosBackend(
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({'accounts': remote.map((a) => a.toJson()).toList()}),
              200,
            ),
          ),
        );
        final state = AppState(iosBackend: backend);
        await state.ready;
        await state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
        );
        const pending = SavedAccount(
          mobile: '13900000002',
          countryCode: '86',
          httpToken: 'new-local-token',
          sipPasswordEnc: 'new-local-sip',
          pendingJochenSync: true,
        );
        if (keepPending) {
          state.accounts.add(pending);
          state.current = pending;
        }
        state.records = [
          {'messageId': 'old-message'},
        ];
        state.callHistory = [
          {'id': 'old-call'},
        ];
        await state.vault.saveAll(state.accounts);
        remote = [];
        nativeCalls.clear();
        await state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
        );
        expect(backend.configured, true);
        expect(backend.connected, true);
        expect(backend.accountNumbers, isEmpty);
        expect(state.accounts, keepPending ? [pending] : isEmpty);
        expect(state.current, keepPending ? pending : isNull);
        expect(state.api.token, keepPending ? pending.httpToken : isNull);
        expect(await state.vault.active(), keepPending ? isNotNull : isNull);
        expect(state.records, isEmpty);
        expect(state.callHistory, isEmpty);
        expect(nativeCalls.where((c) => c.method == 'login'), isEmpty);
        expect(
          nativeCalls
              .lastWhere((c) => c.method == 'syncBackendAccounts')
              .arguments['accounts'],
          isEmpty,
        );
        state.dispose();
      },
    );
  }

  test(
    'merging server accounts retains unsynced local credentials and unrelated numbers',
    () {
      final pending = serverAccount.copyWith(
        httpToken: 'new-http-token',
        jochenUrl: serverUrl,
        pendingJochenSync: true,
      );
      const unrelated = SavedAccount(
        mobile: '13900000002',
        countryCode: '86',
        httpToken: 'local-token',
      );
      final kept = mergeJochenAccounts(
        [pending, unrelated],
        [serverAccount],
        serverUrl,
      );
      expect(
        kept.firstWhere((a) => a.e164 == pending.e164).httpToken,
        'new-http-token',
      );
      expect(kept.any((a) => a.e164 == unrelated.e164), isTrue);
      expect(
        mergeJochenAccounts([pending], [], serverUrl).single.httpToken,
        'new-http-token',
      );
      expect(
        mergeJochenAccounts(
          [pending.copyWith(jochenUrl: '')],
          [serverAccount],
          serverUrl,
        ).single.httpToken,
        'new-http-token',
      );
      final synced = mergeJochenAccounts(
        [pending],
        [pending],
        serverUrl,
        uploaded: {pending.e164},
      );
      expect(synced.single.pendingJochenSync, isFalse);
      expect(
        mergeJochenAccounts([], [
          serverAccount.copyWith(httpToken: ''),
        ], serverUrl).single.loginExpired,
        isTrue,
      );
    },
  );

  test(
    'saving same-server settings keeps removed accounts and active selection unchanged',
    () async {
      final requests = <http.Request>[];
      final backend = IosBackend(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'accounts': [serverAccount.toJson()],
            }),
            200,
          );
        }),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      nativeState = {
        'url': serverUrl,
        'token': 'pairing-token',
        'deviceId': 'test-device',
        'accounts': [serverAccount.e164, '+8613900000002'],
        'connected': true,
        'callkitEnabled': true,
      };
      await backend.refresh();
      final kept = serverAccount.copyWith(jochenUrl: serverUrl);
      state.accounts = [kept];
      state.current = kept;
      await state.vault.saveAll(state.accounts);
      await state.saveJochenSettings(
        url: serverUrl,
        token: 'new-pairing-token',
        callkitEnabled: false,
      );
      expect(requests, isEmpty);
      expect(state.accounts.map((a) => a.e164), [kept.e164]);
      expect(state.current, same(kept));
      final configured = nativeCalls.lastWhere(
        (call) => call.method == 'configureBackend',
      );
      expect(configured.arguments['accounts'], [kept.e164]);
      expect(configured.arguments['token'], 'new-pairing-token');
      expect(configured.arguments['callkitEnabled'], false);
      expect((await state.vault.loadAll()).single.e164, kept.e164);
      state.dispose();
    },
  );

  test(
    'server sync preserves known expiration until the credential changes',
    () {
      final expired = serverAccount.copyWith(
        jochenUrl: serverUrl,
        loginExpired: true,
      );
      expect(
        mergeJochenAccounts(
          [expired],
          [serverAccount],
          serverUrl,
        ).single.loginExpired,
        true,
      );
      expect(
        mergeJochenAccounts(
          [expired],
          [serverAccount.copyWith(httpToken: 'new-token')],
          serverUrl,
        ).single.loginExpired,
        false,
      );
    },
  );

  test(
    'source and pending state persist locally but never enter account exports',
    () async {
      final vault = Vault();
      await vault.saveAll([
        serverAccount.copyWith(jochenUrl: serverUrl, pendingJochenSync: true),
      ]);
      final saved = (await vault.loadAll()).single;
      expect(saved.jochenUrl, serverUrl);
      expect(saved.pendingJochenSync, isTrue);
      final exported =
          jsonDecode(vault.exportJson([saved]))['accounts'][0] as Map;
      expect(exported.containsKey('jochen_url'), isFalse);
      expect(exported.containsKey('pending_jochen_sync'), isFalse);
    },
  );

  test(
    'failed upload of a new number preserves confirmed server subscriptions',
    () async {
      final backend = IosBackend(
        client: MockClient(
          (request) async => request.method == 'GET'
              ? http.Response(
                  jsonEncode({
                    'accounts': [serverAccount.toJson()],
                  }),
                  200,
                )
              : http.Response(jsonEncode({'code': 'call_in_progress'}), 409),
        ),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      nativeState = {
        'url': serverUrl,
        'token': 'pairing-token',
        'deviceId': 'test-device',
        'accounts': [serverAccount.e164],
        'connected': true,
      };
      await backend.refresh();
      const added = SavedAccount(
        mobile: '13900000002',
        countryCode: '86',
        httpToken: 'new-token',
        sipPasswordEnc: 'new-sip',
        pendingJochenSync: true,
      );
      state.accounts = [serverAccount.copyWith(jochenUrl: serverUrl), added];
      state.current = added;
      await state.vault.saveAll(state.accounts);
      await expectLater(
        state.connectJochen(
          url: serverUrl,
          token: 'pairing-token',
          callkitEnabled: true,
          upload: true,
        ),
        throwsA(isA<PlatformException>()),
      );
      final sync = nativeCalls.lastWhere(
        (c) => c.method == 'syncBackendAccounts',
      );
      expect(sync.arguments['accounts'], [serverAccount.e164]);
      expect(state.accounts.last.pendingJochenSync, isTrue);
      state.dispose();
    },
  );

  test(
    'viewing an account without HTTP credentials preserves voice and removing it updates subscriptions',
    () async {
      final backend = IosBackend(
        client: MockClient(
          (request) async => http.Response(
            jsonEncode({
              'accounts': [serverAccount.toJson()],
            }),
            200,
          ),
        ),
      );
      final state = AppState(iosBackend: backend);
      await state.ready;
      const other = SavedAccount(
        mobile: '13900000002',
        countryCode: '86',
        httpToken: '',
        jochenUrl: serverUrl,
        loginExpired: true,
      );
      state.accounts = [serverAccount.copyWith(jochenUrl: serverUrl), other];
      state.current = state.accounts.first;
      await state.vault.saveAll(state.accounts);
      nativeState = {
        'url': serverUrl,
        'token': 'pairing-token',
        'deviceId': 'test-device',
        'accounts': state.accounts.map((a) => a.e164).toList(),
        'connected': true,
      };
      await backend.refresh();
      await state.switchAccount(other);
      expect(state.current?.e164, other.e164);
      expect(nativeCalls.where((c) => c.method == 'login'), isEmpty);
      expect(nativeCalls.where((c) => c.method == 'logout'), isEmpty);
      await state.logout();
      expect(
        nativeCalls
            .lastWhere((c) => c.method == 'syncBackendAccounts')
            .arguments['accounts'],
        [serverAccount.e164],
      );
      state.dispose();
    },
  );
  test(
    'iOS message bursts claim banners only as each becomes visible',
    () async {
      final state = AppState();
      await state.ready;
      state.accounts = [serverAccount];
      state.current = serverAccount;
      for (final id in ['first', 'second']) {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('smsMessage', {
              'messageId': id,
              'text': id,
              'accountKey': serverAccount.e164,
              'deliveryId': 'delivery-$id',
            }),
          ),
          (_) {},
        );
      }
      await Future<void>.delayed(Duration.zero);
      List<String> claims() => nativeCalls
          .where((c) => c.method == 'claimMessagePresentation')
          .map((c) => c.arguments['messageId'] as String)
          .toList();
      expect(state.toast?['messageId'], 'first');
      expect(claims(), ['first']);
      state.dismissToast();
      await Future<void>.delayed(Duration.zero);
      expect(state.toast?['messageId'], 'second');
      expect(claims(), ['first', 'second']);
      state.dispose();
    },
  );
}
