import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../protocol/justalk.dart';

class RouterAccountStatus {
  const RouterAccountStatus(this.state, {this.detail = ''});

  final String state;
  final String detail;

  bool get online => state == 'online';
}

/// Voice session over Justalk Router (not IETF SIP on :10900).
class RouterSession {
  RouterSession() {
    _native.setMethodCallHandler(_onNativeMethod);
  }

  static const _native = MethodChannel('rinkx/voice');

  bool loggedIn = false;
  String status = 'idle';
  String? lastError;
  int smsOnlineAccounts = 0;
  int? callId;
  String callState = 'idle';
  String callNumber = '';
  String? recordingPath;
  bool recording = false;
  bool muted = false;
  bool speaker = false;
  final _callClock = Stopwatch();
  final Map<String, RouterAccountStatus> accountStatuses = {};
  String _activeAccountKey = '';
  String _historyAccountKey = '';
  int _loginGeneration = 0;
  Map<String, dynamic>? _activeCallRecord;
  final _callRecords = StreamController<Map<String, dynamic>>.broadcast();
  final _messages = StreamController<Map<String, dynamic>>.broadcast();
  final _changes = StreamController<void>.broadcast();

  Stream<Map<String, dynamic>> get messages => _messages.stream;
  Stream<void> get changes => _changes.stream;
  Stream<Map<String, dynamic>> get callRecords => _callRecords.stream;
  bool get inCall => callId != null && callState != 'ended';
  bool get connectedCall => inCall && callState == 'connected';
  bool get incomingCall => inCall && callState == 'incoming';
  Duration get callDuration => _callClock.elapsed;
  bool answering = false;

  Future<dynamic> _onNativeMethod(MethodCall call) async {
    if (call.method == 'smsMessage' && call.arguments is Map) {
      _messages.add(Map<String, dynamic>.from(call.arguments as Map));
    } else if (call.method == 'missedCall' && call.arguments is Map) {
      _callRecords.add(Map<String, dynamic>.from(call.arguments as Map));
    } else if (call.method == 'accountStatus' && call.arguments is Map) {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      final accountKey = '${event['accountKey'] ?? ''}';
      final state = '${event['state'] ?? 'offline'}';
      final detail = '${event['detail'] ?? ''}';
      if (accountKey == _activeAccountKey) {
        loggedIn = state == 'online';
        status = state;
        if (!loggedIn && detail.isNotEmpty) lastError = detail;
      }
      updateAccountStatus(accountKey, state, detail: detail);
    } else if (call.method == 'callState' && call.arguments is Map) {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      callState = '${event['state'] ?? callState}';
      if (callState == 'incoming') lastError = null;
      callNumber = '${event['number'] ?? callNumber}'.trim().isEmpty
          ? callNumber
          : '${event['number']}'.trim();
      final rawId = event['callId'];
      callId = rawId is int ? rawId : int.tryParse('$rawId');
      if (connectedCall) _callClock.start();
      recordingPath = '${event['recordingPath'] ?? ''}'.trim().isEmpty
          ? recordingPath
          : '${event['recordingPath']}';
      recording = event['recording'] == true;
      muted = event['muted'] == true;
      speaker = event['speaker'] == true;
      final error = '${event['error'] ?? ''}'.trim();
      if (error.isNotEmpty || callState == 'ended') {
        lastError = error.isEmpty ? null : error;
      }
      if (callState == 'ended') {
        _callClock.stop();
        callId = null;
      }
      _updateCallRecord(serverCallId: '${event['serverCallId'] ?? ''}');
      _changes.add(null);
    }
  }

  void _updateCallRecord({String serverCallId = ''}) {
    final starting = _activeCallRecord == null;
    if (starting) {
      if (!inCall) return;
      _callClock
        ..stop()
        ..reset();
      if (connectedCall) _callClock.start();
      _activeCallRecord = {
        'id': const Uuid().v4(),
        'accountKey': _historyAccountKey,
        'number': callNumber,
        'direction': incomingCall ? 'incoming' : 'outgoing',
        'time': DateTime.now().millisecondsSinceEpoch,
        'status': 'ongoing',
      };
    }
    final record = _activeCallRecord!;
    final receivedServerId =
        serverCallId.isNotEmpty && record['serverCallId'] != serverCallId;
    if (receivedServerId) record['serverCallId'] = serverCallId;
    record['number'] = callNumber;
    final justConnected = connectedCall && record['connectedTime'] == null;
    if (justConnected) {
      record['connectedTime'] = DateTime.now().millisecondsSinceEpoch;
    }
    if (!inCall) {
      record['endTime'] = DateTime.now().millisecondsSinceEpoch;
      record['duration'] = _callClock.elapsed.inSeconds;
      record['status'] = record['connectedTime'] == null
          ? (record['direction'] == 'incoming' ? 'missed' : 'notConnected')
          : 'completed';
      _callRecords.add(Map<String, dynamic>.from(record));
      _activeCallRecord = null;
    } else if (starting || justConnected || receivedServerId) {
      _callRecords.add(Map<String, dynamic>.from(record));
    }
  }

  Future<String> _rootDer() async {
    final pem = await rootBundle.loadString(Justalk.caAsset);
    return pem
        .replaceAll('-----BEGIN CERTIFICATE-----', '')
        .replaceAll('-----END CERTIFICATE-----', '')
        .replaceAll(RegExp(r'\s'), '');
  }

  Map<String, String> registerMap({
    required String e164,
    required String sipPwd,
  }) => {
    'AuthnamePrefix': Justalk.authnamePrefix,
    'ChannelId': Justalk.channelId,
    'DeleteIntCode': Justalk.deleteIntCode,
    'SipNumber': e164,
    'SipPwd': sipPwd,
    'SipFlag': Justalk.sipFlag,
  };

