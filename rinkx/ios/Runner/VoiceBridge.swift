import AVFoundation
import CallKit
import Flutter
import PushKit
import UIKit
import UserNotifications

final class VoiceBridge: NSObject, CXProviderDelegate, PKPushRegistryDelegate {
  static let shared = VoiceBridge()
  let backend: JochenClient
  private let audio: VoiceAudio
  private let directMedia: DirectCallMedia
  private let applicationState: () -> UIApplication.State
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
  private var selected = ""
  private var loginResults: [String: FlutterResult] = [:]
  private var loginRequests: [String: UUID] = [:]
  private var pollTimer: Timer?
  var current: VoiceCall?
  private var dialResult: FlutterResult?
  private var answerAction: CXAnswerCallAction?
  private var didActivate = false
  private var seenMessages = Set<String>()
  private var seenMessageOrder: [String] = []
  private var presentedMessages = Set<String>()
  private var presentedMessageOrder: [String] = []
  private var endedCalls: [(uuid: UUID, account: String, id: String, time: Date)] = []
  private var notificationAuthorization = "notDetermined"
  private var serviceErrors = ["pushErrorCode": "", "callkitErrorCode": ""]
  private var callkitUnavailable = false
  private var observers: [NSObjectProtocol] = []
  private let backendDisconnectGrace: TimeInterval
  private var disconnectedCall: UUID?
  private var disconnectTimeout: DispatchWorkItem?

