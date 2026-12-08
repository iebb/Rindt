import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../protocol/justalk.dart';
import 'recordings.dart';

class RouterAccountStatus {
  const RouterAccountStatus(
    this.state, {
    this.detail = '',
    this.authExpired = false,
    this.errorCode = '',
    this.owner = '',
  });

  final String state;
  final String detail;
  final bool authExpired;
  final String errorCode;
  final String owner;

  bool get online => state == 'online';
  bool get connecting =>
      state == 'connecting' ||
      state == 'registering' ||
      state == 'reconnecting';
  bool get failed =>
      state == 'failed' || (state == 'offline' && detail.isNotEmpty);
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
  bool systemIncomingPresentation = false;
  String callMediaMode = '';
  String callNumber = '';
  String? recordingPath;
  bool recording = false;
  DateTime? _recordingStartedAt;
  int recordingRevision = 0;
  String _callUUID = '';
  final List<String> _recordingIds = [];
  int _recordingRequest = 0;
  bool muted = false;
  bool speaker = false;
  bool speakerChanging = false;
  bool? speakerTarget;
  int _speakerRequest = 0;
  final _callClock = Stopwatch();
  final Map<String, RouterAccountStatus> accountStatuses = {};
  String _activeAccountKey = '';
  String _historyAccountKey = '';
  String _callAccountKey = '';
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
  bool get showInAppCall =>
      inCall &&
      !(systemIncomingPresentation &&
          (callState == 'incoming' || callState == 'connecting'));
  String get callAccountKey => _callAccountKey;
  String get activeAccountKey => _activeAccountKey;
  Duration get callDuration => _callClock.elapsed;
  Duration get recordingDuration {
    final startedAt = _recordingStartedAt;
    if (!recording || startedAt == null) return Duration.zero;
    final elapsed = DateTime.now().difference(startedAt);
    return elapsed.isNegative ? Duration.zero : elapsed;
  }

  void _syncRecordingStartedAt([Object? value]) {
    if (!recording) {
      _recordingStartedAt = null;
      return;
    }
    final milliseconds = value is num ? value.toInt() : int.tryParse('$value');
    if (milliseconds != null && milliseconds > 0) {
      _recordingStartedAt = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    } else {
      _recordingStartedAt ??= DateTime.now();
    }
  }

  bool answering = false;
  int _callRevision = 0;
  int _accountRevision = 0;
  void Function(Map<String, dynamic>)? onBackendStatus;

