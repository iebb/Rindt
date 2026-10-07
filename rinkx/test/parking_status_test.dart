import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/api/client.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/session/vault.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://jochen.example';
const _account = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'synthetic-http-token',
  accountId: 'first-account',
  deviceId: 'original-device',
  jochenUrl: _url,
  csForward: '2',
);

class _ParkingClient extends CloudClient {
  final queries = <String>[];
  final writes = <String>[];
  Map<String, dynamic> callStatus = {'cs_forward': '1'};
  Map<String, dynamic> showPhone = {};
  Future<Map<String, dynamic>>? pending;
  final requested = Completer<void>();
  bool failQueries = false;

  @override
  Future<Map<String, dynamic>> getCallStatus(String deviceId) async {
    queries.add('getCallStatus:$deviceId');
    if (!requested.isCompleted) requested.complete();
    if (failQueries) throw ApiException('network_error', 'offline');
    return pending ?? callStatus;
  }

  @override
  Future<Map<String, dynamic>> getShowPhoneInfo() async {
    queries.add('getShowPhoneInfo');
    if (failQueries) throw ApiException('network_error', 'offline');
    return showPhone;
  }

  @override
  Future<Map<String, dynamic>> setVoip(String state, String deviceId) async {
    writes.add('$state:$deviceId');
    return {};
  }

  @override
  Future<Map<String, dynamic>> openVoipStatus() async {
    writes.add('openVoipStatus');
    return {};
  }
}

class _ParkingState extends AppState {
  _ParkingState(this.client, {super.vault});
  final _ParkingClient client;

  @override
  CloudClient createAccountClient(SavedAccount account) {
    client.token = account.httpToken;
    return client;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'getBackend' => {
          'url': _url,
          'token': 'synthetic-pairing-token',
          'deviceId': 'phone',
          'accounts': [_account.e164],
          'connected': true,
          'connectionState': 'connected',
          'notificationAuthorization': 'authorized',
        },
        'login' => {'loggedIn': true, 'status': 'online'},
        'syncSmsAccounts' => {'capacity': 100},
        _ => null,
      };
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<_ParkingState> loaded(_ParkingClient client) async {
    final state = _ParkingState(client);
    await state.ready;
    state.accounts = [_account];
    state.current = _account;
    state.api.token = _account.httpToken;
    await state.vault.saveAll(state.accounts);
    await state.vault.setActive(_account.mobile);
    return state;
  }

  test(
    'cold start reads upstream hosting state for a Jochen account without enabling it',
    () async {
      final vault = Vault();
      await vault.saveAll([_account]);
      await vault.setActive(_account.mobile);
      final client = _ParkingClient();
      final state = _ParkingState(client, vault: vault);
      await state.ready;
      expect(state.current!.parkingOn, false);
      expect((await vault.loadAll()).single.csForward, '1');
      expect(client.queries, ['getCallStatus:original-device']);
      expect(client.writes, isEmpty);
      state.dispose();
    },
  );

  test(
    'resuming refreshes hosting display without interrupting the route',
    () async {
      final client = _ParkingClient();
      final state = await loaded(client);
      state.voice.loggedIn = true;
      state.voice.status = 'online';
      calls.clear();
      state.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await client.requested.future;
      await state.refreshParkingStatus();
      expect(state.current!.parkingOn, false);
      expect(state.callStatus['cs_forward'], '1');
      expect(state.voice.loggedIn, true);
      expect(calls, isEmpty);
      expect(client.writes, isEmpty);
      state.dispose();
    },
  );

  test(
    'missing device ID uses the read-only fallback without creating a new identity',
    () async {
      final client = _ParkingClient()..showPhone = {'cs_forward': '1'};
      final state = await loaded(client);
      state.current = _account.copyWith(deviceId: '');
      state.accounts = [state.current!];
      await state.refreshParkingStatus();
      expect(client.queries, ['getShowPhoneInfo']);
      expect(state.current!.deviceId, isEmpty);
      expect(state.current!.parkingOn, false);
      expect(client.writes, isEmpty);
      state.dispose();
    },
  );

