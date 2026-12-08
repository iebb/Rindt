import AVFoundation
import CallKit
import CryptoKit
import Flutter
import PushKit
import QuickLook
import UIKit
import UserNotifications

final class VoiceBridge: NSObject, CXProviderDelegate, PKPushRegistryDelegate, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
  static let shared = VoiceBridge()
  let backend: JochenClient
  private let audio: VoiceAudio
  private let directMedia: DirectCallMedia
  private let accountRuntime: LocalAccountRuntime
  private var localSessions: [String: [String: Any]] = [:]
  private var ownershipRequests = Set<String>()
  private var stoppingAccounts = Set<String>()
  private var pendingAccountStops: [String: [() -> Void]] = [:]
  private var takeoverCancelled = Set<String>()
  private var receptionHints: [String: [String: String]] = [:]
  private var receptionRestoreErrors: [String: String] = [:]
  private var queuedTakeovers: [String: ([String: Any], FlutterResult, UUID)] = [:]
  private var returnTasks: [String: UIBackgroundTaskIdentifier] = [:]
  private let applicationState: () -> UIApplication.State
  private let notificationSettings: (@escaping (UNAuthorizationStatus) -> Void) -> Void
  private var channel: FlutterMethodChannel?
  private var dartReady = false
  private var pendingEvents: [(String, [String: Any])] = []
  private var provider: CXProvider?
  private let calls: CXCallController
  private var registry: PKPushRegistry?
  private var handles: [String: Int64] = [:]
  private var credentials: [String: [String: Any]] = [:]
  private var accountKeys: [String: String] = [:]
  private var online: Set<String> = []
  private var accountStates: [String: String] = [:]
  private var accountAuthExpired: [String: Bool] = [:]
  private var accountErrorCodes: [String: String] = [:]
  private var incomingRoutes: [String: String] = [:]
  private var selected = ""
  private var preparedOutgoing: (account: String, id: UUID, wasReady: Bool)?
  private var outgoingReadyUntil: [String: Date] = [:]
  private var outgoingExpiry: [String: DispatchWorkItem] = [:]
  private var activityTimer: Timer?
  private var reportedCallActivity: [String: Bool] = [:]
  private var outgoingReadyTokens: [String: String] = [:]
  private var reportedReadyTokens: [String: String] = [:]
  private var activityRequests = Set<String>()
  private let outgoingReadyDuration: TimeInterval
  private let externalCallBusy: (() -> Bool)?
  private var loginResults: [String: FlutterResult] = [:]
  private var loginRequests: [String: UUID] = [:]
  private var pollTimer: Timer?
  var current: VoiceCall?
  private var dialResult: FlutterResult?
  private var recordingPreview: QLPreviewController?
  private var recordingPreviewItems: [ObjectIdentifier: RecordingPreviewItem] = [:]
  private var recordingShare: UIActivityViewController?
  private var answerAction: CXAnswerCallAction?
  private var didActivate = false
  private var audioInterrupted = false
  private let proximityMonitoring: (Bool) -> Void
  private var speakerRequest: (id: UUID, call: UUID, value: Bool, result: FlutterResult, applying: Bool)?
  private var speakerTimeout: DispatchWorkItem?
  private let diagnosticStore: CallDiagnosticStore
  private let diagnosticDefaults: UserDefaults
  private(set) var diagnosticsEnabled: Bool
  private var diagnosticCallID: UUID?
  private var diagnosticEpoch = UUID()
  private var diagnosticTasks: [DispatchWorkItem] = []
  private var changingDiagnostics = false
  private static let diagnosticPreference = "rinkx.callDiagnosticsEnabled"
  private var stableMessageAliases: [String: String] = [:]
  private var messageAliasOrder: [String] = []
  private var seenMessages = Set<String>()
  private var seenMessageOrder: [String] = []
  private var presentedMessages = Set<String>()
  private var presentedMessageOrder: [String] = []
  private var endedCalls: [(uuid: UUID, account: String, id: String, time: Date)] = []
  private var notificationAuthorization = "notDetermined"
  private var serviceErrors = ["pushErrorCode": "", "callkitErrorCode": ""]
  private var observers: [NSObjectProtocol] = []
  private let backendDisconnectGrace: TimeInterval
  private var disconnectedCall: UUID?
  private var disconnectTimeout: DispatchWorkItem?

  init(outgoingReadyDuration: TimeInterval = 120, proximityMonitoring: @escaping (Bool) -> Void = { UIDevice.current.isProximityMonitoringEnabled = $0 }, diagnosticStore: CallDiagnosticStore = CallDiagnosticStore(), diagnosticDefaults: UserDefaults = .standard, backend: JochenClient = JochenClient(), backendDisconnectGrace: TimeInterval = 15, audio: VoiceAudio = VoiceAudio(), directMedia: DirectCallMedia = DirectCallMedia(), accountRuntime: LocalAccountRuntime = LocalAccountRuntime(), provider: CXProvider? = nil, calls: CXCallController = CXCallController(), applicationState: @escaping () -> UIApplication.State = { UIApplication.shared.applicationState }, externalCallBusy: (() -> Bool)? = nil, notificationSettings: @escaping (@escaping (UNAuthorizationStatus) -> Void) -> Void = { completion in UNUserNotificationCenter.current().getNotificationSettings { completion($0.authorizationStatus) } }) {
    self.outgoingReadyDuration = outgoingReadyDuration
    self.proximityMonitoring = proximityMonitoring
    self.diagnosticStore = diagnosticStore
    self.diagnosticDefaults = diagnosticDefaults
    self.diagnosticsEnabled = diagnosticDefaults.bool(forKey: Self.diagnosticPreference)
    self.backend = backend
    self.backendDisconnectGrace = backendDisconnectGrace
    self.audio = audio
    self.directMedia = directMedia
    self.accountRuntime = accountRuntime
    self.externalCallBusy = externalCallBusy
    self.localSessions = backend.accountSessions.mapValues { value in
      var pending = value
      pending["phase"] = ["invalidating", "blocked"].contains(value["phase"] as? String ?? "") ? "invalidating" : "releasing"
      return pending
    }
    self.provider = provider
    self.calls = calls
    self.applicationState = applicationState
    self.notificationSettings = notificationSettings
    super.init()
    if diagnosticsEnabled { audio.setDiagnosticsEnabled(true) }
    audio.onDiagnosticEvent = { [weak self] callID, stage in DispatchQueue.main.async {
      guard let self, self.current?.uuid.uuidString == callID else { return }
      self.captureCallDiagnostics(stage)
    } }
    audio.onConfigurationChange = { [weak self] generation in DispatchQueue.main.async {
      guard let self, let call = self.current, self.canRunCallAudio(call) else { return }
      // VoiceAudio checks this engine generation again on its own queue. A
      // hangup/deactivation between these two queues must invalidate recovery.
      self.audio.recoverConfiguration(generation)
    } }
    backend.onEvent = { [weak self] value in
      var event = value; event["_source"] = "server"; self?.event(event)
    }
    backend.onStatus = { [weak self] in self?.backendStatusChanged() }
    audio.onRecordingFinished = { [weak self] item in DispatchQueue.main.async {
      guard let self else { return }
      if let call = self.current, item["callUUID"] as? String == call.uuid.uuidString {
        if let id = item["id"] as? String {
          if !call.recordingIds.contains(id) { call.recordingIds.append(id) }
          if call.recordingPath == id { call.recording = false; call.recordingStartedAt = nil }
        }
        self.emitCall()
      }
      self.emit("recordingSaved", item)
    } }
    audio.onPCM = { [weak self] pcm, callID in DispatchQueue.main.async {
      guard let self, let call = self.current, call.uuid == callID, call.state == "connected" else { return }
      if self.diagnosticsEnabled { call.diagnosticTxAttempts += 1; call.diagnosticTxBytes += pcm.count }
      self.command("call_audio", extra: ["audio": pcm.base64EncodedString()])
    } }
    audio.onError = { [weak self] error, callID in DispatchQueue.main.async {
      guard let self, self.current?.uuid == callID, callID != nil else { return }
      self.command("hangup_call"); self.endCall(reason: error.localizedDescription)
    } }
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      guard let self, let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
      self.captureCallDiagnostics(type == AVAudioSession.InterruptionType.began.rawValue ? "interruption_began" : "interruption_ended")
      if type == AVAudioSession.InterruptionType.began.rawValue {
        self.audioInterrupted = self.current != nil
        self.closeRecordingPresentation(); self.audio.stop(deactivate: false); self.proximityMonitoring(false)
      } else {
        let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
        if options.contains(.shouldResume) { self.audioInterrupted = false; self.startCallAudioIfAllowed() }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.refreshAudioRoute()
      self?.captureCallDiagnostics("route_changed")
    })
    observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self else { return }
      if let account = self.preparedOutgoing?.account { self.cancelPreparedOutgoing(account) }
      self.returnIdleLocalAccounts()
      guard let call = self.current, call.incoming, call.state == "incoming",
            !call.systemIncomingPresentation else { return }
      // A foreground fallback may already have acknowledged the server's push.
      // Retry system presentation before that still-ringing app suspends.
      self.reportIncoming(call, completion: {})
    })
    observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self else { return }
      self.refreshNotificationAuthorization(); self.backend.connect(); self.backend.refreshMessages()
      if self.backend.connected { self.backend.refreshRegistration() }
      self.reconcileOwnership(allowDisconnectedRelease: true)
    })
  }

  deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
    pollTimer?.invalidate()
    activityTimer?.invalidate()
    outgoingExpiry.values.forEach { $0.cancel() }
    diagnosticTasks.forEach { $0.cancel() }
    if let call = current, call.mediaHandle != 0 { directMedia.stop(call.mediaHandle) }
  }

  private func refreshAudioRoute() {
    guard let call = current else { proximityMonitoring(false); return }
    let speaker = audio.isSpeaker
    proximityMonitoring(canRunCallAudio(call) && audio.usesReceiver)
    if call.speaker != speaker { call.speaker = speaker; emitCall() }
    if let request = speakerRequest, request.call == call.uuid,
       request.applying, request.value == speaker { finishSpeakerRequest(.success(speaker)) }
  }

  private func finishSpeakerRequest(_ response: Result<Bool, Error>) {
    guard let request = speakerRequest else { return }
    speakerRequest = nil; speakerTimeout?.cancel(); speakerTimeout = nil
    switch response {
    case .success(let value): request.result(value)
    case .failure(let error): fail(request.result, "speaker_failed", error.localizedDescription)
    }
  }

  private func applyPendingSpeaker(_ call: VoiceCall) {
    guard let request = speakerRequest, request.call == call.uuid, !request.applying,
          canRunCallAudio(call) else { return }
    speakerRequest?.applying = true
    audio.setSpeaker(request.value) { [weak self] response in DispatchQueue.main.async {
      guard let self, self.current?.uuid == request.call, self.speakerRequest?.id == request.id else { return }
      switch response {
      case .failure: self.finishSpeakerRequest(response)
      case .success:
        self.refreshAudioRoute()
        guard self.speakerRequest != nil else { return }
        // The route notification normally completes this first. Keep the
        // selection stable while the system is still applying the request.
        let timeout = DispatchWorkItem { [weak self] in
          guard let self, self.current?.uuid == request.call, self.speakerRequest?.id == request.id else { return }
          self.refreshAudioRoute()
          self.finishSpeakerRequest(.success(self.audio.isSpeaker))
        }
        self.speakerTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: timeout)
      }
    } }
  }

  private func canRunCallAudio(_ call: VoiceCall) -> Bool {
    guard current === call, call.state != "ended", !audioInterrupted else { return false }
    if call.systemReported { return didActivate }
    // A pending CallKit presentation/transaction has not granted the app its
    // own audio session. A real fallback must already have dialled or answered.
    guard call.pendingSystemReports == 0 else { return false }
    if call.incoming { return ["connecting", "connected"].contains(call.state) }
    return call.dialSent && ["dialing", "ringing", "connecting", "connected"].contains(call.state)
  }

  private func startCallAudioIfAllowed() {
    guard let call = current, canRunCallAudio(call) else { return }
    audio.start(activate: !call.systemReported, callID: call.uuid)
    applyPendingSpeaker(call); refreshAudioRoute()
  }

  func start() {
    configureSystemCalling()
    reconcileOwnership()
    backend.connect()
  }

  private func updatePollTimer() {
    if handles.isEmpty && (current?.mediaHandle ?? 0) == 0 {
      pollTimer?.invalidate()
      pollTimer = nil
    } else if pollTimer == nil {
      let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.poll() }
      pollTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    }
  }
  func attach(_ messenger: FlutterBinaryMessenger) {
    let bridge = FlutterMethodChannel(name: "rinkx/voice", binaryMessenger: messenger)
    channel = bridge
    bridge.setMethodCallHandler { [weak self] call, result in self?.handle(call, result: result) }
    // Flutter may attach before RouterSession installs its handler. initialize
    // replays queued events once Dart has loaded its local accounts.
  }
  private func replay() {
    let events = pendingEvents; pendingEvents.removeAll()
    for (method, arguments) in events { channel?.invokeMethod(method, arguments: arguments) }
    if current != nil { emitCall() }
  }
  private func emit(_ method: String, _ value: [String: Any]) {
    guard dartReady, let channel else {
      if method != "backendStatus" { pendingEvents.append((method, value)); if pendingEvents.count > 500 { pendingEvents.removeFirst() } }
      return
    }
    channel.invokeMethod(method, arguments: value)
  }
  private func backendState() -> [String: Any] {
    let hinted = receptionHints.filter { ["this_device", "unknown"].contains($0.value["owner"] ?? "") && $0.value["state"] == "paused" }.map(\.key)
    let otherDevices = receptionHints.filter { $0.value["owner"] == "other_device" }.map(\.key)
    let restorable = Set(localSessions.keys).union(hinted).subtracting(otherDevices)
    let restoring = localSessions.keys.filter { stoppingAccounts.contains($0) || (ownershipRequests.contains($0) && (localSessions[$0]?["phase"] as? String == "releasing" || takeoverCancelled.contains($0))) }
    return backend.state().merging(serviceErrors) { _, new in new }
      .merging(["notificationAuthorization": notificationAuthorization,
                "restorableAccounts": restorable.sorted(), "restoringAccounts": restoring.sorted(),
                "receptionRestoreErrors": receptionRestoreErrors,
                "otherDeviceAccounts": otherDevices.sorted(),
                "incomingRoutes": incomingRoutes,
                "preparingAccount": preparedOutgoing?.account ?? "",
                "outgoingReadyUntil": outgoingReadyUntil.mapValues { Int64($0.timeIntervalSince1970 * 1000) },
                "localAccounts": localSessions.filter { $0.value["phase"] as? String == "local" }.map(\.key).sorted(),
                "takeoverPending": !ownershipRequests.isEmpty || !stoppingAccounts.isEmpty,
                "returningAccounts": localSessions.filter { $0.value["phase"] as? String == "releasing" }.map(\.key).sorted(),
                "returnPendingAccounts": localSessions.filter { $0.value["phase"] as? String == "releasing" }.map(\.key).sorted()]) { _, new in new }
  }
  private func backendStatusChanged() {
    if backend.connected {
      // Offline foreground reception is temporary. Return idle accounts when
      // Jochen comes back, while preserving a call or a pending outgoing dial.
      for (account, entry) in localSessions where entry["phase"] as? String == "local"
          && entry["purpose"] as? String == "foreground" && current?.account != account {
        releaseLocalAccount(account)
      }
      reconcileOwnership()
      reportLocalCallActivity(force: true)
    }
    if backend.configured && !backend.connected {
      for account in Array(online) where usesBackend(account) {
        emitStatus(account, state: "offline")
      }
      watchDisconnectedCall()
    }
    emitBackendStatus()
  }
  private func watchDisconnectedCall() {
    guard let call = current, usesBackend(call.account), !backend.connected,
          disconnectedCall != call.uuid else { return }
    cancelDisconnectTimeout()
    disconnectedCall = call.uuid
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.disconnectedCall == call.uuid, self.current?.uuid == call.uuid else { return }
      // Match Jochen's disconnected-device grace period. A successful socket
      // ping alone is insufficient: the snapshot must confirm this call exists.
      if self.backend.connected { self.command("hangup_call") }
      self.endCall(reason: "通话连接已断开", systemReason: .failed)
    }
    disconnectTimeout = work
    DispatchQueue.main.asyncAfter(deadline: .now() + backendDisconnectGrace, execute: work)
  }
  private func cancelDisconnectTimeout() {
    disconnectTimeout?.cancel(); disconnectTimeout = nil; disconnectedCall = nil
  }
  private func emitBackendStatus(_ extra: [String: Any] = [:]) {
    for key in ["pushErrorCode", "callkitErrorCode"] {
      if let value = extra[key] as? String { serviceErrors[key] = value }
    }
    emit("backendStatus", backendState().merging(extra) { _, new in new })
  }
  private func refreshNotificationAuthorization(completion: (() -> Void)? = nil) {
    notificationSettings { [weak self] authorization in DispatchQueue.main.async {
      guard let self else { return }
      let state: String
      switch authorization {
      case .notDetermined: state = "notDetermined"
      case .denied: state = "denied"
      case .authorized: state = "authorized"
      case .provisional: state = "provisional"
      case .ephemeral: state = "ephemeral"
      @unknown default: state = "notDetermined"
      }
      self.notificationAuthorization = state
      self.emitBackendStatus(); completion?()
    } }
  }
  func handle(_ method: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = method.arguments as? [String: Any] ?? [:]
    switch method.method {
    case "appVersion":
      result([
        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
      ])
    case "getBackend":
      start(); reconcileOwnership(allowDisconnectedRelease: true)
      // Notification settings come from a separate system service. Its result
      // updates the UI independently and must not delay account recovery.
      refreshNotificationAuthorization()
      let complete = { result(self.backendState()) }
      if backend.connected { backend.refreshRegistration(completion: complete) }
      else { complete() }
    case "initialize": dartReady = true; start(); result(backendState()); replay()
    case "configureBackend":
      guard current == nil, preparedOutgoing == nil, localSessions.isEmpty else { fail(result, "call_in_progress", "请先结束通话并恢复服务器接听"); return }
      let previousURL = backend.configuration["url"] as? String
      backend.configure(args, canCommit: { [weak self] in self?.current == nil && self?.preparedOutgoing == nil && self?.localSessions.isEmpty == true }) { [weak self] response in
        guard let self else { return }
        switch response {
        case .failure(let error): self.fail(result, JochenClient.code(error), JochenClient.code(error))
        case .success:
          if previousURL != self.backend.configuration["url"] as? String {
            self.accountStates.removeAll(); self.accountAuthExpired.removeAll(); self.accountErrorCodes.removeAll()
            self.receptionHints.removeAll(); self.receptionRestoreErrors.removeAll(); self.incomingRoutes.removeAll()
          }
          self.stopDirect(); self.configureSystemCalling(); result(self.backendState())
        }
      }
    case "prepareBackendPairing":
      guard current == nil, preparedOutgoing == nil, localSessions.isEmpty else { fail(result, "call_in_progress", "请先结束通话并恢复服务器接听"); return }
      do { result(try backend.preparePairing(args["url"] as? String ?? "")) }
      catch { fail(result, JochenClient.code(error), JochenClient.code(error)) }
    case "setIncomingAccounts":
      backend.setIncomingAccounts(args["accounts"] as? [String] ?? []) { [weak self] response in
        guard let self else { return }
        switch response {
        case .success: result(self.backendState())
        case .failure(let error): self.fail(result, JochenClient.code(error), "无法更新接听设置，请重试")
        }
      }
    case "reserveOutgoingCall":
      guard let account = args["e164"] as? String, !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
      guard reserveOutgoing(account) else { fail(result, "call_in_progress", "已有通话或正在准备外呼"); return }
      result(backendState())
    case "cancelPreparedCall":
      if let account = args["e164"] as? String { cancelPreparedOutgoing(account) }
      result(backendState())
    case "syncBackendAccounts": backend.updateAccounts(args["accounts"] as? [String] ?? []); result(backendState())
    case "requestPushPermissions":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, error in DispatchQueue.main.async {
        UIApplication.shared.registerForRemoteNotifications()
        if error != nil { self.fail(result, "notification_permission_failed", "notification_permission_failed") }
        else { self.refreshNotificationAuthorization { result(self.backendState()) } }
      } }
    case "openNotificationSettings":
      guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { result(false); return }
      UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
    case "acknowledgeMessage":
      if UIApplication.shared.applicationState == .active { acknowledgeDelivery(args["deliveryId"] as? String ?? "") }
      result(nil)
    case "acknowledgeCallPresentation":
      if let call = current, call.localID == args["callId"] as? Int,
         call.incoming, call.state == "incoming", !call.systemIncomingPresentation,
         dartReady, applicationState() == .active {
        acknowledgeCallDelivery(call)
      }
      result(nil)
    case "claimMessagePresentation":
      let id = args["messageId"] as? String ?? ""
      result(applicationState() == .active && !id.isEmpty && claimMessagePresentation(id, account: args["account"] as? String ?? "", messageKey: args["messageKey"] as? String ?? ""))
    case "deviceInfo": result(["model": UIDevice.current.model, "deviceName": UIDevice.current.model, "version": UIDevice.current.systemVersion, "msisdn": "", "imsi": ""])
    case "invalidateAccount":
      guard let account = args["e164"] as? String, !account.isEmpty else { result(nil); return }
      invalidateAccount(account, reason: args["reason"] as? String ?? "authentication_expired", revision: args["httpCredentialRevision"] as? String)
      result(nil)
    case "takeOverAccount", "prepareLocalAccount": prepareLocalAccount(args, result: result)
    case "releaseLocalAccount":
      let account = args["e164"] as? String ?? selected
      restoreReception(account, result: result)
    case "finishTemporaryAccount":
      guard let account = args["e164"] as? String, credentials[account]?["registerGateway"] as? Bool == false else { result(nil); return }
      guard current?.account != account else { fail(result, "call_in_progress", "请先结束通话"); return }
      loginRequests.removeValue(forKey: account)
      loginResults.removeValue(forKey: account)?(FlutterError(code: "login_cancelled", message: "通话已结束", details: nil))
      credentials.removeValue(forKey: account); accountKeys.removeValue(forKey: account); online.remove(account)
      if selected == account { selected = "" }
      closeAccount(account) { result(nil) }
    case "login": login(args, result: result)
    case "syncSmsAccounts":
      let items = args["accounts"] as? [[String: Any]] ?? []
      let temporary = preparedOutgoing.map { reservation in credentials.filter { $0.value["registerGateway"] as? Bool == false && $0.value["outgoingAccount"] as? String == reservation.account }.map(\.key) } ?? []
      let desired = Set(items.compactMap { $0["e164"] as? String }).union([current?.account, preparedOutgoing?.account].compactMap { $0 }).union(temporary)
      for account in Set(handles.keys).union(credentials.keys) where !desired.contains(account) && current?.account != account {
        if localSessions[account] != nil { releaseLocalAccount(account) }
        else { closeAccount(account) }
        credentials.removeValue(forKey: account); online.remove(account)
      }
      if !desired.contains(selected) { selected = "" }
      for item in items {
        guard let account = item["e164"] as? String else { continue }
        if current?.account == account || preparedOutgoing?.account == account || localSessions[account] != nil {
          if let key = item["accountKey"] as? String { accountKeys[account] = key }
          if let enabled = item["incomingEnabled"] as? Bool { credentials[account]?["incomingEnabled"] = enabled }
          continue
        }
        prepareAccount(item)
      }
      result(["capacity": items.count, "configured": items.count])
    case "dial":
      let account = args["e164"] as? String ?? preparedOutgoing?.account ?? selected
      let preparationAccount = credentials[account]?["registerGateway"] as? Bool == false ? credentials[account]?["outgoingAccount"] as? String ?? account : account
      guard applicationState() == .active, current == nil, !systemHasOtherCall(), preparedOutgoing == nil || preparedOutgoing?.account == preparationAccount else { fail(result, "call_in_progress", "已有通话"); return }
      guard !account.isEmpty, online.contains(account) else { cancelPreparedOutgoing(preparationAccount); fail(result, "not_connected", "语音账号尚未连接"); return }
      guard !usesBackend(account) else { cancelPreparedOutgoing(preparationAccount); fail(result, "local_connection_required", "请先连接手机语音"); return }
      let number = (args["number"] as? String ?? "").filter { $0.isNumber || $0 == "+" }
      guard number.first == "+", (7...16).contains(number.count) else { cancelPreparedOutgoing(preparationAccount); fail(result, "invalid_number", "使用带国家区号的号码，例如 +85212345678"); return }
      guard reserveOutgoing(preparationAccount), let reservation = preparedOutgoing?.id else { fail(result, "call_in_progress", "已有通话"); return }
      permission { [weak self] allowed in
        guard let self else { return }
        guard self.preparedOutgoing?.id == reservation else { self.fail(result, "login_cancelled", "呼出已取消"); return }
        guard allowed else { self.cancelPreparedOutgoing(preparationAccount); self.fail(result, "microphone_denied", "请在系统设置中允许麦克风"); return }
        guard self.current == nil, !self.systemHasOtherCall() else { self.cancelPreparedOutgoing(preparationAccount); self.fail(result, "call_in_progress", "已有通话"); return }
        let call = VoiceCall(account: account, number: number, incoming: false)
        self.current = call; self.preparedOutgoing = nil; self.clearOutgoingDeadline(preparationAccount)
        self.reportLocalCallActivity(force: true)
        self.dialResult = result; self.emitBackendStatus()
        self.startOutgoingCall(call)
      }
    case "answer":
      guard let call = current, call.incoming, call.state == "incoming" else { fail(result, "no_incoming_call", "来电已经结束"); return }
      permission { [weak self] allowed in
        guard let self else { return }
        guard self.current?.uuid == call.uuid else { self.fail(result, "no_incoming_call", "来电已经结束"); return }
        guard allowed else { self.fail(result, "microphone_denied", "请在系统设置中允许麦克风"); return }
        if call.systemReported {
          self.calls.request(CXTransaction(action: CXAnswerCallAction(call: call.uuid))) { error in DispatchQueue.main.async {
            if let error { self.fail(result, "answer_failed", error.localizedDescription) } else { result(nil) }
          } }
        } else { self.answer(); result(nil) }
      }
    case "hangup":
      guard let call = current else { result(nil); return }
      if call.systemReported {
        calls.request(CXTransaction(action: CXEndCallAction(call: call.uuid))) { error in DispatchQueue.main.async {
          if error != nil, self.current?.uuid == call.uuid { self.command("hangup_call"); self.endCall() }; result(nil)
        } }
      } else { command("hangup_call"); endCall(); result(nil) }
    case "setMuted":
      let value = args["muted"] as? Bool ?? false
      audio.setMuted(value); current?.muted = value
      if let call = current, call.systemReported { calls.request(CXTransaction(action: CXSetMutedCallAction(call: call.uuid, muted: value))) { _ in } }
      emitCall(); result(value)
    case "setSpeaker":
      guard let call = current else { fail(result, "no_call", "没有进行中的通话"); return }
      guard speakerRequest == nil else { fail(result, "speaker_pending", "正在切换音频"); return }
      speakerRequest = (UUID(), call.uuid, args["speaker"] as? Bool ?? false, result, false)
      applyPendingSpeaker(call)
    case "sendDtmf":
      let digit = args["digit"] as? String ?? ""
      guard current?.state == "connected", digit.count == 1, "0123456789*#ABCD".contains(digit) else { fail(result, "dtmf_failed", "DTMF 需要已接通的通话和单个按键"); return }
      command("call_dtmf", extra: ["digit": digit]); result(nil)
    case "playDialTone":
      audio.playDialTone(args["digit"] as? String ?? "", inCall: current != nil); result(nil)
    case "getCallDiagnostics": result(diagnosticStatus())
    case "setCallDiagnostics":
      guard current == nil, preparedOutgoing == nil, !systemHasOtherCall() else { fail(result, "call_in_progress", "通话结束后再更改诊断设置"); return }
      guard !changingDiagnostics else { fail(result, "configuration_in_progress", "正在保存设置"); return }
      let enabled = args["enabled"] as? Bool ?? false
      changingDiagnostics = true
      diagnosticTasks.forEach { $0.cancel() }; diagnosticTasks.removeAll()
      audio.setDiagnosticsEnabled(enabled) { [weak self] in DispatchQueue.main.async {
        guard let self else { return }
        self.diagnosticsEnabled = enabled; self.diagnosticCallID = nil; self.diagnosticEpoch = UUID()
        self.diagnosticDefaults.set(enabled, forKey: Self.diagnosticPreference)
        self.diagnosticStore.flush { [weak self] in
          guard let self else { return }
          self.changingDiagnostics = false; result(self.diagnosticStatus())
        }
      } }
    case "shareCallDiagnostics":
      // Drain the final audio snapshot before copying the report for sharing.
      audio.diagnosticSnapshot(for: diagnosticCallID?.uuidString ?? "") { [weak self] _ in DispatchQueue.main.async {
        self?.shareCallDiagnostics(result)
      } }
    case "listRecordings":
      audio.listRecordings { [weak self] response in DispatchQueue.main.async {
        guard let self else { return }
        switch response { case .success(let entries): result(entries)
        case .failure(let error): self.fail(result, "recordings_unavailable", error.localizedDescription) }
      } }
    case "previewRecording", "shareRecording":
      presentRecording(args["id"] as? String ?? args["recordingPath"] as? String ?? "", sharing: method.method == "shareRecording", result: result)
    case "startRecording":
      guard let call = current, call.state == "connected" else { fail(result, "recording_failed", "通话接通后才能录音"); return }
      let owner = credentials[call.account]?["outgoingAccount"] as? String ?? call.account
      let metadata = ["account": owner, "accountKey": accountKeys[owner] ?? owner, "number": call.number, "callUUID": call.uuid.uuidString]
      audio.startRecording(metadata: metadata) { [weak self, call] response in DispatchQueue.main.async {
        guard let self else { result(FlutterError(code: "recording_unavailable", message: "录音服务已关闭", details: nil)); return }
        switch response {
        case .success(let segment):
          let id = segment.id
          if !call.recordingIds.contains(id) { call.recordingIds.append(id) }
          call.recordingPath = id
          guard self.current === call, call.state == "connected" else { result(id); return }
          call.recording = true; call.recordingStartedAt = segment.startedAt; self.emitCall(); result(id)
        case .failure(let error): self.fail(result, "recording_failed", error.localizedDescription)
        }
      } }
    case "stopRecording":
      guard let call = current else { result(nil); return }
      let id = call.recordingPath
      audio.stopRecording(id: id) { [weak self, call] saved in DispatchQueue.main.async {
        guard let self else { result(saved); return }
        if self.current === call, call.recordingPath == (saved ?? id) { call.recording = false; call.recordingStartedAt = nil; self.emitCall() }
        result(saved)
      } }
    case "logout":
      let account = args["e164"] as? String ?? selected
      cancelPreparedOutgoing(account)
      if current?.account == account { command("hangup_call"); endCall() }
      loginRequests.removeValue(forKey: account)
      loginResults.removeValue(forKey: account)?(FlutterError(code: "login_cancelled", message: "登录已取消", details: nil))
      if localSessions[account] != nil { releaseLocalAccount(account) }
      else { closeAccount(account); online.remove(account) }
      credentials.removeValue(forKey: account)
      if selected == account { selected = "" }; result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }
  private func clearLoginBlock(_ account: String) {
    var blocks = backend.accountLoginBlocks; blocks.removeValue(forKey: account)
    try? backend.saveAccountLoginBlocks(blocks)
    accountAuthExpired[account] = false; accountErrorCodes[account] = ""
  }
  private func allowsAccountLogin(_ args: [String: Any], account: String) -> Bool {
    guard let block = backend.accountLoginBlocks[account] else { return true }
    let revision = args["httpCredentialRevision"] as? String ?? ""
    if args["userInitiated"] as? Bool == true || (!revision.isEmpty && !((block["revision"] ?? "").isEmpty) && revision != block["revision"]) {
      clearLoginBlock(account); return true
    }
    return false
  }
  private func invalidateAccount(_ account: String, reason: String, revision: String? = nil) {
    guard ["authentication_expired", "session_replaced"].contains(reason), !account.isEmpty else { return }
    let revision = revision ?? credentials[account]?["httpCredentialRevision"] as? String ?? ""
    if let latest = credentials[account]?["httpCredentialRevision"] as? String,
       !latest.isEmpty, !revision.isEmpty, latest != revision { return }
    if let existing = backend.accountLoginBlocks[account], existing["reason"] == reason, existing["revision"] == revision {
      reconcileInvalidation(account); return
    }
    var blocks = backend.accountLoginBlocks
    blocks[account] = ["reason": reason, "revision": revision]
    try? backend.saveAccountLoginBlocks(blocks)
    clearOutgoingDeadline(account)
    if preparedOutgoing?.account == account { preparedOutgoing = nil }
    loginRequests.removeValue(forKey: account)
    loginResults.removeValue(forKey: account)?(FlutterError(code: reason, message: "请重新登录或手动恢复接听", details: nil))
    if backend.configured {
      var entry = localSessions[account] ?? ["session_id": "", "purpose": "invalidate", "serverOnly": true]
      entry["phase"] = "invalidating"; entry["reason"] = reason; entry["revision"] = revision
      localSessions[account] = entry; try? saveOwnership()
    }
    if current?.account != account { closeAccount(account) }
    emitStatus(account, state: "paused", authExpired: reason == "authentication_expired", errorCode: reason)
    reportLocalCallActivity(); emitBackendStatus(); reconcileInvalidation(account)
  }
  private func reconcileInvalidation(_ account: String) {
    guard backend.configured, !ownershipRequests.contains(account),
          let entry = localSessions[account], entry["phase"] as? String == "invalidating" else { return }
    let sessionID = entry["session_id"] as? String ?? "", revision = entry["revision"] as? String ?? ""
    let reason = entry["reason"] as? String ?? "authentication_expired"
    ownershipRequests.insert(account)
    backend.invalidateAccount(account, sessionID: sessionID, reason: reason, credentialRevision: revision) { [weak self] response in
      guard let self else { return }
      self.ownershipRequests.remove(account)
      guard self.localSessions[account]?["phase"] as? String == "invalidating",
            self.localSessions[account]?["revision"] as? String == revision else { return }
      let completed: Bool
      switch response {
      case .success: completed = true
      case .failure(let error): completed = ["credentials_changed", "session_mismatch"].contains(JochenClient.code(error))
      }
      if completed {
        if self.current?.account == account && entry["serverOnly"] as? Bool != true { self.localSessions[account]?["phase"] = "blocked" }
        else { self.closeAccount(account); self.localSessions.removeValue(forKey: account) }
        self.receptionHints[account] = ["owner": "unknown", "state": "paused"]
        try? self.saveOwnership(); self.emitBackendStatus()
        if self.backend.accountLoginBlocks[account] == nil, let latest = self.credentials[account] { self.prepareAccount(latest) }
        self.continueQueuedTakeover(account)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.reconcileInvalidation(account) }
      }
    }
  }
  private func recordReceptionHint(_ status: [String: Any]) {
    guard let account = status["account"] as? String, !account.isEmpty,
          let owner = status["reception_owner"] as? String,
          ["this_device", "other_device", "unknown", "server"].contains(owner) else { return }
    let state = status["type"] as? String == "auth" ? receptionHints[account]?["state"] ?? accountStates[account] ?? "" : status["state"] as? String ?? ""
    var hint = ["owner": owner, "state": state]
    if owner == "this_device", let sessionID = status["restore_session_id"] as? String { hint["session_id"] = sessionID }
    receptionHints[account] = hint
    if owner == "server", localSessions[account] == nil { receptionRestoreErrors.removeValue(forKey: account) }
    emitBackendStatus()
  }
  private func restoreResult(_ account: String) -> [String: Any] {
    let busy = stoppingAccounts.contains(account) || ownershipRequests.contains(account)
    let pending = localSessions[account] != nil || receptionHints[account]?["owner"] != "server"
    return backendState().merging(["state": busy ? "restoring" : pending ? "pending" : "server",
                                  "restoreErrorCode": receptionRestoreErrors[account] ?? ""]) { _, new in new }
  }
  private func restoreReception(_ account: String, result: @escaping FlutterResult) {
    guard current == nil else { fail(result, "call_in_progress", "请先结束通话"); return }
    guard !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
    if localSessions[account]?["phase"] as? String == "invalidating" {
      reconcileInvalidation(account); fail(result, "handoff_pending", "正在更新登录状态，请稍后重试"); return
    }
    if receptionHints[account]?["owner"] == "other_device" {
      receptionRestoreErrors[account] = "session_owned"; emitBackendStatus(); result(restoreResult(account)); return
    }
    if localSessions[account] == nil, let hint = receptionHints[account], ["this_device", "unknown"].contains(hint["owner"] ?? "") {
      let sessionID = hint["owner"] == "unknown" ? UUID().uuidString : hint["session_id"] ?? ""
      guard hint["state"] == "paused", !sessionID.isEmpty else {
        receptionRestoreErrors[account] = "restore_unavailable"; emitBackendStatus(); result(restoreResult(account)); return
      }
      // Recover only a server-confirmed lease belonging to this phone, or the
      // explicit unknown-owner recovery allowed by the existing release API.
      localSessions[account] = ["session_id": sessionID, "phase": "releasing", "purpose": "restore", "needsAcquire": false]
      do { try saveOwnership() }
      catch {
        localSessions.removeValue(forKey: account); receptionRestoreErrors[account] = "settings_save_failed"
        emitBackendStatus(); result(restoreResult(account)); return
      }
    }
    if localSessions[account] == nil, receptionHints[account]?["owner"] != "server" {
      receptionRestoreErrors[account] = "restore_unavailable"; emitBackendStatus(); result(restoreResult(account)); return
    }
    receptionRestoreErrors.removeValue(forKey: account)
    releaseLocalAccount(account) { result(self.restoreResult(account)) }
  }
  private func presentRecording(_ id: String, sharing: Bool, result: @escaping FlutterResult) {
    guard current == nil, preparedOutgoing == nil, !systemHasOtherCall() else { fail(result, "call_in_progress", "通话结束后再打开录音"); return }
    guard applicationState() == .active else { fail(result, "foreground_required", "请打开 Rindt 后重试"); return }
    audio.recordingURL(id: id) { [weak self] response in DispatchQueue.main.async {
      guard let self else { return }
      guard self.current == nil, self.preparedOutgoing == nil, !self.systemHasOtherCall() else { self.fail(result, "call_in_progress", "通话结束后再打开录音"); return }
      guard self.applicationState() == .active, self.recordingPreview == nil, self.recordingShare == nil else { self.fail(result, "recording_busy", "请先关闭当前录音页面"); return }
      switch response {
      case .failure(let error): self.fail(result, "recording_unavailable", error.localizedDescription)
      case .success(let url):
        guard let presenter = self.recordingPresenter() else { self.fail(result, "recording_unavailable", "无法打开录音页面"); return }
        if sharing {
          let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
          share.popoverPresentationController?.sourceView = presenter.view
          share.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
          share.completionWithItemsHandler = { [weak self, weak share] _, _, _, _ in
            guard let self, self.recordingShare === share else { return }; self.recordingShare = nil
          }
          self.recordingShare = share; presenter.present(share, animated: true); result(nil)
        } else {
          guard QLPreviewController.canPreview(url as NSURL) else { self.fail(result, "recording_unavailable", "此录音无法预览，请尝试导出"); return }
          do { try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default) }
          catch { self.fail(result, "recording_unavailable", "无法播放录音"); return }
          let preview = QLPreviewController(); preview.dataSource = self; preview.delegate = self
          self.recordingPreviewItems[ObjectIdentifier(preview)] = RecordingPreviewItem(url: url); self.recordingPreview = preview
          presenter.present(preview, animated: true); result(nil)
        }
      }
    } }
  }
  private func diagnosticStatus() -> [String: Any] {
    ["enabled": diagnosticsEnabled, "callCount": diagnosticStore.callCount, "updatedAt": diagnosticStore.updatedAt]
  }
  private func scheduleCallDiagnostics(_ call: VoiceCall) {
    guard diagnosticsEnabled, !call.diagnosticSamplingScheduled else { return }
    call.diagnosticSamplingScheduled = true
    for delay in [2.0, 8.0] {
      let task = DispatchWorkItem { [weak self, weak call] in
        guard let self, let call, self.diagnosticsEnabled, self.current === call, call.state == "connected" else { return }
        self.captureCallDiagnostics("connected_sample")
      }
      diagnosticTasks.append(task)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }
  }
  private func captureCallDiagnostics(_ stage: String) {
    guard diagnosticsEnabled, let call = current else { return }
    if diagnosticCallID != call.uuid {
      diagnosticCallID = call.uuid
      audio.beginDiagnostics(call.uuid.uuidString)
    }
    let epoch = diagnosticEpoch, id = call.uuid.uuidString
    let event: [String: Any] = [
      "time": Int64(Date().timeIntervalSince1970 * 1000), "stage": stage,
      "state": call.state, "direction": call.incoming ? "incoming" : "outgoing",
      "media_path": usesBackend(call.account) ? call.mediaRoute.rawValue : "local",
      "callkit_enabled": backend.callkitEnabled, "system_reported": call.systemReported,
      "system_report_pending": call.pendingSystemReports > 0, "audio_session_activated": didActivate,
      "callkit_activation_callbacks": call.diagnosticActivationCount, "callkit_deactivation_callbacks": call.diagnosticDeactivationCount,
      "backend_connected": backend.connected, "local_account_online": online.contains(call.account),
      "application_active": applicationState() == .active,
      "tx_attempt_frames": call.diagnosticTxAttempts, "tx_attempt_bytes": call.diagnosticTxBytes,
      "tx_accepted_frames": call.diagnosticTxAccepted, "tx_rejected_frames": call.diagnosticTxDropped,
      "rx_forwarded_frames": call.diagnosticRxFrames, "rx_forwarded_bytes": call.diagnosticRxBytes,
    ]
    let metadata: [String: Any] = [
      "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
      "app_build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
      "ios_version": UIDevice.current.systemVersion, "device_model": UIDevice.current.model,
      "device_tag": SHA256.hash(data: Data(backend.deviceID.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined(),
    ]
    audio.diagnosticSnapshot(for: id) { [weak self] snapshot in DispatchQueue.main.async {
      guard let self, let snapshot, self.diagnosticsEnabled, self.diagnosticEpoch == epoch else { return }
      self.diagnosticStore.record(callID: id, metadata: metadata, event: event, audio: snapshot)
    } }
  }
  private func shareCallDiagnostics(_ result: @escaping FlutterResult) {
    guard current == nil, preparedOutgoing == nil, !systemHasOtherCall() else { fail(result, "call_in_progress", "通话结束后再导出诊断"); return }
    guard applicationState() == .active else { fail(result, "foreground_required", "请打开 Rindt 后重试"); return }
    guard recordingPreview == nil, recordingShare == nil, !changingDiagnostics else { fail(result, "diagnostics_busy", "请先关闭当前分享页面"); return }
    guard let presenter = recordingPresenter() else { fail(result, "diagnostics_unavailable", "无法打开分享页面"); return }
    do {
      let url = try diagnosticStore.export()
      let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      share.popoverPresentationController?.sourceView = presenter.view
      share.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
      share.completionWithItemsHandler = { [weak self, weak share] _, _, _, _ in
        try? FileManager.default.removeItem(at: url)
        guard let self, self.recordingShare === share else { return }; self.recordingShare = nil
      }
      recordingShare = share; presenter.present(share, animated: true); result(nil)
    } catch { fail(result, diagnosticStore.callCount == 0 ? "no_call_diagnostics" : "diagnostics_unavailable", "请完成一次测试通话后再导出") }
  }
  private func recordingPresenter() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.activationState == .foregroundActive }
    var controller = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let presented = controller?.presentedViewController { controller = presented }
    return controller
  }
  private func closeRecordingPresentation() {
    let preview = recordingPreview, share = recordingShare
    recordingPreview = nil; recordingShare = nil
    if let preview {
      preview.dismiss(animated: false) { [weak self] in self?.recordingPreviewItems.removeValue(forKey: ObjectIdentifier(preview)) }
    }
    share?.dismiss(animated: false)
  }
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { recordingPreviewItems[ObjectIdentifier(controller)] == nil ? 0 : 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { recordingPreviewItems[ObjectIdentifier(controller)] ?? RecordingPreviewItem(url: nil) }
  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    recordingPreviewItems.removeValue(forKey: ObjectIdentifier(controller))
    guard recordingPreview === controller else { return }
    recordingPreview = nil
    if current == nil, preparedOutgoing == nil, !systemHasOtherCall() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
  }
  private func systemHasOtherCall() -> Bool {
    externalCallBusy?() ?? calls.callObserver.calls.contains { !$0.hasEnded && $0.uuid != current?.uuid }
  }
  private func reserveOutgoing(_ account: String) -> Bool {
    guard applicationState() == .active, current == nil, !systemHasOtherCall(), preparedOutgoing == nil || preparedOutgoing?.account == account else { return false }
    if preparedOutgoing == nil {
      let wasReady = outgoingReadyUntil[account] != nil
      clearOutgoingDeadline(account)
      closeRecordingPresentation(); preparedOutgoing = (account, UUID(), wasReady); emitBackendStatus()
    }
    return true
  }
  private func cancelPreparedOutgoing(_ account: String) {
    guard preparedOutgoing?.account == account else { return }
    let keepReady = preparedOutgoing?.wasReady == true && online.contains(account)
      && localSessions[account]?["phase"] as? String == "local" && applicationState() == .active
    preparedOutgoing = nil
    if let queued = queuedTakeovers.removeValue(forKey: account) { fail(queued.1, "login_cancelled", "呼出已取消") }
    if localSessions[account] != nil, current?.account != account {
      if keepReady { beginOutgoingReadyPeriod(account) } else { releaseLocalAccount(account) }
    }
    for (temporary, value) in credentials where value["registerGateway"] as? Bool == false && value["outgoingAccount"] as? String == account && current?.account != temporary { closeAccount(temporary); online.remove(temporary) }
    emitBackendStatus()
  }
  private func prepareLocalAccount(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let account = args["e164"] as? String, !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
    let outgoing = args["purpose"] as? String != "foreground"
    guard !systemHasOtherCall(), current == nil, outgoing || preparedOutgoing == nil, preparedOutgoing == nil || preparedOutgoing?.account == account, !outgoing || reserveOutgoing(account) else { fail(result, "call_in_progress", "已有通话或正在准备外呼"); return }
    let reservation = outgoing ? preparedOutgoing?.id : nil
    takeOverAccount(args) { [weak self] response in
      guard let self else { return }
      if response is FlutterError {
        if outgoing, self.preparedOutgoing?.id == reservation { self.cancelPreparedOutgoing(account) }
        result(response); return
      }
      if outgoing, self.preparedOutgoing?.id != reservation { self.fail(result, "login_cancelled", "呼出已取消"); return }
      if outgoing { self.beginOutgoingReadyPeriod(account) }
      result(response)
    }
  }
  private func clearOutgoingDeadline(_ account: String) {
    outgoingExpiry.removeValue(forKey: account)?.cancel()
    outgoingReadyUntil.removeValue(forKey: account)
    outgoingReadyTokens.removeValue(forKey: account)
  }
  private func beginOutgoingReadyPeriod(_ account: String) {
    if preparedOutgoing?.account == account { preparedOutgoing = nil }
    clearOutgoingDeadline(account)
    // A standalone account stays local, exactly as before. Only a borrowed
    // Jochen account has a deadline and needs returning to the server.
    guard localSessions[account]?["phase"] as? String == "local" else { emitBackendStatus(); return }
    guard current?.account != account else { return }
    guard applicationState() == .active else { releaseLocalAccount(account); return }
    let deadline = Date().addingTimeInterval(outgoingReadyDuration)
    outgoingReadyUntil[account] = deadline
    outgoingReadyTokens[account] = UUID().uuidString
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.outgoingReadyUntil[account] == deadline,
            self.current?.account != account else { return }
      self.releaseLocalAccount(account)
    }
    outgoingExpiry[account] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + outgoingReadyDuration, execute: work)
    reportLocalCallActivity(force: true)
    emitBackendStatus()
  }
  private func reportLocalCallActivity(force: Bool = false) {
    let owned = localSessions.filter { $0.value["phase"] as? String == "local" && $0.value["purpose"] as? String == "outgoing" }
    if owned.isEmpty { activityTimer?.invalidate(); activityTimer = nil; return }
    if activityTimer == nil {
      activityTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.reportLocalCallActivity(force: true) }
    }
    guard backend.connected else { return }
    for (account, entry) in owned {
      guard let sessionID = entry["session_id"] as? String, !activityRequests.contains(account) else { continue }
      let active = current?.account == account && current?.state != "ended"
      // Idle is reported once per state transition. Ordinary status polling
      // and background WebSocket pings never extend the ownership deadline.
      let readyID = active ? nil : outgoingReadyTokens[account]
      guard reportedCallActivity[account] != active || reportedReadyTokens[account] != readyID || (force && active) else { continue }
      activityRequests.insert(account)
      backend.reportAccountActivity(account, sessionID: sessionID, active: active, readyID: readyID) { [weak self] response in
        guard let self else { return }
        self.activityRequests.remove(account)
        guard self.localSessions[account]?["session_id"] as? String == sessionID else { return }
        if case .success = response {
          self.reportedCallActivity[account] = active
          self.reportedReadyTokens[account] = readyID
          // A call may end while its activity request is in flight.
          if (self.current?.account == account && self.current?.state != "ended") != active
              || (!active && self.outgoingReadyTokens[account] != readyID) { self.reportLocalCallActivity() }
        } else if case .failure(let error) = response,
                  JochenClient.code(error) == "session_mismatch", self.current?.account != account {
          self.releaseLocalAccount(account)
        }
      }
    }
  }
  private func acceptsIncoming(_ account: String) -> Bool {
    // Jochen cannot route this number to Telegram/another device while its
    // provider session is borrowed. Receive it locally during this explicit
    // outgoing window so a new call is not silently rejected.
    if localSessions[account]?["phase"] as? String == "local", localSessions[account]?["purpose"] as? String == "outgoing" { return true }
    if backend.incomingAccounts != nil { return backend.acceptsIncoming(account) }
    return credentials[account]?["incomingEnabled"] as? Bool ?? true
  }
  private func declineDeviceCall(account: String, id: String, uuid: UUID? = nil, server: Bool, busy: Bool = true) {
    guard !id.isEmpty else { return }
    let event: [String: Any] = ["type": server ? "device_busy" : "hangup_call", "account": account, "call_id": id]
    if server {
      if busy { backend.send(event) }
    } else if let handle = handles[account], let data = try? JSONSerialization.data(withJSONObject: event), let json = String(data: data, encoding: .utf8) { _ = accountRuntime.send(handle, json: json) }
    let declined = VoiceCall(account: account, number: "", incoming: true, uuid: uuid); declined.id = id; rememberEndedCall(declined)
  }
  private func saveOwnership() throws { try backend.saveAccountSessions(localSessions) }
  private func takeOverAccount(_ args: [String: Any], result: @escaping FlutterResult) {
    guard current == nil, !systemHasOtherCall(), preparedOutgoing == nil || preparedOutgoing?.account == args["e164"] as? String else { fail(result, "call_in_progress", "已有通话"); return }
    guard applicationState() == .active else { fail(result, "foreground_required", "请打开 Rindt 后重试"); return }
    guard let account = args["e164"] as? String, !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
    guard allowsAccountLogin(args, account: account) else { fail(result, backend.accountLoginBlocks[account]?["reason"] ?? "authentication_expired", "请重新登录或手动恢复接听"); return }
    if localSessions[account]?["phase"] as? String == "invalidating" {
      credentials[account] = args
      guard queuedTakeovers[account] == nil else { fail(result, "handoff_pending", "正在更新登录状态，请稍后重试"); return }
      let request = UUID(); queuedTakeovers[account] = (args, result, request)
      reconcileInvalidation(account)
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
        guard let self, self.queuedTakeovers[account]?.2 == request,
              let queued = self.queuedTakeovers.removeValue(forKey: account) else { return }
        self.fail(queued.1, "handoff_pending", "正在更新登录状态，请稍后重试")
      }
      return
    }
    if localSessions[account]?["phase"] as? String == "releasing" {
      if !ownershipRequests.contains(account), !stoppingAccounts.contains(account), pendingAccountStops[account] == nil,
         !backend.connected, backend.canTakeOverOffline {
        // A finished offline call can be followed by another. Reuse its
        // unreturned lease only after every older release request has finished.
        localSessions[account]?["phase"] = "local"
        localSessions[account]?["purpose"] = args["purpose"] as? String ?? "outgoing"
        try? saveOwnership(); startOwnedAccount(args, account: account, result: result); return
      }
      guard queuedTakeovers[account] == nil else { fail(result, "handoff_pending", "正在连接手机语音"); return }
      let request = UUID(); queuedTakeovers[account] = (args, result, request)
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
        guard let self, self.queuedTakeovers[account]?.2 == request,
              let queued = self.queuedTakeovers.removeValue(forKey: account) else { return }
        self.fail(queued.1, "handoff_pending", "通话交接尚未完成，请稍后重试")
      }
      reconcileOwnership(allowDisconnectedRelease: true)
      return
    }
    guard !ownershipRequests.contains(account), !stoppingAccounts.contains(account) else {
      fail(result, "handoff_pending", "正在连接手机语音"); return
    }
    if !backend.configured { login(args, result: result); return }
    if localSessions[account]?["phase"] as? String == "local", handles[account] != nil {
      selected = account
      let purpose = args["purpose"] as? String ?? "outgoing"
      if purpose == "outgoing", localSessions[account]?["purpose"] as? String != purpose { localSessions[account]?["needsAcquire"] = true }
      localSessions[account]?["purpose"] = purpose
      try? saveOwnership()
      reconcileOwnership()
      if online.contains(account) { result(["loggedIn": true, "status": "online"]) }
      else { login(args, result: result) }
      return
    }
    let sessionID = UUID().uuidString
    localSessions[account] = ["session_id": sessionID, "phase": "acquiring", "purpose": args["purpose"] as? String ?? "outgoing", "needsAcquire": true]
    do { try saveOwnership() }
    catch { localSessions.removeValue(forKey: account); fail(result, "settings_save_failed", "无法保存通话交接状态"); return }
    online.remove(account); selected = account; accountKeys[account] = args["accountKey"] as? String ?? account
    ownershipRequests.insert(account); emitStatus(account, state: "connecting"); emitBackendStatus()
    let begin: (Result<Void, Error>) -> Void = { [weak self] response in
      guard let self, self.localSessions[account]?["session_id"] as? String == sessionID else { return }
      self.ownershipRequests.remove(account)
      if let block = self.backend.accountLoginBlocks[account] {
        self.reconcileInvalidation(account)
        self.fail(result, block["reason"] ?? "authentication_expired", "请重新登录或手动恢复接听"); return
      }
      switch response {
      case .failure(let error):
        let code = JochenClient.code(error)
        if ["account_busy", "session_owned", "session_mismatch", "unsupported_server", "unauthorized", "invalid_request", "tls_error", "invalid_configuration"].contains(code) {
          self.localSessions.removeValue(forKey: account); try? self.saveOwnership()
          self.emitStatus(account, state: "failed", errorCode: code)
        } else { self.releaseLocalAccount(account) }
        self.fail(result, code, "无法交接通话，请稍后重试")
      case .success:
        if self.takeoverCancelled.remove(account) != nil || self.applicationState() != .active {
          self.releaseLocalAccount(account); self.fail(result, "login_cancelled", "连接已取消"); return
        }
        self.localSessions[account]?["phase"] = "local"
        try? self.saveOwnership(); self.startOwnedAccount(args, account: account, result: result)
      }
      self.emitBackendStatus()
    }
    if !backend.connected, backend.canTakeOverOffline {
      // Only a user's foreground action permits taking over an unreachable
      // server. Reconnecting WebSocket/status events never initiate this.
      begin(.success(()))
    } else {
      backend.acquireAccount(account, sessionID: sessionID, userInitiated: true) { [weak self] response in
        guard let self, self.localSessions[account]?["session_id"] as? String == sessionID else { return }
        if case .failure(let error) = response, JochenClient.isNetworkUnavailable(error) {
          // This is still the same explicit foreground takeover requested by
          // the user. A timeout may have paused Jochen already: retain this
          // session ID and reconcile it when connectivity returns.
          self.backend.markNetworkUnavailable(error)
          begin(.success(())); return
        }
        if case .success = response { self.localSessions[account]?["needsAcquire"] = false }
        begin(response)
      }
    }
  }
  private func startOwnedAccount(_ args: [String: Any], account: String, result: @escaping FlutterResult) {
    receptionRestoreErrors.removeValue(forKey: account)
    emitBackendStatus()
    var local = args; local["forceReconnect"] = true
    login(local) { [weak self] response in
      guard let self else { return }
      if let error = response as? FlutterError { self.releaseLocalAccount(account); result(error) }
      else { result(response) }
    }
  }
  private func continueQueuedTakeover(_ account: String) {
    guard !ownershipRequests.contains(account), !stoppingAccounts.contains(account), pendingAccountStops[account] == nil,
          let queued = queuedTakeovers.removeValue(forKey: account) else { return }
    takeOverAccount(queued.0, result: queued.1)
  }
  private func returnIdleLocalAccounts() {
    for account in Array(localSessions.keys) where current?.account != account {
      releaseLocalAccount(account)
    }
  }
  private func releaseLocalAccount(_ account: String, completion: (() -> Void)? = nil) {
    if backend.accountLoginBlocks[account] != nil, localSessions[account]?["purpose"] as? String != "restore" {
      clearOutgoingDeadline(account)
      if localSessions[account]?["phase"] as? String == "blocked", current?.account != account {
        closeAccount(account); localSessions.removeValue(forKey: account); try? saveOwnership()
      } else { reconcileInvalidation(account) }
      completion?(); return
    }
    clearOutgoingDeadline(account)
    reportedCallActivity.removeValue(forKey: account)
    reportedReadyTokens.removeValue(forKey: account)
    if preparedOutgoing?.account == account { preparedOutgoing = nil; emitBackendStatus() }
    guard localSessions[account] != nil else { completion?(); return }
    if ownershipRequests.contains(account) {
      if localSessions[account]?["phase"] as? String != "releasing" { takeoverCancelled.insert(account) }
      completion?(); return
    }
    guard !stoppingAccounts.contains(account) else { completion?(); return }
    stoppingAccounts.insert(account)
    localSessions[account]?["phase"] = "releasing"
    reportLocalCallActivity()
    try? saveOwnership()
    loginRequests.removeValue(forKey: account)
    loginResults.removeValue(forKey: account)?(FlutterError(code: "login_cancelled", message: "连接已取消", details: nil))
    online.remove(account); emitStatus(account, state: "offline"); emitBackendStatus()
    if returnTasks[account] == nil {
      returnTasks[account] = UIApplication.shared.beginBackgroundTask(withName: "Return voice account") { [weak self] in self?.endReturnTask(account) }
    }
    let finish = { [weak self] in
      guard let self else { return }
      self.stoppingAccounts.remove(account)
      self.continueQueuedTakeover(account)
      self.reconcileOwnership(allowDisconnectedRelease: true); self.emitBackendStatus(); completion?()
    }
    closeAccount(account, completion: finish)
  }
  private func closeAccount(_ account: String, completion: @escaping () -> Void = {}) {
    if pendingAccountStops[account] != nil { pendingAccountStops[account]?.append(completion); return }
    guard let handle = handles.removeValue(forKey: account) else { completion(); return }
    updatePollTimer()
    pendingAccountStops[account] = [completion]
    let runtime = accountRuntime
    DispatchQueue.global(qos: .userInitiated).async {
      runtime.stop(handle)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        let callbacks = self.pendingAccountStops.removeValue(forKey: account) ?? []
        callbacks.forEach { $0() }
      }
    }
  }
  private func endReturnTask(_ account: String) {
    if let task = returnTasks.removeValue(forKey: account), task != .invalid { UIApplication.shared.endBackgroundTask(task) }
  }
  private func reconcileOwnership(allowDisconnectedRelease: Bool = false) {
    guard backend.configured, backend.connected || allowDisconnectedRelease else { return }
    for (account, entry) in localSessions {
      if ["invalidating", "blocked"].contains(entry["phase"] as? String ?? "") { reconcileInvalidation(account); continue }
      guard !ownershipRequests.contains(account), !stoppingAccounts.contains(account),
            let sessionID = entry["session_id"] as? String else { continue }
      let releasing = entry["phase"] as? String == "releasing"
      if releasing, current?.account == account { continue }
      if releasing, receptionHints[account]?["owner"] == "other_device" {
        receptionRestoreErrors[account] = "session_owned"; endReturnTask(account); continue
      }
      let needsAcquire = entry["needsAcquire"] as? Bool == true
      let sendRelease = releasing
      guard backend.connected || releasing else { continue }
      guard releasing || needsAcquire else { continue }
      ownershipRequests.insert(account)
      let completion: (Result<Void, Error>) -> Void = { [weak self] response in
        guard let self, self.localSessions[account]?["session_id"] as? String == sessionID else { return }
        self.ownershipRequests.remove(account)
        if self.localSessions[account]?["phase"] as? String == "invalidating" { self.reconcileInvalidation(account); return }
        switch response {
        case .success:
          if sendRelease {
            if entry["purpose"] as? String == "restore" { self.clearLoginBlock(account) }
            self.endReturnTask(account)
            self.localSessions.removeValue(forKey: account)
            self.receptionHints[account] = ["owner": "server", "state": "connecting"]
            self.receptionRestoreErrors.removeValue(forKey: account)
            try? self.saveOwnership()
            self.emitStatus(account, state: "connecting")
            self.backend.refreshRegistration()
          } else {
            self.localSessions[account]?["needsAcquire"] = false
            self.reportedCallActivity.removeValue(forKey: account)
            self.reportLocalCallActivity(force: true)
            try? self.saveOwnership()
            if self.takeoverCancelled.remove(account) != nil { self.releaseLocalAccount(account) }
          }
        case .failure(let error):
          if releasing {
            self.receptionRestoreErrors[account] = JochenClient.code(error)
            self.endReturnTask(account)
            if !self.backend.canTakeOverOffline, let queued = self.queuedTakeovers.removeValue(forKey: account) {
              self.fail(queued.1, JochenClient.code(error), "通话交接尚未完成，请稍后重试")
            }
          }
          // Preserve the durable obligation across disconnects and launches.
          // Never tear down a local call because a server request failed.
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.reconcileOwnership() }
        }
        self.continueQueuedTakeover(account)
        self.emitBackendStatus()
      }
      emitBackendStatus()
      if sendRelease { backend.releaseAccount(account, sessionID: sessionID, explicitRestore: entry["purpose"] as? String == "restore", completion: completion) }
      else { backend.acquireAccount(account, sessionID: sessionID, completion: completion) }
    }
  }
  private func login(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let account = args["e164"] as? String, !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
    guard allowsAccountLogin(args, account: account) else { fail(result, backend.accountLoginBlocks[account]?["reason"] ?? "authentication_expired", "请重新登录或手动恢复接听"); return }
    if localSessions[account]?["phase"] as? String == "invalidating" { credentials[account] = args; fail(result, "handoff_pending", "正在更新登录状态，请稍后重试"); return }
    loginRequests.removeValue(forKey: account)
    loginResults.removeValue(forKey: account)?(FlutterError(code: "login_replaced", message: "登录请求已更新", details: nil))
    selected = account
    prepareAccount(args)
    if usesBackend(account) {
      backend.connect()
      // Selecting a Jochen account does not perform an upstream login. Its
      // readiness comes from account events and may remain offline indefinitely.
      let ready = online.contains(account)
      let state = accountStates[account] ?? (ready ? "online" : "offline")
      emitStatus(account, state: state)
      result(["loggedIn": ready, "status": state, "authExpired": accountAuthExpired[account] ?? false, "errorCode": accountErrorCodes[account] ?? ""])
      return
    }
    if online.contains(account) { emitStatus(account, state: "online"); result(["loggedIn": true, "status": "online"]); return }
    let request = UUID()
    loginRequests[account] = request
    loginResults[account] = result
    DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
      guard let self, self.loginRequests[account] == request, let callback = self.loginResults.removeValue(forKey: account) else { return }
      self.loginRequests.removeValue(forKey: account)
      self.fail(callback, "login_timeout", "语音连接超时，请检查账号和网络")
    }
  }
  private func prepareAccount(_ args: [String: Any]) {
    guard let account = args["e164"] as? String else { return }
    if current?.account == account { return }
    guard allowsAccountLogin(args, account: account) else {
      let reason = backend.accountLoginBlocks[account]?["reason"] ?? "authentication_expired"
      emitStatus(account, state: "paused", authExpired: reason == "authentication_expired", errorCode: reason); return
    }
    accountKeys[account] = args["accountKey"] as? String ?? account
    if let previous = credentials[account], handles[account] != nil {
      let changed = args["forceReconnect"] as? Bool == true || ["password", "sipPwd", "rootDer"].contains { (previous[$0] as? String) != (args[$0] as? String) }
        || (previous["registerGateway"] as? Bool ?? true) != (args["registerGateway"] as? Bool ?? true)
      if changed {
        credentials[account] = args; online.remove(account)
        closeAccount(account) { [weak self] in
          guard let self, let latest = self.credentials[account] else { return }
          self.prepareAccount(latest)
        }
        return
      }
    }
    credentials[account] = args
    if pendingAccountStops[account] != nil { return }
    if let phase = localSessions[account]?["phase"] as? String, phase != "local" { return }
    if usesBackend(account) { if online.contains(account) { emitStatus(account, state: "online") }; return }
    guard handles[account] == nil, let root = args["rootDer"] as? String,
          let der = Data(base64Encoded: root), !der.isEmpty else { return }
    do {
      let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let ca = directory.appendingPathComponent("router-ca.pem")
      let pem = "-----BEGIN CERTIFICATE-----\n\(root)\n-----END CERTIFICATE-----\n"
      try pem.write(to: ca, atomically: true, encoding: .utf8)
      let value: [String: Any] = ["ca_path": ca.path, "register_gateway": args["registerGateway"] as? Bool ?? true, "account": ["E164": account, "PhoneLoginToken": args["password"] ?? "", "SIPPassword": args["sipPwd"] ?? "", "DeviceId": backend.deviceID]]
      let data = try JSONSerialization.data(withJSONObject: value)
      if let json = String(data: data, encoding: .utf8) {
        let handle = accountRuntime.start(json)
        if handle != 0 {
          handles[account] = handle
          updatePollTimer()
        }
      }
    } catch { emitStatus(account, state: "failed", detail: error.localizedDescription) }
  }
  private func ownsLocalAccount(_ account: String) -> Bool { localSessions[account] != nil && localSessions[account]?["serverOnly"] as? Bool != true }
  private func usesBackend(_ account: String) -> Bool { !ownsLocalAccount(account) && backend.configured && (credentials[account]?["registerGateway"] as? Bool ?? true) }
  private func stopDirect() {
    for account in Array(handles.keys) { closeAccount(account) }; online.removeAll()
    for callback in loginResults.values { callback(FlutterError(code: "connection_changed", message: "语音连接已切换", details: nil)) }; loginResults.removeAll(); loginRequests.removeAll()
  }
  func poll() {
    for (account, handle) in handles {
      for _ in 0..<128 {
        guard handles[account] == handle, var event = accountRuntime.poll(handle) else { break }
        event["account"] = account; event["_source"] = "local"; self.event(event)
      }
    }
    if let call = current, call.mediaHandle != 0 {
      let handle = call.mediaHandle, revision = call.mediaRevision
      for _ in 0..<128 {
        guard current === call, call.mediaHandle == handle, call.mediaRevision == revision,
              let event = directMedia.poll(handle) else { break }
        localMediaEvent(event, call: call)
      }
    }
  }
  private func emitStatus(_ account: String, state: String, detail: String = "", authExpired: Bool? = nil, errorCode: String? = nil) {
    accountStates[account] = state
    if let authExpired { accountAuthExpired[account] = authExpired }
    if let errorCode { accountErrorCodes[account] = errorCode }
    if state == "online" { online.insert(account); loginRequests.removeValue(forKey: account); loginResults.removeValue(forKey: account)?(["loggedIn": true, "status": "online"]) }
    else { online.remove(account) }
    emit("accountStatus", ["accountKey": accountKeys[account] ?? account, "owner": usesBackend(account) ? "server" : "local", "state": state, "detail": detail, "authExpired": accountAuthExpired[account] ?? false, "errorCode": accountErrorCodes[account] ?? ""])
  }
  func event(_ event: [String: Any]) {
    let type = event["type"] as? String ?? ""
    let account = event["account"] as? String ?? selected
    let serverEvent = event["_source"] as? String == "server"
    if serverEvent, let revision = event["credential_revision"] as? String,
       let currentRevision = credentials[account]?["httpCredentialRevision"] as? String,
       !revision.isEmpty, !currentRevision.isEmpty, revision != currentRevision { return }
    let terminalCode = event["error_code"] as? String ?? ""
    if ["session_replaced", "authentication_expired"].contains(terminalCode)
        || (type == "auth" && event["state"] as? String == "expired") {
      let reason = terminalCode == "session_replaced" ? terminalCode : "authentication_expired"
      if serverEvent { recordReceptionHint(event) }
      invalidateAccount(account, reason: reason, revision: event["credential_revision"] as? String)
      return
    }
    if backend.accountLoginBlocks[account] != nil, ["ready", "status", "account_control", "auth"].contains(type) { return }
    if serverEvent, let route = event["effective_incoming_route"] as? String, ["ios", "telegram", "none"].contains(route) { incomingRoutes[account] = route; emitBackendStatus() }
    if serverEvent, ["ready", "status", "account_control", "auth"].contains(type) { recordReceptionHint(event) }
    if serverEvent, ownsLocalAccount(account), type == "call", event["state"] as? String == "ringing", event["direction"] as? String != "outgoing" {
      declineDeviceCall(account: account, id: event["call_id"] as? String ?? "", server: true, busy: current != nil || preparedOutgoing != nil || systemHasOtherCall()); return
    }
    if serverEvent, ownsLocalAccount(account), ["ready", "status", "account_control", "auth", "call", "call_audio", "call_media", "error"].contains(type) { return }
    if event["_source"] as? String == "local", usesBackend(account) { return }
    switch type {
    case "snapshot":
      let statuses = event["accounts"] as? [[String: Any]] ?? []
      for status in statuses {
        if let account = status["account"] as? String, let revision = status["credential_revision"] as? String,
           let latest = credentials[account]?["httpCredentialRevision"] as? String,
           !latest.isEmpty, !revision.isEmpty, latest != revision { continue }
        recordReceptionHint(status)
        if let account = status["account"] as? String, let route = status["effective_incoming_route"] as? String { incomingRoutes[account] = route }
      }
      emitBackendStatus()
      let present = Set(statuses.compactMap { $0["account"] as? String })
      for number in Array(online) where usesBackend(number) && !present.contains(number) {
        emitStatus(number, state: "offline")
      }
      for status in statuses {
        let number = status["account"] as? String ?? ""
        if let revision = status["credential_revision"] as? String,
           let latest = credentials[number]?["httpCredentialRevision"] as? String,
           !latest.isEmpty, !revision.isEmpty, latest != revision { continue }
        guard !ownsLocalAccount(number) else { continue }
        if status["auth_expired"] as? Bool == true || ["session_replaced", "authentication_expired"].contains(status["error_code"] as? String ?? "") {
          invalidateAccount(number, reason: status["error_code"] as? String == "session_replaced" ? "session_replaced" : "authentication_expired", revision: status["credential_revision"] as? String)
          continue
        }
        guard backend.accountLoginBlocks[number] == nil else { continue }
        let state = status["state"] as? String ?? "offline"
        emitStatus(number, state: ["ready", "online"].contains(state) ? "online" : state,
                   authExpired: status["auth_expired"] as? Bool, errorCode: status["error_code"] as? String)
      }
      let active = event["calls"] as? [[String: Any]] ?? []
      for call in active { var value = call; value["type"] = "call"; value["_source"] = "server"; self.event(value) }
      if let call = current, usesBackend(call.account), !call.id.isEmpty {
        if active.contains(where: { ($0["call_id"] as? String) == call.id && ($0["account"] as? String) == call.account }) {
          cancelDisconnectTimeout()
        } else { endCall(reason: "通话已经结束") }
      }
    case "ready":
      emitStatus(account, state: "online", authExpired: event["auth_expired"] as? Bool == true ? true : nil, errorCode: "")
    case "status", "account_control":
      let state = event["state"] as? String ?? ((event["error"] as? String ?? "").isEmpty ? "offline" : "failed")
      emitStatus(account, state: state, authExpired: event["auth_expired"] as? Bool == true ? true : nil, errorCode: event["error_code"] as? String ?? (state == "failed" ? "connection_failed" : ""))
    case "auth":
      let state = event["state"] as? String ?? "unknown"
      let expired: Bool? = state == "expired" ? true : state == "valid" ? false : nil
      emitStatus(account, state: accountStates[account] ?? "offline", authExpired: expired)
    case "sms":
      guard let text = event["text"] as? String, let sender = event["sender"] as? String, !text.isEmpty else { return }
      let id = event["event_id"] as? String ?? UUID().uuidString
      let messageKey = event["message_key"] as? String ?? ""
      let identities = messageIdentities(id, account: account, messageKey: messageKey)
      let duplicate = rememberIdentities(identities, seen: &seenMessages, order: &seenMessageOrder)
      let notificationPresented = identities.contains { presentedMessages.contains($0) }
      if notificationPresented { _ = rememberIdentities(identities, seen: &presentedMessages, order: &presentedMessageOrder) }
      if duplicate {
        if applicationState() == .active, notificationPresented { acknowledgeDelivery(event["delivery_id"] as? String ?? "") }
        return
      }
      let source = event["source"] as? String ?? "live"
      // Receipt/storage is not presentation: Flutter claims this only when it
      // can actually show the toast. Until then, APNs remains the fallback.
      let now = Int64(Date().timeIntervalSince1970 * 1000)
      let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
      let received = (event["received_at"] as? String).flatMap(formatter.date(from:))
      let time = received.map { Int64($0.timeIntervalSince1970 * 1000) } ?? now
      emit("smsMessage", ["accountKey": accountKeys[account] ?? account, "messageId": id, "messageKey": messageKey, "userId": sender, "text": text, "time": time, "sentTime": time, "read": false, "source": source, "notificationPresented": notificationPresented, "deliveryId": event["delivery_id"] as? String ?? ""])
    case "call_media": break // New calls use either full local ownership or server relay.
    case "call_audio":
      guard let call = current, call.account == account, call.id == event["call_id"] as? String,
            !usesBackend(account) || call.mediaRoute == .relay,
            let encoded = event["audio"] as? String, let data = Data(base64Encoded: encoded) else { return }
      if diagnosticsEnabled { call.diagnosticRxFrames += 1; call.diagnosticRxBytes += data.count }
      audio.receive(data)
    case "call": callEvent(event, account: account)
    case "error":
      if let call = current, event["request_id"] as? String == call.requestID { endCall(reason: event["error"] as? String ?? "Jochen 通话请求失败") }
    default: break
    }
  }
  private func callEvent(_ event: [String: Any], account: String) {
    let rawID = event["call_id"] as? String ?? ""
    let id = rawID == "0" ? "" : rawID
    let state = event["state"] as? String ?? ""
    let incoming = event["direction"] as? String != "outgoing"
    let requestID = event["request_id"] as? String ?? ""
    // A cancelled dial can produce its result after the next dial starts. The
    // provider call ID is not assigned yet, so account/ID matching alone fails.
    if !incoming, let call = current {
      guard !call.incoming, requestID == call.requestID else { return }
    }
    let uuid = (event["call_uuid"] as? String).flatMap(UUID.init(uuidString:))
    if state == "ringing", incoming, hasEndedCall(uuid: uuid, account: account, id: id) { return }
    if current == nil, ["ended", "dial_rejected", "prepare_dial", "prepare_answer", "media_connect", "media_closed"].contains(state) {
      let ended = VoiceCall(account: account, number: "", incoming: incoming, uuid: uuid)
      ended.id = id; rememberEndedCall(ended); return
    }
    if state == "ringing", incoming {
      let otherCall = current.map { $0.account != account || (!$0.id.isEmpty && !id.isEmpty && $0.id != id) } ?? false
      if otherCall || (current == nil && (preparedOutgoing != nil || systemHasOtherCall() || !acceptsIncoming(account))) {
        declineDeviceCall(account: account, id: id, uuid: uuid, server: event["_source"] as? String == "server" || usesBackend(account), busy: otherCall || preparedOutgoing != nil || systemHasOtherCall()); return
      }
    }
    if current == nil && state == "ringing" && incoming {
      closeRecordingPresentation()
      let call = VoiceCall(account: account, number: Self.peerNumber(event["peer"] as? String ?? ""), incoming: true, uuid: uuid)
      if let delivery = event["delivery_id"] as? String { call.deliveryIDs.insert(delivery) }
      call.id = id; current = call
      reportIncoming(call, completion: {})
    }
    guard let call = current, call.account == account else { return }
    if !call.id.isEmpty, !id.isEmpty, call.id != id { return }
    if let delivery = event["delivery_id"] as? String { call.deliveryIDs.insert(delivery) }
    if call.systemReported { acknowledgeCallDelivery(call) }
    if !id.isEmpty { call.id = id }
    if incoming, state == "ringing", ["connecting", "connected"].contains(call.state) { return }
    if let number = event["peer"] as? String, !number.isEmpty { call.number = Self.peerNumber(number) }
    if usesBackend(account) { call.mediaRoute = .relay }
    switch state {
    case "ringing": call.state = call.incoming ? "incoming" : "ringing"
    case "dialing": call.state = "dialing"
    case "answering": call.state = "connecting"
    case "connected":
      call.state = "connected";
      scheduleCallDiagnostics(call)
      answerAction?.fulfill(); answerAction = nil
      if call.mediaRoute == .direct { sendDirectMedia("call_media_accept", call: call) }
      if call.systemReported && !call.incoming { provider?.reportOutgoingCall(with: call.uuid, connectedAt: Date()) }
      startCallAudioIfAllowed()
    case "ended": endCall(reason: event["reason"] as? String); return
    default:
      if !state.isEmpty { endCall(reason: event["error"] as? String ?? state); return }
    }
    if !call.incoming, !call.id.isEmpty, let callback = dialResult { dialResult = nil; callback(["callId": call.localID, "state": call.state]) }
    emitCall()
  }
  func startOutgoingCall(_ call: VoiceCall) {
    guard current === call else { return }
    captureCallDiagnostics("outgoing_requested")
    if provider != nil {
      let action = CXStartCallAction(call: call.uuid, handle: CXHandle(type: .phoneNumber, value: call.number))
      calls.request(CXTransaction(action: action)) { [weak self] error in DispatchQueue.main.async {
        guard let self, error != nil, self.current?.uuid == call.uuid else { return }
        // A rejected transaction affects this call, not PushKit registration
        // or future CallKit attempts. Do not disable system calling globally.
        call.systemReported = false
        self.sendDial(call); self.emitBackendStatus(["callkitErrorCode": "callkit_unavailable"])
      } }
    } else { sendDial(call) }
    callTimeout(call.uuid, seconds: 60)
  }
  private func sendDial(_ call: VoiceCall) {
    guard current?.uuid == call.uuid, !call.dialSent else { return }; call.dialSent = true
    command("dial_call", extra: ["number": call.number, "display_name": credentials[call.account]?["registerGateway"] as? Bool == false ? call.account : ""])
  }
  private func command(_ type: String, extra: [String: Any] = [:]) {
    guard let call = current else { return }
    var event: [String: Any] = ["type": type, "account": call.account, "call_id": call.id, "request_id": call.requestID, "mode": "bridge"]
    extra.forEach { event[$0.key] = $0.value }
    if usesBackend(call.account) {
      if ["dial_call", "answer_call"].contains(type) {
        event["media_mode"] = "relay"
        call.mediaRoute = .relay
      }
      if ["call_audio", "call_dtmf"].contains(type) {
        if call.mediaRoute == .direct { sendDirectMedia(type, call: call, extra: extra); return }
        guard call.mediaRoute == .relay else { return }
      }
      let mediaRevision = event["media_revision"] as? Int
      backend.send(event) { [weak self] error in
        if let self, self.diagnosticsEnabled, self.current === call, type == "call_audio" {
          if error == nil { call.diagnosticTxAccepted += 1 } else { call.diagnosticTxDropped += 1 }
        }
        guard let self, let error, !["call_audio", "call_media_ready"].contains(type),
              self.current?.uuid == call.uuid else { return }
        if type == "call_media_fallback" {
          guard call.mediaRevision == mediaRevision, call.mediaRoute == .awaitingRelay else { return }
        }
        self.endCall(reason: error.localizedDescription)
      }
    } else if let handle = handles[call.account], let data = try? JSONSerialization.data(withJSONObject: event), let text = String(data: data, encoding: .utf8) {
      let ok = accountRuntime.send(handle, json: text)
      if diagnosticsEnabled, type == "call_audio" {
        if ok != 0 { call.diagnosticTxAccepted += 1 } else { call.diagnosticTxDropped += 1 }
      }
      if ok == 0 && type != "call_audio" { endCall(reason: "语音连接不可用") }
    }
  }
  private func stopCallMedia(_ call: VoiceCall) {
    let handle = call.mediaHandle
    call.mediaHandle = 0
    if handle != 0 {
      updatePollTimer()
      directMedia.stop(handle)
    }
  }
  private func mediaOffer(_ event: [String: Any], account: String) {
    guard let call = current, usesBackend(account), call.account == account,
          let id = event["call_id"] as? String, !id.isEmpty, id != "0",
          call.id.isEmpty || call.id == id,
          let revision = event["media_revision"] as? Int, revision > 0 else { return }
    if !call.incoming {
      guard event["request_id"] as? String == call.requestID else { return }
    }
    if event["state"] as? String == "relay" {
      guard revision == call.mediaRevision, call.mediaRoute == .awaitingRelay else { return }
      stopCallMedia(call)
      call.mediaRoute = .relay; emitCall(); return
    }
    guard event["state"] as? String == "offer", revision > call.mediaRevision else { return }
    stopCallMedia(call)
    backend.discardMediaCommands(account: call.account, callID: call.id)
    call.id = id; call.mediaRevision = revision; call.mediaRoute = .awaitingDirect
    do {
      let value: [String: Any] = [
        "ca_path": try directMedia.pinnedCAPath(), "account": call.account,
        "call_id": call.id, "media_revision": revision,
        "media_fields": event["media_fields"] ?? [:],
        "codec_payload_type": event["codec_payload_type"] ?? -1,
        "accepted": call.state == "connected"
      ]
      call.mediaHandle = directMedia.start(value)
      if call.mediaHandle == 0 { requestMediaFallback(call) }
      else { updatePollTimer() }
    } catch { requestMediaFallback(call) }
    emitCall()
  }
  private func localMediaEvent(_ event: [String: Any], call: VoiceCall) {
    guard current === call, call.mediaHandle != 0,
          event["account"] as? String == call.account,
          event["call_id"] as? String == call.id,
          event["media_revision"] as? Int == call.mediaRevision else { return }
    switch event["type"] as? String {
    case "media_state":
      if event["state"] as? String == "ready", call.mediaRoute == .awaitingDirect {
        call.mediaRoute = .direct
        if call.state == "connected" { sendDirectMedia("call_media_accept", call: call) }
        command("call_media_ready", extra: ["media_revision": call.mediaRevision])
        emitCall()
      } else if event["state"] as? String == "failed", [.awaitingDirect, .direct].contains(call.mediaRoute) {
        // The native worker reports failure only after both TLS connections
        // have closed. The server then explicitly authorizes its relay route.
        stopCallMedia(call); requestMediaFallback(call)
      }
    case "call_audio":
      guard call.mediaRoute == .direct, let encoded = event["audio"] as? String,
            let pcm = Data(base64Encoded: encoded) else { return }
      if diagnosticsEnabled { call.diagnosticRxFrames += 1; call.diagnosticRxBytes += pcm.count }
      audio.receive(pcm)
    default: break
    }
  }
  private func requestMediaFallback(_ call: VoiceCall) {
    guard current === call, call.mediaRoute != .awaitingRelay else { return }
    call.mediaRoute = .awaitingRelay
    command("call_media_fallback", extra: ["media_revision": call.mediaRevision])
    emitCall()
  }
  private func sendDirectMedia(_ type: String, call: VoiceCall, extra: [String: Any] = [:]) {
    guard current === call, call.mediaHandle != 0, call.mediaRoute == .direct else { return }
    var value: [String: Any] = ["type": type, "call_id": call.id, "media_revision": call.mediaRevision]
    extra.forEach { value[$0.key] = $0.value }
    // A full native input queue can drop a real-time frame. Transport failure
    // is reported separately after closure, so it must not start relay here.
    let accepted = directMedia.send(call.mediaHandle, event: value)
    if diagnosticsEnabled, type == "call_audio" {
      if accepted { call.diagnosticTxAccepted += 1 } else { call.diagnosticTxDropped += 1 }
    }
  }
  private func answer() {
    guard let call = current, call.state == "incoming" else { return }
    call.state = "connecting"; command("answer_call"); emitCall()
    callTimeout(call.uuid, seconds: 30)
  }
  private func emitCall(_ description: String = "") {
    guard let call = current else { return }
    if call.state != "ended" {
      clearOutgoingDeadline(call.account)
      reportLocalCallActivity()
    }
    captureCallDiagnostics("call_state")
    emit("callState", ["callId": call.localID, "state": call.state, "number": call.number, "accountKey": accountKeys[call.account] ?? call.account, "recording": call.recording, "recordingStartedAt": call.recordingStartedAt ?? 0, "recordingPath": call.recordingPath ?? "", "recordingIds": call.recordingIds, "callUUID": call.uuid.uuidString, "muted": call.muted, "speaker": call.speaker, "systemIncomingPresentation": call.systemIncomingPresentation, "mediaMode": usesBackend(call.account) ? call.mediaRoute.rawValue : "local", "description": description])
  }
  private func endCall(reason: String? = nil, report: Bool = true, systemReason: CXCallEndedReason = .remoteEnded) {
    guard let call = current else { return }
    cancelDisconnectTimeout()
    stopCallMedia(call)
    backend.discardMediaCommands(account: call.account, callID: call.id)
    rememberEndedCall(call)
    call.state = "ended"; call.recording = false; call.recordingStartedAt = nil; emitCall(reason ?? "")
    if report && call.systemReported { provider?.reportCall(with: call.uuid, endedAt: Date(), reason: systemReason) }
    answerAction?.fail(); answerAction = nil
    if let callback = dialResult { dialResult = nil; fail(callback, "dial_failed", reason ?? "通话已结束") }
    diagnosticTasks.forEach { $0.cancel() }; diagnosticTasks.removeAll()
    finishSpeakerRequest(.failure(NSError(domain: "RindtAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "通话已结束"])))
    proximityMonitoring(false)
    audio.stop(deactivate: !call.systemReported); audio.setMuted(false); audioInterrupted = false; current = nil
    if backend.accountLoginBlocks[call.account] != nil {
      closeAccount(call.account)
      if localSessions[call.account] != nil { releaseLocalAccount(call.account) }
    } else if localSessions[call.account] != nil {
      if localSessions[call.account]?["purpose"] as? String == "outgoing", applicationState() == .active {
        beginOutgoingReadyPeriod(call.account)
      } else { releaseLocalAccount(call.account) }
    }
  }
  private func rememberEndedCall(_ call: VoiceCall) {
    endedCalls.removeAll { Date().timeIntervalSince($0.time) > 120 || $0.uuid == call.uuid }
    endedCalls.append((call.uuid, call.account, call.id, Date()))
    if endedCalls.count > 100 { endedCalls.removeFirst() }
  }
  private func hasEndedCall(uuid: UUID?, account: String, id: String) -> Bool {
    endedCalls.removeAll { Date().timeIntervalSince($0.time) > 120 }
    return endedCalls.contains { $0.uuid == uuid || (!id.isEmpty && id != "0" && $0.account == account && $0.id == id) }
  }
  private static func peerNumber(_ value: String) -> String {
    var number = value
    for prefix in ["[username:", "username:", "sip:", "tel:"] where number.hasPrefix(prefix) { number.removeFirst(prefix.count) }
    return String(number.prefix { $0 != "@" && $0 != ";" && $0 != "]" })
  }
  private func callTimeout(_ uuid: UUID, seconds: Double) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      guard let self, self.current?.uuid == uuid, self.current?.state != "connected" else { return }
      self.command("hangup_call"); self.endCall(reason: "通话连接超时")
    }
  }
  private func permission(_ completion: @escaping (Bool) -> Void) {
    AVAudioSession.sharedInstance().requestRecordPermission { allowed in DispatchQueue.main.async { completion(allowed) } }
  }
  private func fail(_ result: FlutterResult, _ code: String, _ message: String) { result(FlutterError(code: code, message: message, details: nil)) }

  private func configureSystemCalling() {
    if backend.callkitEnabled {
      if provider == nil {
        let configuration = CXProviderConfiguration(localizedName: "Rindt")
        configuration.supportsVideo = false; configuration.maximumCallsPerCallGroup = 1; configuration.maximumCallGroups = 1
        configuration.supportedHandleTypes = [.phoneNumber, .generic]
        let provider = CXProvider(configuration: configuration); provider.setDelegate(self, queue: .main); self.provider = provider
      }
      if backend.configured {
        let push = registry ?? PKPushRegistry(queue: .main); registry = push; push.delegate = self; push.desiredPushTypes = [.voIP]
      } else { registry?.desiredPushTypes = [] }
    } else {
      registry?.desiredPushTypes = []; provider?.invalidate(); provider = nil
    }
  }
  func reportIncoming(_ call: VoiceCall, completion: @escaping () -> Void) {
    if current === call { captureCallDiagnostics("incoming_report") }
    guard let provider else {
      emitCall()
      completion(); return
    }
    // Reserve presentation before calling the asynchronous API. Otherwise a
    // simultaneous WebSocket event opens Flutter's answer screen underneath it.
    call.pendingSystemReports += 1
    NSLog("Rindt CallKit incoming report started, applicationState=%ld", self.applicationState().rawValue)
    if current?.uuid == call.uuid { emitCall() }
    let update = CXCallUpdate(); update.remoteHandle = CXHandle(type: .phoneNumber, value: call.number.isEmpty ? "Rindt" : call.number)
    update.localizedCallerName = call.number.isEmpty ? "Rindt" : call.number
    update.supportsHolding = false; update.supportsGrouping = false; update.supportsUngrouping = false; update.hasVideo = false
    provider.reportNewIncomingCall(with: call.uuid, update: update) { [weak self] error in DispatchQueue.main.async {
      guard let self else { completion(); return }
      call.pendingSystemReports -= 1
      if let error { NSLog("Rindt CallKit incoming report failed: %@/%ld", (error as NSError).domain, (error as NSError).code) }
      else { NSLog("Rindt CallKit incoming report succeeded") }
      if error == nil {
        let alreadyAnsweredInApp = !call.systemReported && ["connecting", "connected"].contains(call.state)
        call.systemReported = true
        self.emitBackendStatus(["callkitErrorCode": ""])
        self.acknowledgeCallDelivery(call)
        // A remote hangup or local decline can arrive before CallKit finishes
        // reporting. Close that late system call instead of leaving it ringing.
        if self.current?.uuid != call.uuid || call.state == "ended" {
          provider.reportCall(with: call.uuid, endedAt: Date(), reason: .remoteEnded)
        } else if alreadyAnsweredInApp {
          // The invitation was answered while its VoIP push was in flight.
          // Advance CallKit without sending a second answer to the server.
          self.calls.request(CXTransaction(action: CXAnswerCallAction(call: call.uuid))) { _ in }
        }
      }
      // Reporting the same UUID again is intentional for a duplicate PushKit
      // delivery. CallKit rejects the duplicate without creating another call.
      if let error, (error as NSError).domain != CXErrorDomainIncomingCall || (error as NSError).code != CXErrorCodeIncomingCallError.callUUIDAlreadyExists.rawValue {
        self.emitBackendStatus(["callkitErrorCode": "callkit_unavailable"])
      }
      if call.systemReported { self.acknowledgeCallDelivery(call) }
      // Activation or a connected event can arrive before this completion.
      // Recheck once presentation succeeds or finally falls back to the app.
      if self.current === call, ["connecting", "connected"].contains(call.state) {
        self.startCallAudioIfAllowed()
      }
      if self.current?.uuid == call.uuid { self.emitCall() }; completion()
    } }
  }
  func providerDidReset(_ provider: CXProvider) {
    guard self.provider === provider else { return }
    command("hangup_call"); endCall(report: false); didActivate = false
  }
  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    guard let call = current, call.uuid == action.callUUID else { action.fail(); return }
    call.systemReported = true
    emitBackendStatus(["callkitErrorCode": ""])
    do { try audio.prepareSession() }
    catch { action.fail(); endCall(reason: error.localizedDescription); return }
    sendDial(call); provider.reportOutgoingCall(with: call.uuid, startedConnectingAt: Date()); action.fulfill()
  }
  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    guard let call = current, call.uuid == action.callUUID else { action.fail(); return }
    if ["connecting", "connected"].contains(call.state) {
      do { try audio.prepareSession() }
      catch { action.fail(); endCall(reason: error.localizedDescription); return }
      if call.state == "connected" { action.fulfill() }
      else { answerAction = action }
      return
    }
    permission { [weak self] granted in
      guard let self, self.current?.uuid == action.callUUID else { action.fail(); return }
      guard granted else { action.fail(); self.command("hangup_call"); self.endCall(reason: "麦克风权限未开启"); return }
      do { try self.audio.prepareSession() }
      catch { action.fail(); self.endCall(reason: error.localizedDescription); return }
      self.answerAction = action; self.answer()
    }
  }
  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if current?.uuid == action.callUUID { command("hangup_call"); endCall(report: false) }; action.fulfill()
  }
  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    guard current?.uuid == action.callUUID else { action.fail(); return }
    current?.muted = action.isMuted; audio.setMuted(action.isMuted); emitCall(); action.fulfill()
  }
  func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
    guard let call = current, call.uuid == action.callUUID, call.state == "connected",
          !action.digits.isEmpty, action.digits.allSatisfy({ "0123456789*#ABCD".contains($0) }) else { action.fail(); return }
    for digit in action.digits { command("call_dtmf", extra: ["digit": String(digit)]) }
    action.fulfill()
  }
  func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
    action.fail()
    guard let callAction = action as? CXCallAction, current?.uuid == callAction.callUUID else { return }
    command("hangup_call"); endCall(reason: "系统通话操作超时")
  }
  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    didActivate = true; audioInterrupted = false
    if diagnosticsEnabled { current?.diagnosticActivationCount += 1 }
    captureCallDiagnostics("callkit_activated")
    startCallAudioIfAllowed()
  }
  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) { didActivate = false; if diagnosticsEnabled { current?.diagnosticDeactivationCount += 1 }; captureCallDiagnostics("callkit_deactivated"); audio.stop(deactivate: false); proximityMonitoring(false) }

  func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
    guard type == .voIP else { return }
    backend.voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    UserDefaults.standard.set(backend.voipToken, forKey: "rinkx.voip"); backend.refreshRegistration()
  }
  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    backend.voipToken = ""; UserDefaults.standard.removeObject(forKey: "rinkx.voip"); backend.refreshRegistration()
  }
  func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
    guard type == .voIP else { completion(); return }
    incomingVoipPush(payload.dictionaryPayload, completion: completion)
  }
  func incomingVoipPush(_ value: [AnyHashable: Any], completion: @escaping () -> Void) {
    closeRecordingPresentation()
    NSLog("Rindt VoIP push received, applicationState=%ld", applicationState().rawValue)
    if provider == nil {
      let configuration = CXProviderConfiguration(localizedName: "Rindt")
      configuration.supportsVideo = false; configuration.maximumCallsPerCallGroup = 1
      let emergencyProvider = CXProvider(configuration: configuration); emergencyProvider.setDelegate(self, queue: .main); provider = emergencyProvider
    }
    let id = value["call_id"] as? String ?? ""
    let uuid = (value["call_uuid"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
    let account = value["account"] as? String ?? ""
    // Report synchronously before any network work; PushKit requires every
    // delivered VoIP invitation to be reported to CallKit, including cold starts.
    if localSessions[account] == nil, let call = current,
       call.uuid == uuid || (!id.isEmpty && call.id == id && call.account == account) {
      reportIncoming(call) { completion() }; backend.connect(); return
    }
    let call = VoiceCall(account: account, number: Self.peerNumber(value["peer"] as? String ?? ""), incoming: true, uuid: uuid)
    call.id = id
    if current != nil || preparedOutgoing != nil || systemHasOtherCall() || !acceptsIncoming(account) {
      declineDeviceCall(account: account, id: id, uuid: uuid, server: true, busy: current != nil || preparedOutgoing != nil || systemHasOtherCall())
      call.state = "ended"
      reportIncoming(call) { [weak self] in self?.provider?.reportCall(with: uuid, endedAt: Date(), reason: .unanswered); completion() }
    } else if localSessions[account] != nil {
      declineDeviceCall(account: account, id: id, uuid: uuid, server: true, busy: false)
      call.state = "ended"
      reportIncoming(call) { [weak self] in self?.provider?.reportCall(with: uuid, endedAt: Date(), reason: .answeredElsewhere); completion() }
    } else if hasEndedCall(uuid: uuid, account: account, id: id) {
      // A delayed VoIP push must still be reported, but it must not become a
      // new app call or produce another history entry after the call ended.
      call.state = "ended"
      reportIncoming(call) { [weak self] in self?.provider?.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded); completion() }
    } else if current != nil {
      rememberEndedCall(call)
      reportIncoming(call) { [weak self] in self?.provider?.reportCall(with: uuid, endedAt: Date(), reason: .unanswered); completion() }
    } else {
      current = call; reportIncoming(call) { completion() }; callTimeout(uuid, seconds: 60)
    }
    backend.connect()
    watchDisconnectedCall()
  }
  func apnsRegistered(_ data: Data) {
    backend.apnsToken = data.map { String(format: "%02x", $0) }.joined()
    UserDefaults.standard.set(backend.apnsToken, forKey: "rinkx.apns"); backend.refreshRegistration()
    emitBackendStatus(["pushErrorCode": ""])
  }
  func apnsFailed(_ error: Error) { emitBackendStatus(["pushErrorCode": "push_registration_failed"]) }
  func notificationReceived(_ value: [AnyHashable: Any]) { backend.connect(); backend.refreshMessages() }
  private func messageIdentity(_ id: String, account: String) -> String { account + "\u{0}" + id }
  private func messageIdentities(_ id: String, account: String, messageKey: String) -> [String] {
    let legacy = id.isEmpty ? "" : messageIdentity(id, account: account)
    let stable = messageKey.isEmpty ? nil : messageIdentity("stable:" + messageKey, account: account)
    if !legacy.isEmpty, let stable {
      if stableMessageAliases[legacy] == nil { messageAliasOrder.append(legacy) }
      stableMessageAliases[legacy] = stable
      if messageAliasOrder.count > 1000 { stableMessageAliases.removeValue(forKey: messageAliasOrder.removeFirst()) }
    }
    return [stable ?? stableMessageAliases[legacy], legacy.isEmpty ? nil : legacy].compactMap { $0 }
  }
  private func rememberIdentities(_ identities: [String], seen: inout Set<String>, order: inout [String]) -> Bool {
    let duplicate = identities.contains { seen.contains($0) }
    for identity in identities where seen.insert(identity).inserted { order.append(identity) }
    while order.count > 2000 { seen.remove(order.removeFirst()) }
    return duplicate
  }
  private func claimMessagePresentation(_ id: String, account: String = "", messageKey: String = "") -> Bool {
    let identities = messageIdentities(id, account: account, messageKey: messageKey)
    return !rememberIdentities(identities, seen: &presentedMessages, order: &presentedMessageOrder)
  }
  func shouldPresentNotification(_ value: [AnyHashable: Any]) -> Bool {
    guard value["type"] as? String == "sms" else { return true }
    return claimMessagePresentation(value["event_id"] as? String ?? "", account: value["account"] as? String ?? "", messageKey: value["message_key"] as? String ?? "")
  }
  func notificationOpened(_ value: [AnyHashable: Any]) {
    if value["type"] as? String == "sms" { _ = claimMessagePresentation(value["event_id"] as? String ?? "", account: value["account"] as? String ?? "", messageKey: value["message_key"] as? String ?? "") }
    notificationReceived(value)
  }
  private func acknowledgeDelivery(_ deliveryID: String) {
    guard !deliveryID.isEmpty, backend.connected else { return }
    backend.send(["type": "event_ack", "delivery_id": deliveryID])
  }
  private func acknowledgeCallDelivery(_ call: VoiceCall) {
    guard backend.connected else { return }
    for deliveryID in call.deliveryIDs { acknowledgeDelivery(deliveryID) }
    call.deliveryIDs.removeAll()
  }
}