  Future<bool> login({
    required String e164,
    required String csbToken,
    required String sipPwd,
    required String accountKey,
    String? historyAccountKey,
    bool registerGateway = true,
  }) async {
    final generation = ++_loginGeneration;
    _activeAccountKey = accountKey;
    _historyAccountKey = historyAccountKey ?? accountKey;
    status = 'connecting';
    lastError = null;
    updateAccountStatus(accountKey, 'connecting');
    try {
      final rootDer = await _rootDer();
      if (generation != _loginGeneration) return false;
      final result = await _native.invokeMapMethod<String, dynamic>('login', {
        'e164': e164,
        'password': csbToken,
        'sipPwd': sipPwd,
        'rootDer': rootDer,
        'accountKey': accountKey,
        'registerGateway': registerGateway,
      });
      if (generation != _loginGeneration) return false;
      loggedIn = result?['loggedIn'] == true;
      status = '${result?['status'] ?? (loggedIn ? 'registered' : 'failed')}';
      updateAccountStatus(
        accountKey,
        loggedIn ? 'online' : 'failed',
        detail: loggedIn ? '' : status,
      );
      return loggedIn;
    } on PlatformException catch (error) {
      if (generation != _loginGeneration) return false;
      loggedIn = false;
      status = 'failed';
      lastError = error.message ?? error.code;
      updateAccountStatus(accountKey, 'failed', detail: lastError ?? '');
      return false;
    } catch (error) {
      if (generation != _loginGeneration) return false;
      loggedIn = false;
      status = 'failed';
      lastError = '$error';
      updateAccountStatus(accountKey, 'failed', detail: lastError ?? '');
      return false;
    }
  }

  Future<void> startBackgroundSession() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    await _native.invokeMethod<void>('startBackgroundSession');
  }

  Future<void> setBackgroundStatus(String state) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    await _native.invokeMethod<void>('backgroundStatus', {'state': state});
  }

  Future<void> syncSmsAccounts(List<Map<String, String>> accounts) async {
    try {
      final rootDer = await _rootDer();
      final registrations = accounts
          .map((account) => {...account, 'rootDer': rootDer})
          .toList();
      final result = await _native.invokeMapMethod<String, dynamic>(
        'syncSmsAccounts',
        {'accounts': registrations},
      );
      final capacity = result?['capacity'] as int? ?? registrations.length;
      for (var index = capacity; index < registrations.length; index++) {
        updateAccountStatus(
          registrations[index]['accountKey'] ?? '',
          'failed',
          detail: 'Background account limit reached',
        );
      }
      _changes.add(null);
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<bool> dial(String number, {String displayName = ''}) async {
    lastError = null;
    try {
      final result = await _native.invokeMapMethod<String, dynamic>('dial', {
        'number': number,
        'displayName': displayName,
      });
      callId = result?['callId'] as int?;
      callState = '${result?['state'] ?? 'dialing'}';
      callNumber = number;
      _updateCallRecord();
      _changes.add(null);
      return callId != null;
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
      return false;
    }
  }

  Future<Map<String, String>> deviceInfo() async {
    final result = await _native.invokeMapMethod<String, dynamic>('deviceInfo');
    return result?.map((key, value) => MapEntry(key, '$value')) ?? const {};
  }

  Future<void> hangup() async {
    try {
      await _native.invokeMethod<void>('hangup');
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> answer() async {
    if (!incomingCall || answering) return;
    answering = true;
    lastError = null;
    _changes.add(null);
    try {
      await _native.invokeMethod<void>('answer');
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
    } finally {
      answering = false;
      _changes.add(null);
    }
  }

  Future<bool> startRecording() async {
    try {
      recordingPath = await _native.invokeMethod<String>('startRecording');
      recording = recordingPath != null;
      _changes.add(null);
      return recording;
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
      return false;
    }
  }

  Future<void> stopRecording() async {
    try {
      recordingPath =
          await _native.invokeMethod<String>('stopRecording') ?? recordingPath;
      recording = false;
      _changes.add(null);
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> setMuted(bool value) async {
    try {
      muted =
          await _native.invokeMethod<bool>('setMuted', {'muted': value}) ??
          value;
      _changes.add(null);
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> setSpeaker(bool value) async {
    try {
      speaker =
          await _native.invokeMethod<bool>('setSpeaker', {'speaker': value}) ??
          value;
      _changes.add(null);
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> sendDtmf(String digit) async {
    try {
      await _native.invokeMethod<void>('sendDtmf', {'digit': digit});
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> logout() async {
    _loginGeneration++;
    final accountKey = _activeAccountKey;
    try {
      await _native.invokeMethod<void>('logout');
    } on PlatformException {
      // The native engine may already be stopped.
    }
    loggedIn = false;
    status = 'idle';
    callId = null;
    callState = 'idle';
    _callClock.stop();
    _updateCallRecord();
    _callClock.reset();
    recording = false;
    muted = false;
    speaker = false;
    _activeAccountKey = '';
    _historyAccountKey = '';
    if (accountKey.isNotEmpty) updateAccountStatus(accountKey, 'offline');
  }

  void updateAccountStatus(
    String accountKey,
    String state, {
    String detail = '',
  }) {
    if (accountKey.isEmpty) return;
    accountStatuses[accountKey] = RouterAccountStatus(state, detail: detail);
    smsOnlineAccounts = accountStatuses.values
        .where((item) => item.online)
        .length;
    _changes.add(null);
  }

  Future<void> dispose() async {
    _loginGeneration++;
    _native.setMethodCallHandler(null);
    await _messages.close();
    await _callRecords.close();
    await _changes.close();
  }
}