  test(
    'all saved accounts refresh, and only an explicit user action enables hosting',
    () async {
      final client = _ParkingClient();
      final state = await loaded(client);
      state.accounts = [
        _account,
        const SavedAccount(
          mobile: '13900000002',
          countryCode: '86',
          httpToken: 'second-token',
          accountId: 'second-account',
          deviceId: 'second-device',
          jochenUrl: _url,
          csForward: '2',
        ),
      ];
      await state.refreshParkingStatus();
      expect(state.accounts.every((account) => !account.parkingOn), true);
      expect(client.queries, [
        'getCallStatus:original-device',
        'getCallStatus:second-device',
      ]);
      expect(client.writes, isEmpty);
      expect(await state.setForward(true), true);
      expect(state.current!.parkingOn, true);
      expect(client.writes, ['2:original-device']);
      state.dispose();
    },
  );

  test(
    'failed or unrecognized status keeps the last known hosting state',
    () async {
      final client = _ParkingClient()..failQueries = true;
      final state = await loaded(client);
      await state.refreshParkingStatus();
      expect(state.current!.parkingOn, true);
      client.failQueries = false;
      client.callStatus = {'cs_forward': 'unknown'};
      await state.refreshParkingStatus();
      expect(state.current!.parkingOn, true);
      expect(client.writes, isEmpty);
      state.dispose();
    },
  );

  test(
    'duplicate refreshes share one query and stale results cannot undo a manual change',
    () async {
      final response = Completer<Map<String, dynamic>>();
      final client = _ParkingClient()..pending = response.future;
      final state = await loaded(client);
      final first = state.refreshParkingStatus();
      final second = state.refreshParkingStatus();
      expect(identical(first, second), true);
      expect(await state.setForward(false), true);
      response.complete({'cs_forward': '2'});
      await first;
      expect(state.current!.parkingOn, false);
      expect((await state.vault.loadAll()).single.csForward, '1');
      expect(client.queries, ['getCallStatus:original-device']);
      expect(client.writes, ['1:original-device']);
      state.dispose();
    },
  );

  test(
    'a late result cannot update replaced credentials or a disposed state',
    () async {
      final response = Completer<Map<String, dynamic>>();
      final client = _ParkingClient()..pending = response.future;
      final state = await loaded(client);
      final refresh = state.refreshParkingStatus();
      state.current = _account.copyWith(httpToken: 'new-token');
      state.accounts = [state.current!];
      response.complete({'cs_forward': '1'});
      await refresh;
      expect(state.current!.parkingOn, true);
      final afterDispose = Completer<Map<String, dynamic>>();
      client.pending = afterDispose.future;
      final refreshAfterDispose = state.refreshParkingStatus();
      state.dispose();
      afterDispose.complete({'cs_forward': '1'});
      await refreshAfterDispose;
      expect(client.writes, isEmpty);
    },
  );

  test(
    'Jochen reconnect and failure states disable calling and notify the UI',
    () async {
      final state = await loaded(_ParkingClient());
      state.voice.loggedIn = true;
      state.voice.status = 'online';
      expect(state.canDial, true);
      var changes = 0;
      state.addListener(() => changes++);
      for (final status in ['connecting', 'failed']) {
        state.iosBackend.updateStatus({
          'url': _url,
          'connected': false,
          'connectionState': status,
        });
        expect(state.routerStatusFor(_account).state, status);
        expect(state.canDial, false);
        expect(await state.dial('10086'), false);
      }
      expect(changes, 2);
      state.iosBackend.updateStatus({
        'url': _url,
        'connected': true,
        'connectionState': 'connected',
      });
      expect(state.canDial, true);
      expect(calls.where((c) => c.method == 'dial'), isEmpty);
      state.dispose();
    },
  );
}