final class VoiceCall {
  let uuid: UUID
  let localID = Int.random(in: 1...Int(Int32.max))
  let requestID = UUID().uuidString
  let account: String
  let incoming: Bool
  var id = ""
  var mediaRoute = CallMediaRoute.relay
  var mediaHandle: Int64 = 0
  var mediaRevision = 0
  var number: String
  var state: String
  var systemReported = false
  var pendingSystemReports = 0
  var systemIncomingPresentation: Bool { incoming && (systemReported || pendingSystemReports > 0) }
  var deliveryIDs = Set<String>()
  var dialSent = false
  var muted = false
  var speaker = false
  var diagnosticActivationCount = 0
  var diagnosticDeactivationCount = 0
  var diagnosticTxAttempts = 0
  var diagnosticTxBytes = 0
  var diagnosticTxAccepted = 0
  var diagnosticTxDropped = 0
  var diagnosticRxFrames = 0
  var diagnosticRxBytes = 0
  var diagnosticSamplingScheduled = false
  var recording = false
  var recordingStartedAt: Int64?
  var recordingPath: String?
  var recordingIds: [String] = []
  init(account: String, number: String, incoming: Bool, uuid: UUID? = nil) {
    self.account = account; self.number = number; self.incoming = incoming; self.uuid = uuid ?? UUID(); state = incoming ? "incoming" : "dialing"
  }
}


