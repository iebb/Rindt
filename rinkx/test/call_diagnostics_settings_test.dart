import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/app_state.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:rinkx/models/account.dart';
import 'package:rinkx/ui/call_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _account = SavedAccount(
  mobile: '13800000001',
  countryCode: '86',
  httpToken: 'fixture-token',
);

class _State extends AppState {
  @override
  Future<void> bootstrap() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rinkx/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Map<String, dynamic> status;
  Future<Map<String, dynamic>>? loading;
  Future<Map<String, dynamic>>? saving;
  bool failLoad = false;
  bool failExport = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    status = {'enabled': false, 'callCount': 0, 'updatedAt': 0};
    loading = null;
    saving = null;
    failLoad = false;
    failExport = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getCallDiagnostics':
          if (failLoad) throw PlatformException(code: 'unavailable');
          return loading ?? status;
        case 'setCallDiagnostics':
          if (saving != null) return saving;
          return status = {...status, 'enabled': call.arguments['enabled']};
        case 'shareCallDiagnostics':
          if (failExport) throw PlatformException(code: 'share_failed');
          return null;
        default:
          return null;
      }
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<_State> mount(WidgetTester tester, {_State? state}) async {
    state ??= _State();
    await state.ready;
    state.accounts = [_account];
    state.current = _account;
    addTearDown(state.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('zh'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: CallSettingsPage(state: state),
      ),
    );
    return state;
  }

  Finder diagnosticSwitch() => find.descendant(
    of: find.ancestor(
      of: find.text('通话诊断'),
      matching: find.byType(CupertinoListTile),
    ),
    matching: find.byType(CupertinoSwitch),
  );

  CupertinoListTile exportTile(WidgetTester tester) =>
      tester.widget<CupertinoListTile>(
        find.ancestor(
          of: find.text('导出诊断'),
          matching: find.byType(CupertinoListTile),
        ),
      );

  testWidgets(
    'diagnostics stays off and disabled until loaded and changes only after saving',
    (tester) async {
      final response = Completer<Map<String, dynamic>>();
      loading = response.future;
      await mount(tester);
      var toggle = tester.widget<CupertinoSwitch>(diagnosticSwitch());
      expect(toggle.value, isFalse);
      expect(toggle.onChanged, isNull);
      expect(exportTile(tester).onTap, isNull);
      response.complete(status);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(diagnosticSwitch()).value, isFalse);
      await tester.tap(diagnosticSwitch());
      await tester.pumpAndSettle();
      toggle = tester.widget<CupertinoSwitch>(diagnosticSwitch());
      expect(toggle.value, isTrue);
      expect(
        calls
            .singleWhere((call) => call.method == 'setCallDiagnostics')
            .arguments,
        {'enabled': true},
      );
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'failed diagnostic save leaves the confirmed switch state unchanged',
    (tester) async {
      await mount(tester);
      await tester.pumpAndSettle();
      final response = Completer<Map<String, dynamic>>();
      saving = response.future;
      await tester.tap(diagnosticSwitch());
      await tester.pump();
      var toggle = tester.widget<CupertinoSwitch>(diagnosticSwitch());
      expect(toggle.value, isFalse);
      expect(toggle.onChanged, isNull);
      response.completeError(PlatformException(code: 'write_failed'));
      await tester.pumpAndSettle();
      toggle = tester.widget<CupertinoSwitch>(diagnosticSwitch());
      expect(toggle.value, isFalse);
      expect(toggle.onChanged, isNotNull);
      expect(find.text('诊断设置未保存，请重试'), findsOneWidget);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'existing diagnostics can be exported after collection is disabled',
    (tester) async {
      status = {'enabled': false, 'callCount': 2, 'updatedAt': 1000};
      await mount(tester);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(diagnosticSwitch()).value, isFalse);
      expect(exportTile(tester).onTap, isNotNull);
      await tester.tap(find.text('导出诊断'));
      await tester.pumpAndSettle();
      expect(
        calls.where((call) => call.method == 'shareCallDiagnostics'),
        hasLength(1),
      );
      expect(
        calls.where((call) => call.method == 'setCallDiagnostics'),
        isEmpty,
      );
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  for (final activity in ['call', 'preparing']) {
    testWidgets(
      '$activity disables diagnostic changes and export',
      (tester) async {
        status = {'enabled': true, 'callCount': 1, 'updatedAt': 1000};
        final state = _State();
        if (activity == 'call') {
          state.voice.callId = 1;
          state.voice.callState = 'connected';
        } else {
          state.iosBackend.updateStatus({'preparingAccount': _account.e164});
        }
        await mount(tester, state: state);
        await tester.pumpAndSettle();
        final toggle = tester.widget<CupertinoSwitch>(diagnosticSwitch());
        expect(toggle.value, isTrue);
        expect(toggle.onChanged, isNull);
        expect(exportTile(tester).onTap, isNull);
        expect(
          calls.where((call) => call.method == 'setCallDiagnostics'),
          isEmpty,
        );
        expect(
          calls.where((call) => call.method == 'shareCallDiagnostics'),
          isEmpty,
        );
      },
      variant: TargetPlatformVariant({TargetPlatform.iOS}),
    );
  }

  testWidgets(
    'a call ending while settings is open refreshes the available report',
    (tester) async {
      status = {'enabled': true, 'callCount': 0, 'updatedAt': 0};
      final state = await mount(tester);
      await tester.pumpAndSettle();
      expect(exportTile(tester).onTap, isNull);
      state.voice.callId = 1;
      state.voice.callState = 'connected';
      state.notifyListeners();
      await tester.pump();
      status = {'enabled': true, 'callCount': 1, 'updatedAt': 1000};
      state.voice.callId = null;
      state.voice.callState = 'ended';
      state.notifyListeners();
      await tester.pumpAndSettle();
      expect(exportTile(tester).onTap, isNotNull);
      expect(
        calls.where((call) => call.method == 'getCallDiagnostics'),
        hasLength(2),
      );
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'load errors show retry without enabling controls and export errors are visible',
    (tester) async {
      failLoad = true;
      await mount(tester);
      await tester.pumpAndSettle();
      expect(find.text('无法读取诊断状态，请重试'), findsOneWidget);
      expect(
        tester.widget<CupertinoSwitch>(diagnosticSwitch()).onChanged,
        isNull,
      );
      failLoad = false;
      status = {'enabled': false, 'callCount': 1, 'updatedAt': 1000};
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('无法读取诊断状态，请重试'), findsNothing);
      failExport = true;
      await tester.tap(find.text('导出诊断'));
      await tester.pumpAndSettle();
      expect(find.text('无法导出诊断，请重试'), findsOneWidget);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'Android does not show or request iOS diagnostics',
    (tester) async {
      await mount(tester);
      await tester.pumpAndSettle();
      expect(find.text('通话诊断'), findsNothing);
      expect(find.text('导出诊断'), findsNothing);
      expect(
        calls.where((call) => call.method.contains('Diagnostics')),
        isEmpty,
      );
    },
    variant: TargetPlatformVariant({TargetPlatform.android}),
  );
}