  Future<dynamic> _onNativeMethod(MethodCall call) async {
    if (call.method == 'backendStatus' && call.arguments is Map) {
      onBackendStatus?.call(Map<String, dynamic>.from(call.arguments as Map));
    } else if (call.method == 'smsMessage' && call.arguments is Map) {
      _messages.add(Map<String, dynamic>.from(call.arguments as Map));
    } else if (call.method == 'missedCall' && call.arguments is Map) {
      _callRecords.add(Map<String, dynamic>.from(call.arguments as Map));
    } else if (call.method == 'recordingSaved' && call.arguments is Map) {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      final id = recordingFileId('${event['id'] ?? ''}');
      final uuid = '${event['callUUID'] ?? ''}';
      if (id.isNotEmpty && uuid.isNotEmpty) {
        if (_activeCallRecord?['callUUID'] == uuid &&
            !_recordingIds.contains(id)) {
          _recordingIds.add(id);
        }
        _callRecords.add({
          'recordingUpdate': true,
          'callUUID': uuid,
          'accountKey': event['accountKey'] ?? event['account'] ?? '',
          'recordingIds': [id],
        });
      }
      recordingRevision++;
      _changes.add(null);
    } else if (call.method == 'accountStatus' && call.arguments is Map) {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      final accountKey = '${event['accountKey'] ?? ''}';
      final state = '${event['state'] ?? 'offline'}';
      final detail = '${event['detail'] ?? ''}';
      if (accountKey == _activeAccountKey) {
        if (state == 'online' || state == 'offline' || state == 'failed') {
          _accountRevision++;
        }
        loggedIn = state == 'online';
        status = state;
        if (loggedIn) {
          lastError = null;
        } else if (detail.isNotEmpty) {
          lastError = detail;
        }
      }
      updateAccountStatus(
        accountKey,
        state,
        detail: detail,
        authExpired: event['authExpired'] as bool?,
        errorCode: event['errorCode'] as String?,
        owner: event['owner'] as String?,
      );
    } else if (call.method == 'callState' && call.arguments is Map) {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      _callRevision++;
      if (_activeCallRecord == null) {
        _resetRecordingScope();
        final owner = '${event['accountKey'] ?? ''}';
        _callAccountKey = owner.isNotEmpty && owner != _activeAccountKey
            ? owner
            : _historyAccountKey;
      }
      final uuid = '${event['callUUID'] ?? ''}';
      if (uuid.isNotEmpty && _callUUID.isEmpty) _callUUID = uuid;
      callState = '${event['state'] ?? callState}';
      systemIncomingPresentation = event['systemIncomingPresentation'] == true;
      callMediaMode = '${event['mediaMode'] ?? ''}';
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
      recording = event['recording'] == true && callState != 'ended';
      _syncRecordingStartedAt(event['recordingStartedAt']);
      final eventIds = recordingIdsForCall(event);
      for (final id in eventIds) {
        if (!_recordingIds.contains(id)) _recordingIds.add(id);
      }
      muted = event['muted'] == true;
      speaker = event['speaker'] == true;
      final error = '${event['error'] ?? event['description'] ?? ''}'.trim();
      if (error.isNotEmpty || callState == 'ended') {
        lastError = error.isEmpty ? null : error;
      }
      if (callState == 'ended') {
        _speakerRequest++;
        speakerChanging = false;
        speakerTarget = null;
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
        'accountKey': _callAccountKey.isEmpty
            ? _historyAccountKey
            : _callAccountKey,
        'number': callNumber,
        'direction': incomingCall ? 'incoming' : 'outgoing',
        'time': DateTime.now().millisecondsSinceEpoch,
        'status': 'ongoing',
        if (_callUUID.isNotEmpty) 'callUUID': _callUUID,
      };
    }
    final record = _activeCallRecord!;
    final receivedUUID =
        _callUUID.isNotEmpty && record['callUUID'] != _callUUID;
    if (receivedUUID) record['callUUID'] = _callUUID;
    final newRecordings = _recordingIds
        .where((id) => !recordingIdsForCall(record).contains(id))
        .toList();
    if (newRecordings.isNotEmpty) {
      record['recordingIds'] = [
        ...recordingIdsForCall(record),
        ...newRecordings,
      ];
    }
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
      _callAccountKey = '';
    } else if (starting ||
        justConnected ||
        receivedServerId ||
        receivedUUID ||
        newRecordings.isNotEmpty) {
      _callRecords.add(Map<String, dynamic>.from(record));
    }
  }

  void _resetRecordingScope() {
    _recordingRequest++;
    _recordingIds.clear();
    recordingPath = null;
    recording = false;
    _recordingStartedAt = null;
    _callUUID = '';
  }

  Future<String> _rootDer() async {
    final pem = await rootBundle.loadString(Justalk.caAsset);
    return pem
        .replaceAll('-----BEGIN CERTIFICATE-----', '')
        .replaceAll('-----END CERTIFICATE-----', '')
        .replaceAll(RegExp(r'\s'), '');
  }

  Future<Map<String, dynamic>> releaseLocalAccount(String account) async =>
      await _native.invokeMapMethod<String, dynamic>('releaseLocalAccount', {
        'e164': account,
      }) ??
      {};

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
    String? deviceId,
    String? historyAccountKey,
    bool registerGateway = true,
    bool forceReconnect = false,
    String? takeoverPurpose,
    String? outgoingAccount,
    String? httpCredentialRevision,
  }) async {
    final generation = ++_loginGeneration;
    _activeAccountKey = accountKey;
    _historyAccountKey = historyAccountKey ?? accountKey;
    loggedIn = false;
    status = 'connecting';
    lastError = null;
    updateAccountStatus(accountKey, 'connecting');
    var accountRevision = _accountRevision;
    try {
      final rootDer = await _rootDer();
      if (generation != _loginGeneration) return false;
      accountRevision = _accountRevision;
      final result = await _native.invokeMapMethod<String, dynamic>(
        takeoverPurpose == null ? 'login' : 'takeOverAccount',
        {
          'e164': e164,
          'password': csbToken,
          'sipPwd': sipPwd,
          'rootDer': rootDer,
          'accountKey': accountKey,
          'deviceId': ?deviceId,
          'registerGateway': registerGateway,
          'forceReconnect': forceReconnect,
          'purpose': ?takeoverPurpose,
          'outgoingAccount': ?outgoingAccount,
          'httpCredentialRevision': ?httpCredentialRevision,
        },
      );
      if (generation != _loginGeneration) return false;
      if (_activeAccountKey != accountKey) return false;
      // A native account event can arrive before this older method reply.
      // Keep its terminal state, including a disconnect after login succeeded.
      if (_accountRevision != accountRevision) return loggedIn;
      loggedIn = result?['loggedIn'] == true;
      status = '${result?['status'] ?? (loggedIn ? 'registered' : 'failed')}';
      final detail = loggedIn
          ? ''
          : '${result?['detail'] ?? result?['error'] ?? ''}';
      if (detail.isNotEmpty) lastError = detail;
      updateAccountStatus(
        accountKey,
        loggedIn
            ? 'online'
            : const {
                'connecting',
                'registering',
                'reconnecting',
                'offline',
                'paused',
              }.contains(status)
            ? status
            : 'failed',
        detail: detail,
        authExpired: result?['authExpired'] as bool?,
        errorCode: result?['errorCode'] as String?,
        owner: result?['owner'] as String?,
      );
      return loggedIn;
    } on PlatformException catch (error) {
      if (generation != _loginGeneration) return false;
      if (_activeAccountKey != accountKey) return false;
      if (_accountRevision != accountRevision) return loggedIn;
      loggedIn = false;
      status = 'failed';
      lastError = error.message ?? error.code;
      updateAccountStatus(accountKey, 'failed', detail: lastError ?? '');
      return false;
    } catch (error) {
      if (generation != _loginGeneration) return false;
      if (_activeAccountKey != accountKey) return false;
      if (_accountRevision != accountRevision) return loggedIn;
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

  Future<void> stopBackgroundAccount(String account) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    await _native.invokeMethod<void>('stopAccount', {'accountKey': account});
    if (_activeAccountKey == account) {
      _loginGeneration++;
      _activeAccountKey = '';
      _historyAccountKey = '';
      loggedIn = false;
      status = 'offline';
    }
    updateAccountStatus(account, 'offline', authExpired: false);
  }

  Future<void> setBackgroundStatus(String state) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    await _native.invokeMethod<void>('backgroundStatus', {'state': state});
  }

  Future<void> invalidateAccount(String e164, String revision) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    await _native.invokeMethod<void>('invalidateAccount', {
      'e164': e164,
      'reason': 'authentication_expired',
      'httpCredentialRevision': revision,
    });
  }

  Future<void> syncSmsAccounts(List<Map<String, dynamic>> accounts) async {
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
      for (final account in (result?['deferred'] as List? ?? const [])) {
        if (account is String) {
          updateAccountStatus(
            account,
            'failed',
            detail: 'Could not start the account connection',
          );
        }
      }
      for (var index = capacity; index < registrations.length; index++) {
        updateAccountStatus(
          '${registrations[index]['accountKey'] ?? ''}',
          'failed',
          detail: 'Background account limit reached',
          errorCode: 'account_limit',
        );
      }
      _changes.add(null);
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<bool> dial(
    String number, {
    String displayName = '',
    String? e164,
  }) async {
    lastError = null;
    try {
      final revision = _callRevision;
      if (_activeCallRecord == null && !inCall) {
        _resetRecordingScope();
        if (e164 != null && !_activeAccountKey.startsWith('free:')) {
          _callAccountKey = e164;
        }
      }
      final result = await _native.invokeMapMethod<String, dynamic>('dial', {
        'number': number,
        'displayName': displayName,
        'e164': ?e164,
      });
      // CallKit can deliver connected/ended while the dial request is pending.
      // A late method result must not rewind that event or revive an ended call.
      if (_callRevision == revision) {
        final rawId = result?['callId'];
        callId = rawId is int ? rawId : int.tryParse('$rawId');
        callState = '${result?['state'] ?? 'dialing'}';
        callNumber = number;
        systemIncomingPresentation = false;
        callMediaMode = '';
        _updateCallRecord();
        _changes.add(null);
      }
      return inCall;
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
      return false;
    }
  }

  Future<void> finishTemporaryAccount(String e164) async {
    await _native.invokeMethod<void>('finishTemporaryAccount', {'e164': e164});
  }

  Future<void> reserveOutgoingCall(String e164) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    final state = await _native.invokeMapMethod<String, dynamic>(
      'reserveOutgoingCall',
      {'e164': e164},
    );
    if (state != null) onBackendStatus?.call(state);
  }

  Future<void> cancelPreparedCall(String e164) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    final state = await _native.invokeMapMethod<String, dynamic>(
      'cancelPreparedCall',
      {'e164': e164},
    );
    if (state != null) onBackendStatus?.call(state);
  }

  Future<Map<String, String>> deviceInfo() async {
    final result = await _native.invokeMapMethod<String, dynamic>('deviceInfo');
    return result?.map((key, value) => MapEntry(key, '$value')) ?? const {};
  }

  Future<void> acknowledgeCallPresentation(int presentedCallId) async {
    if (callId != presentedCallId || !incomingCall || !showInAppCall) return;
    try {
      await _native.invokeMethod<void>('acknowledgeCallPresentation', {
        'callId': presentedCallId,
      });
    } on PlatformException {
      // The server can still deliver its notification fallback.
    } on MissingPluginException {
      // Android owns its incoming-call presentation natively.
    }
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
    final owner = _activeCallRecord;
    final request = ++_recordingRequest;
    final revision = _callRevision;
    try {
      final path = await _native.invokeMethod<String>('startRecording');
      if (!identical(owner, _activeCallRecord) ||
          request != _recordingRequest ||
          !connectedCall) {
        return false;
      }
      // Native state includes the actual segment start time. A later native
      // stop/interruption also takes precedence over this method response.
      if (defaultTargetPlatform == TargetPlatform.iOS &&
          _callRevision != revision) {
        return recording;
      }
      if (recordingPath != path) _recordingStartedAt = null;
      recordingPath = path;
      recording = path != null && path.isNotEmpty;
      _syncRecordingStartedAt();
      if (recording) {
        final id = recordingFileId(path!);
        if (!_recordingIds.contains(id)) _recordingIds.add(id);
        _updateCallRecord();
      }
      _changes.add(null);
      return recording;
    } on PlatformException catch (error) {
      if (identical(owner, _activeCallRecord) && request == _recordingRequest) {
        lastError = error.message ?? error.code;
        _changes.add(null);
      }
      return false;
    }
  }

  Future<void> stopRecording() async {
    final owner = _activeCallRecord;
    final request = ++_recordingRequest;
    try {
      final path = await _native.invokeMethod<String>('stopRecording');
      if (!identical(owner, _activeCallRecord) ||
          request != _recordingRequest) {
        return;
      }
      recordingPath = path ?? recordingPath;
      recording = false;
      _syncRecordingStartedAt();
      if (recordingPath?.isNotEmpty == true) {
        final id = recordingFileId(recordingPath!);
        if (!_recordingIds.contains(id)) _recordingIds.add(id);
        _updateCallRecord();
      }
      recordingRevision++;
      _changes.add(null);
    } on PlatformException catch (error) {
      if (identical(owner, _activeCallRecord) && request == _recordingRequest) {
        lastError = error.message ?? error.code;
        _changes.add(null);
      }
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
    final ios = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    if (ios && speakerChanging) return;
    final request = ++_speakerRequest;
    final revision = _callRevision;
    if (ios) {
      speakerChanging = true;
      speakerTarget = value;
      _changes.add(null);
    }
    try {
      final actual =
          await _native.invokeMethod<bool>('setSpeaker', {'speaker': value}) ??
          value;
      if (_callRevision == revision && (!ios || _speakerRequest == request)) {
        speaker = actual;
      }
    } on PlatformException catch (error) {
      if (!ios || _speakerRequest == request) {
        lastError = error.message ?? error.code;
      }
    } finally {
      if (_speakerRequest == request) {
        speakerChanging = false;
        speakerTarget = null;
      }
      _changes.add(null);
    }
  }

  Future<void> sendDtmf(String digit) async {
    unawaited(playDialTone(digit));
    try {
      await _native.invokeMethod<void>('sendDtmf', {'digit': digit});
    } on PlatformException catch (error) {
      lastError = error.message ?? error.code;
      _changes.add(null);
    }
  }

  Future<void> playDialTone(String digit) async {
    if (digit.length != 1 || !'0123456789*#ABCD+'.contains(digit)) return;
    try {
      await _native.invokeMethod<void>('playDialTone', {
        'digit': digit == '+' ? '0' : digit,
      });
    } on PlatformException {
      // Local feedback must not prevent entering a number or sending DTMF.
    } on MissingPluginException {
      // Older native builds may not yet provide keypad feedback.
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
    systemIncomingPresentation = false;
    callMediaMode = '';
    _callClock.stop();
    _updateCallRecord();
    _callClock.reset();
    _resetRecordingScope();
    muted = false;
    speaker = false;
    _speakerRequest++;
    speakerChanging = false;
    speakerTarget = null;
    _activeAccountKey = '';
    _historyAccountKey = '';
    if (accountKey.isNotEmpty) updateAccountStatus(accountKey, 'offline');
  }

  void updateAccountStatus(
    String accountKey,
    String state, {
    String detail = '',
    bool? authExpired,
    String? errorCode,
    String? owner,
  }) {
    if (accountKey.isEmpty) return;
    final previous = accountStatuses[accountKey];
    accountStatuses[accountKey] = RouterAccountStatus(
      state,
      detail: detail,
      authExpired: authExpired ?? previous?.authExpired ?? false,
      errorCode:
          errorCode ?? (state == 'failed' ? previous?.errorCode ?? '' : ''),
      owner: owner ?? previous?.owner ?? '',
    );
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