enum CallMediaRoute: String {
  case relay
  case awaitingDirect = "direct_pending"
  case direct = "direct_mobile"
  case awaitingRelay = "relay_pending"
}

class DirectCallMedia {
  func pinnedCAPath() throws -> String {
    // This must work in a PushKit cold start before Dart supplies rootDer.
    let asset = "certs/juphoon-ca.pem"
    let key = FlutterDartProject.lookupKey(forAsset: asset)
    if let path = Bundle.main.path(forResource: key, ofType: nil) { return path }
    let appFramework = Bundle.main.privateFrameworksURL?.appendingPathComponent("App.framework")
    if let framework = appFramework.flatMap(Bundle.init(url:)),
       let path = framework.path(forResource: "flutter_assets/" + asset, ofType: nil) { return path }
    throw NSError(domain: "RindtMedia", code: 1, userInfo: [NSLocalizedDescriptionKey: "语音证书不可用"])
  }
  func start(_ configuration: [String: Any]) -> Int64 {
    guard let data = try? JSONSerialization.data(withJSONObject: configuration),
          let json = String(data: data, encoding: .utf8) else { return 0 }
    return json.withCString { RindtStartMedia($0) }
  }
  func send(_ handle: Int64, event: [String: Any]) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: event),
          let json = String(data: data, encoding: .utf8) else { return false }
    return json.withCString { RindtCommand(handle, $0) } != 0
  }
  func poll(_ handle: Int64) -> [String: Any]? {
    guard let value = RindtPoll(handle) else { return nil }
    let data = Data(String(cString: value).utf8); RindtFree(value)
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }
  func stop(_ handle: Int64) { RindtStop(handle) }
}