  init(backend: JochenClient = JochenClient(), backendDisconnectGrace: TimeInterval = 15, audio: VoiceAudio = VoiceAudio(), directMedia: DirectCallMedia = DirectCallMedia(), provider: CXProvider? = nil, calls: CXCallController = CXCallController(), applicationState: @escaping () -> UIApplication.State = { UIApplication.shared.applicationState }) {
    self.backend = backend
    self.backendDisconnectGrace = backendDisconnectGrace
    self.audio = audio
    self.directMedia = directMedia
    self.provider = provider
    self.calls = calls
    self.applicationState = applicationState
    super.init()
    backend.onEvent = { [weak self] in self?.event($0) }
    backend.onStatus = { [weak self] in self?.backendStatusChanged() }
    audio.onPCM = { [weak self] pcm in DispatchQueue.main.async {
      guard let self, self.current?.state == "connected" else { return }
      self.command("call_audio", extra: ["audio": pcm.base64EncodedString()])
    } }
    audio.onError = { [weak self] error in DispatchQueue.main.async {
      guard let self else { return }
      self.command("hangup_call"); self.endCall(reason: error.localizedDescription)
    } }
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      guard let self, let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
      if type == AVAudioSession.InterruptionType.began.rawValue { self.audio.stop(deactivate: false) }
      else if let call = self.current, call.state == "connected" {
        let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
        if options.contains(.shouldResume), !call.systemReported || self.didActivate {
          self.audio.start(activate: !call.systemReported)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.refreshAudioRoute()
    })
    observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self, let call = self.current, call.incoming, call.state == "incoming",
            !call.systemIncomingPresentation else { return }
      // A foreground fallback may already have acknowledged the server's push.
      // Retry system presentation before that still-ringing app suspends.
      self.reportIncoming(call, completion: {})
    })
    observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self else { return }
      self.refreshNotificationAuthorization(); self.backend.connect(); self.backend.refreshMessages()
    })
  }

  deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
    pollTimer?.invalidate()
    if let call = current, call.mediaHandle != 0 { directMedia.stop(call.mediaHandle) }
  }

  private func refreshAudioRoute() {
    guard let call = current else { return }
    let speaker = audio.isSpeaker
    if call.speaker != speaker { call.speaker = speaker; emitCall() }
  }

  func start() {
    configureSystemCalling()
    backend.connect()
    if pollTimer == nil {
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
    backend.state().merging(serviceErrors) { _, new in new }
      .merging(["notificationAuthorization": notificationAuthorization]) { _, new in new }
  }
  private func backendStatusChanged() {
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
    UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in DispatchQueue.main.async {
      guard let self else { return }
      let state: String
      switch settings.authorizationStatus {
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
    case "getBackend": start(); refreshNotificationAuthorization { result(self.backendState()) }
    case "initialize": dartReady = true; start(); result(backendState()); replay()
    case "configureBackend":
      guard current == nil else { fail(result, "call_in_progress", "通话中不能更改服务器"); return }
      let previousURL = backend.configuration["url"] as? String
      backend.configure(args, canCommit: { [weak self] in self?.current == nil }) { [weak self] response in
        guard let self else { return }
        switch response {
        case .failure(let error): self.fail(result, JochenClient.code(error), JochenClient.code(error))
        case .success:
          if previousURL != self.backend.configuration["url"] as? String {
            self.accountStates.removeAll(); self.accountAuthExpired.removeAll(); self.accountErrorCodes.removeAll()
          }
          self.stopDirect(); self.configureSystemCalling(); result(self.backendState())
        }
      }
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
      result(UIApplication.shared.applicationState == .active && !id.isEmpty && claimMessagePresentation(id))
    case "deviceInfo": result(["model": UIDevice.current.model, "deviceName": UIDevice.current.model, "version": UIDevice.current.systemVersion, "msisdn": "", "imsi": ""])
    case "login": login(args, result: result)
    case "syncSmsAccounts":
      let items = args["accounts"] as? [[String: Any]] ?? []
      let desired = Set(items.compactMap { $0["e164"] as? String }).union(selected.isEmpty ? [] : [selected])
      for account in Array(handles.keys) where !desired.contains(account) { if let handle = handles.removeValue(forKey: account) { RindtStop(handle) }; credentials.removeValue(forKey: account); online.remove(account) }
      for item in items { prepareAccount(item) }
      result(["capacity": items.count, "configured": items.count])
    case "dial":
      guard current == nil else { fail(result, "call_in_progress", "已有通话"); return }
      guard !selected.isEmpty, online.contains(selected), (!usesBackend(selected) || backend.connected) else { fail(result, "not_connected", "语音账号尚未连接"); return }
      let number = (args["number"] as? String ?? "").filter { $0.isNumber || $0 == "+" }
      guard number.first == "+", (7...16).contains(number.count) else { fail(result, "invalid_number", "使用带国家区号的号码，例如 +85212345678"); return }
      permission { [weak self] allowed in
        guard let self else { return }
        guard allowed else { self.fail(result, "microphone_denied", "请在系统设置中允许麦克风"); return }
        guard self.current == nil else { self.fail(result, "call_in_progress", "已有通话"); return }
        let call = VoiceCall(account: self.selected, number: number, incoming: false)
        self.current = call; self.dialResult = result
        if self.provider != nil {
          let action = CXStartCallAction(call: call.uuid, handle: CXHandle(type: .phoneNumber, value: number))
          self.calls.request(CXTransaction(action: action)) { error in DispatchQueue.main.async {
            if error != nil, self.current?.uuid == call.uuid {
              self.callkitUnavailable = true; call.systemReported = false
              self.sendDial(call); self.emitBackendStatus(["callkitErrorCode": "callkit_unavailable"])
            }
          } }
        } else { self.sendDial(call) }
        self.callTimeout(call.uuid, seconds: 60)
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
      do {
        guard current != nil else { fail(result, "no_call", "没有进行中的通话"); return }
        try audio.setSpeaker(args["speaker"] as? Bool ?? false)
        refreshAudioRoute(); result(audio.isSpeaker)
      }
      catch { fail(result, "speaker_failed", error.localizedDescription) }
    case "sendDtmf":
      let digit = args["digit"] as? String ?? ""
      guard current?.state == "connected", digit.count == 1, "0123456789*#ABCD".contains(digit) else { fail(result, "dtmf_failed", "DTMF 需要已接通的通话和单个按键"); return }
      command("call_dtmf", extra: ["digit": digit]); result(nil)
    case "playDialTone":
      audio.playDialTone(args["digit"] as? String ?? "", inCall: current != nil); result(nil)
    case "startRecording":
      guard current?.state == "connected" else { fail(result, "recording_failed", "通话接通后才能录音"); return }
      audio.startRecording { response in DispatchQueue.main.async {
        switch response { case .success(let path): self.current?.recordingPath = path; self.current?.recording = true; self.emitCall(); result(path)
        case .failure(let error): self.fail(result, "recording_failed", error.localizedDescription) }
      } }
    case "stopRecording": audio.stopRecording { path in DispatchQueue.main.async { self.current?.recording = false; self.emitCall(); result(path) } }
    case "logout":
      if current != nil { command("hangup_call"); endCall() }
      loginRequests.removeValue(forKey: selected)
      loginResults.removeValue(forKey: selected)?(FlutterError(code: "login_cancelled", message: "登录已取消", details: nil))
      if let handle = handles.removeValue(forKey: selected) {
        RindtStop(handle); online.remove(selected)
      }
      credentials.removeValue(forKey: selected)
      selected = ""; result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }
  private func login(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let account = args["e164"] as? String, !account.isEmpty else { fail(result, "invalid_account", "没有账号"); return }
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
    accountKeys[account] = args["accountKey"] as? String ?? account
    if let previous = credentials[account], let handle = handles[account] {
      let changed = args["forceReconnect"] as? Bool == true || ["password", "sipPwd", "rootDer"].contains { (previous[$0] as? String) != (args[$0] as? String) }
        || (previous["registerGateway"] as? Bool ?? true) != (args["registerGateway"] as? Bool ?? true)
      if changed { RindtStop(handle); handles.removeValue(forKey: account); online.remove(account) }
    }
    credentials[account] = args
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
      if let json = String(data: data, encoding: .utf8) { let handle = json.withCString { RindtStart($0) }; if handle != 0 { handles[account] = handle } }
    } catch { emitStatus(account, state: "failed", detail: error.localizedDescription) }
  }
  private func usesBackend(_ account: String) -> Bool { backend.configured && (credentials[account]?["registerGateway"] as? Bool ?? true) }
  private func stopDirect() {
    for handle in handles.values { RindtStop(handle) }; handles.removeAll(); online.removeAll()
    for callback in loginResults.values { callback(FlutterError(code: "connection_changed", message: "语音连接已切换", details: nil)) }; loginResults.removeAll(); loginRequests.removeAll()
  }
  func poll() {
    for (account, handle) in handles {
      for _ in 0..<128 {
        guard let value = RindtPoll(handle) else { break }
        let string = String(cString: value); RindtFree(value)
        if let data = string.data(using: .utf8), var event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { event["account"] = account; self.event(event) }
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
    emit("accountStatus", ["accountKey": accountKeys[account] ?? account, "state": state, "detail": detail, "authExpired": accountAuthExpired[account] ?? false, "errorCode": accountErrorCodes[account] ?? ""])
  }
  func event(_ event: [String: Any]) {
    let type = event["type"] as? String ?? ""
    let account = event["account"] as? String ?? selected
    switch type {
    case "snapshot":
      let statuses = event["accounts"] as? [[String: Any]] ?? []
      let present = Set(statuses.compactMap { $0["account"] as? String })
      for number in Array(online) where usesBackend(number) && !present.contains(number) {
        emitStatus(number, state: "offline")
      }
      for status in statuses {
        let number = status["account"] as? String ?? ""
        let state = status["state"] as? String ?? "offline"
        emitStatus(number, state: ["ready", "online"].contains(state) ? "online" : state,
                   authExpired: status["auth_expired"] as? Bool, errorCode: status["error_code"] as? String)
      }
      let active = event["calls"] as? [[String: Any]] ?? []
      for call in active { var value = call; value["type"] = "call"; self.event(value) }
      if let call = current, usesBackend(call.account), !call.id.isEmpty {
        if active.contains(where: { ($0["call_id"] as? String) == call.id && ($0["account"] as? String) == call.account }) {
          cancelDisconnectTimeout()
        } else { endCall(reason: "通话已经结束") }
      }
    case "ready":
      emitStatus(account, state: "online", authExpired: event["auth_expired"] as? Bool == true ? true : nil, errorCode: "")
    case "status":
      let state = event["state"] as? String ?? ((event["error"] as? String ?? "").isEmpty ? "offline" : "failed")
      emitStatus(account, state: state, authExpired: event["auth_expired"] as? Bool == true ? true : nil, errorCode: event["error_code"] as? String ?? (state == "failed" ? "connection_failed" : ""))
    case "auth":
      let state = event["state"] as? String ?? "unknown"
      let expired: Bool? = state == "expired" ? true : state == "valid" ? false : nil
      emitStatus(account, state: accountStates[account] ?? "offline", authExpired: expired)
    case "sms":
      guard let text = event["text"] as? String, let sender = event["sender"] as? String, !text.isEmpty else { return }
      let id = event["event_id"] as? String ?? UUID().uuidString
      guard seenMessages.insert(id).inserted else {
        if UIApplication.shared.applicationState == .active, presentedMessages.contains(id) {
          acknowledgeDelivery(event["delivery_id"] as? String ?? "")
        }
        return
      }
      seenMessageOrder.append(id)
      if seenMessageOrder.count > 1000 { seenMessages.remove(seenMessageOrder.removeFirst()) }
      let source = event["source"] as? String ?? "live"
      // Receipt/storage is not presentation: Flutter claims this only when it
      // can actually show the toast. Until then, APNs remains the fallback.
      let notificationPresented = presentedMessages.contains(id)
      let now = Int64(Date().timeIntervalSince1970 * 1000)
      let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
      let received = (event["received_at"] as? String).flatMap(formatter.date(from:))
      let time = received.map { Int64($0.timeIntervalSince1970 * 1000) } ?? now
      emit("smsMessage", ["accountKey": accountKeys[account] ?? account, "messageId": id, "userId": sender, "text": text, "time": time, "sentTime": time, "read": false, "source": source, "notificationPresented": notificationPresented, "deliveryId": event["delivery_id"] as? String ?? ""])
    case "call_media": mediaOffer(event, account: account)
    case "call_audio":
      guard let call = current, call.account == account, call.id == event["call_id"] as? String,
            !usesBackend(account) || call.mediaRoute == .relay,
            let encoded = event["audio"] as? String, let data = Data(base64Encoded: encoded) else { return }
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
    if let active = current, state == "ringing", incoming,
       active.account != account || (!active.id.isEmpty && !id.isEmpty && active.id != id) {
      let rejection: [String: Any] = ["type": "hangup_call", "account": account, "call_id": id]
      if usesBackend(account) { backend.send(rejection) }
      else if let handle = handles[account], let data = try? JSONSerialization.data(withJSONObject: rejection), let json = String(data: data, encoding: .utf8) { _ = json.withCString { RindtCommand(handle, $0) } }
      return
    }
    if current == nil && state == "ringing" && incoming {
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
    if usesBackend(account), ["dialing", "answering", "connected"].contains(state) {
      if event["media_mode"] as? String == "direct_mobile" {
        if call.mediaRoute == .relay { call.mediaRoute = .awaitingDirect }
      } else if call.mediaRevision == 0 {
        // Older servers have no media_mode and continue relaying audio.
        call.mediaRoute = .relay
      }
    }
    switch state {
    case "ringing": call.state = call.incoming ? "incoming" : "ringing"
    case "dialing": call.state = "dialing"
    case "answering": call.state = "connecting"
    case "connected":
      call.state = "connected"; answerAction?.fulfill(); answerAction = nil
      if call.mediaRoute == .direct { sendDirectMedia("call_media_accept", call: call) }
      if call.systemReported && !call.incoming { provider?.reportOutgoingCall(with: call.uuid, connectedAt: Date()) }
      if !call.systemReported || didActivate { audio.start(activate: !call.systemReported) }
    case "ended": endCall(reason: event["reason"] as? String); return
    default:
      if !state.isEmpty { endCall(reason: event["error"] as? String ?? state); return }
    }
    if !call.incoming, !call.id.isEmpty, let callback = dialResult { dialResult = nil; callback(["callId": call.localID, "state": call.state]) }
    emitCall()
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
        event["media_mode"] = "direct_mobile"
        call.mediaRoute = .awaitingDirect
      }
      if ["call_audio", "call_dtmf"].contains(type) {
        if call.mediaRoute == .direct { sendDirectMedia(type, call: call, extra: extra); return }
        guard call.mediaRoute == .relay else { return }
      }
      let mediaRevision = event["media_revision"] as? Int
      backend.send(event) { [weak self] error in
        guard let self, let error, !["call_audio", "call_media_ready"].contains(type),
              self.current?.uuid == call.uuid else { return }
        if type == "call_media_fallback" {
          guard call.mediaRevision == mediaRevision, call.mediaRoute == .awaitingRelay else { return }
        }
        self.endCall(reason: error.localizedDescription)
      }
    } else if let handle = handles[call.account], let data = try? JSONSerialization.data(withJSONObject: event), let text = String(data: data, encoding: .utf8) {
      let ok = text.withCString { RindtCommand(handle, $0) }
      if ok == 0 && type != "call_audio" { endCall(reason: "语音连接不可用") }
    }
  }
  private func stopCallMedia(_ call: VoiceCall) {
    let handle = call.mediaHandle
    call.mediaHandle = 0
    if handle != 0 { directMedia.stop(handle) }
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
    _ = directMedia.send(call.mediaHandle, event: value)
  }
  private func answer() {
    guard let call = current, call.state == "incoming" else { return }
    call.state = "connecting"; command("answer_call"); emitCall()
    callTimeout(call.uuid, seconds: 30)
  }
  private func emitCall(_ description: String = "") {
    guard let call = current else { return }
    emit("callState", ["callId": call.localID, "state": call.state, "number": call.number, "accountKey": accountKeys[call.account] ?? call.account, "recording": call.recording, "recordingPath": call.recordingPath ?? "", "muted": call.muted, "speaker": call.speaker, "systemIncomingPresentation": call.systemIncomingPresentation, "mediaMode": usesBackend(call.account) ? call.mediaRoute.rawValue : "local", "description": description])
  }
  private func endCall(reason: String? = nil, report: Bool = true, systemReason: CXCallEndedReason = .remoteEnded) {
    guard let call = current else { return }
    cancelDisconnectTimeout()
    stopCallMedia(call)
    backend.discardMediaCommands(account: call.account, callID: call.id)
    rememberEndedCall(call)
    call.state = "ended"; emitCall(reason ?? "")
    if report && call.systemReported { provider?.reportCall(with: call.uuid, endedAt: Date(), reason: systemReason) }
    answerAction?.fail(); answerAction = nil
    if let callback = dialResult { dialResult = nil; fail(callback, "dial_failed", reason ?? "通话已结束") }
    audio.stop(deactivate: !call.systemReported); audio.setMuted(false); current = nil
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
    if backend.callkitEnabled && !callkitUnavailable {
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
    guard let provider else {
      emitCall()
      completion(); return
    }
    // Reserve presentation before calling the asynchronous API. Otherwise a
    // simultaneous WebSocket event opens Flutter's answer screen underneath it.
    call.pendingSystemReports += 1
    if current?.uuid == call.uuid { emitCall() }
    let update = CXCallUpdate(); update.remoteHandle = CXHandle(type: .phoneNumber, value: call.number.isEmpty ? "Rindt" : call.number)
    update.supportsHolding = false; update.supportsGrouping = false; update.supportsUngrouping = false; update.hasVideo = false
    provider.reportNewIncomingCall(with: call.uuid, update: update) { [weak self] error in DispatchQueue.main.async {
      guard let self else { completion(); return }
      call.pendingSystemReports -= 1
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
  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) { didActivate = true; if current != nil { audio.start(activate: false); refreshAudioRoute() } }
  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) { didActivate = false; audio.stop(deactivate: false) }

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
    if let call = current, call.uuid == uuid || (!id.isEmpty && call.id == id && call.account == account) {
      reportIncoming(call) { completion() }; backend.connect(); return
    }
    let call = VoiceCall(account: account, number: Self.peerNumber(value["peer"] as? String ?? ""), incoming: true, uuid: uuid)
    call.id = id
    if hasEndedCall(uuid: uuid, account: account, id: id) {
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
  private func claimMessagePresentation(_ id: String) -> Bool {
    guard !id.isEmpty else { return true }
    guard presentedMessages.insert(id).inserted else { return false }
    presentedMessageOrder.append(id)
    if presentedMessageOrder.count > 1000 { presentedMessages.remove(presentedMessageOrder.removeFirst()) }
    return true
  }
  func shouldPresentNotification(_ value: [AnyHashable: Any]) -> Bool {
    guard value["type"] as? String == "sms" else { return true }
    return claimMessagePresentation(value["event_id"] as? String ?? "")
  }
  func notificationOpened(_ value: [AnyHashable: Any]) {
    if value["type"] as? String == "sms" { _ = claimMessagePresentation(value["event_id"] as? String ?? "") }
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
  var recording = false
  var recordingPath: String?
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