class LocalAccountRuntime {
  func start(_ json: String) -> Int64 { json.withCString { RindtStart($0) } }
  func send(_ handle: Int64, json: String) -> Int { Int(json.withCString { RindtCommand(handle, $0) }) }
  func poll(_ handle: Int64) -> [String: Any]? {
    guard let value = RindtPoll(handle) else { return nil }
    let json = String(cString: value); RindtFree(value)
    guard let data = json.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }
  func stop(_ handle: Int64) { RindtStop(handle) }
}

private final class RecordingPreviewItem: NSObject, QLPreviewItem {
  let previewItemURL: URL?
  init(url: URL?) { previewItemURL = url }
}


/// Bounded, opt-in diagnostic snapshots. Only these explicit fields reach disk.
/// No packet payloads, credentials, phone numbers, endpoint URLs or device names.
final class CallDiagnosticStore {
  private let url: URL
  private let queue = DispatchQueue(label: "rinkx.call-diagnostics", qos: .utility)
  private var records: [[String: Any]] = []
  private var loaded = false
  private static let metadataFields: Set<String> = ["app_version", "app_build", "ios_version", "device_model", "device_tag"]
  private static let eventFields: Set<String> = ["time", "stage", "state", "direction", "media_path", "callkit_enabled", "system_reported", "system_report_pending", "audio_session_activated", "callkit_activation_callbacks", "callkit_deactivation_callbacks", "backend_connected", "local_account_online", "application_active", "tx_attempt_frames", "tx_attempt_bytes", "tx_accepted_frames", "tx_rejected_frames", "rx_forwarded_frames", "rx_forwarded_bytes"]
  private static let audioFields: Set<String> = ["input_buffers", "input_bytes", "input_nonzero_buffers", "received_buffers", "received_bytes", "received_nonzero_buffers", "playback_scheduled", "playback_completed", "drops_no_player", "drops_queue_full", "engine_starts", "engine_failures", "engine_stops", "engine_exists", "engine_running", "queued_buffers", "muted", "category", "mode", "category_options", "record_permission", "sample_rate", "input_channels", "output_channels", "output_volume", "input_ports", "output_ports", "last_error_domain", "last_error_code"]
  init(url: URL? = nil) {
    self.url = url ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("diagnostics/calls.json")
  }
  private func load() {
    guard !loaded else { return }; loaded = true
    guard let data = try? Data(contentsOf: url), let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let calls = report["calls"] as? [[String: Any]] else { return }
    records = Array(calls.suffix(6))
  }
  var callCount: Int { load(); return records.count }
  var updatedAt: Int64 { load(); return (records.last?["updatedAt"] as? NSNumber)?.int64Value ?? 0 }
  func record(callID: String, metadata: [String: Any], event: [String: Any], audio: [String: Any]) {
    load()
    guard UUID(uuidString: callID) != nil else { return }
    var entry = event.filter { Self.eventFields.contains($0.key) }
    entry["audio"] = audio.filter { Self.audioFields.contains($0.key) }
    var record = records.first { $0["id"] as? String == callID } ?? ["id": callID, "metadata": metadata.filter { Self.metadataFields.contains($0.key) }]
    var events = record["events"] as? [[String: Any]] ?? []
    events.append(entry)
    // Retain call setup as well as the latest state and counters.
    if events.count > 24 { events.remove(at: 1) }
    record["events"] = events; record["updatedAt"] = event["time"] ?? 0
    if let index = records.firstIndex(where: { $0["id"] as? String == callID }) { records[index] = record }
    else { records.append(record); if records.count > 6 { records.removeFirst() } }
    let snapshot = records, target = url
    queue.async {
      do {
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "calls": snapshot], options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
      } catch { NSLog("Rindt diagnostics write failed: %ld", (error as NSError).code) }
    }
  }
  private func encoded() throws -> Data {
    try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "calls": records], options: [.prettyPrinted, .sortedKeys])
  }
  func flush(_ completion: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: completion) } }
  func export() throws -> URL {
    load()
    guard !records.isEmpty else { throw NSError(domain: "RindtDiagnostics", code: 1) }
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("Rindt-call-diagnostics.json")
    try encoded().write(to: target, options: .atomic)
    return target
  }
}
