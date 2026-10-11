import Foundation
import Security

class JochenClient {
  private(set) var configuration: [String: Any]
  private var socketReady = false
  var connected: Bool { socketReady }
  private(set) var connectionState = "disconnected"
  private(set) var errorCode = ""
  private var socket: URLSessionWebSocketTask?
  private var retry: DispatchWorkItem?
  private var generation = 0
  private var connecting = false
  private var confirmedNetworkUnavailable = false
  private(set) var incomingPreferencesRevision: UInt64 = 0
  private var pendingCommands: [(Date, [String: Any], ((Error?) -> Void)?)] = []
  private let session: URLSession
  private let settingsWriter: ([String: Any]) throws -> Void
  private var pendingConfiguration: ConfigurationAttempt?
  private var unregistering: [String: [String: String]] = [:]
  private var unregisterRetry: DispatchWorkItem?
  private var leasedSessions: [String: String] = [:]
  var onEvent: (([String: Any]) -> Void)?
  var onStatus: (() -> Void)?
  var apnsToken: String = UserDefaults.standard.string(forKey: "rinkx.apns") ?? ""
  var voipToken: String = UserDefaults.standard.string(forKey: "rinkx.voip") ?? ""
  var configured: Bool { !(configuration["url"] as? String ?? "").isEmpty }
  var canTakeOverOffline: Bool { confirmedNetworkUnavailable }
  static func isNetworkUnavailable(_ error: Error) -> Bool {
    let value = error as NSError
    if value.domain == NSURLErrorDomain {
      return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
              NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet].contains(value.code)
    }
    return value.domain == "Jochen" && code(error) == "connection_timeout"
  }
  func markNetworkUnavailable(_ error: Error) {
    guard Self.isNetworkUnavailable(error) else { return }
    failed(error, epoch: generation)
  }
  var callkitEnabled: Bool { configuration["callkitEnabled"] as? Bool ?? true }
  var accounts: [String] { configuration["accounts"] as? [String] ?? [] }
  var incomingAccounts: [String]? { configuration[configured ? "incomingAccounts" : "localIncomingAccounts"] as? [String] }
  func acceptsIncoming(_ account: String) -> Bool { incomingAccounts?.contains(account) ?? true }
  func acceptIncomingPreferences(_ response: [String: Any], expectedRevision: UInt64? = nil) {
    if let expectedRevision, expectedRevision != incomingPreferencesRevision { return }
    guard let values = response["incoming_accounts"] as? [String] else { return }
    incomingPreferencesRevision &+= 1
    configuration["incomingAccounts"] = Array(Set(values)).sorted()
    try? settingsWriter(configuration)
    onStatus?()
  }
  func setIncomingAccounts(_ values: [String], completion: @escaping (Result<Void, Error>) -> Void) {
    let values = Array(Set(values)).sorted()
    guard configured else {
      var next = configuration; next["localIncomingAccounts"] = values
      do { try settingsWriter(next); configuration = next; onStatus?(); completion(.success(())) }
      catch { completion(.failure(error)) }
      return
    }
    let epoch = generation
    let preferenceRevision = incomingPreferencesRevision
    request(config: configuration, path: "/api/mobile/preferences", method: "POST", body: ["device_id": deviceID, "incoming_accounts": values]) { [weak self] result in
      guard let self, self.generation == epoch else { completion(.failure(Self.error("configuration_changed"))); return }
      switch result {
      case .failure(let error): completion(.failure(error))
      case .success(let response):
        guard response["ok"] as? Bool == true, response["incoming_accounts"] is [String] else { completion(.failure(Self.error("invalid_response"))); return }
        self.acceptIncomingPreferences(response, expectedRevision: preferenceRevision); completion(.success(()))
      }
    }
  }
  var deviceID: String { configuration["deviceId"] as? String ?? "" }

  init(configuration: [String: Any]? = nil, session: URLSession = URLSession(configuration: .default), settingsWriter: (([String: Any]) throws -> Void)? = nil) {
    self.session = session
    self.settingsWriter = settingsWriter ?? Self.saveSettings
    self.configuration = configuration ?? Self.readSettings() ?? [:]
    if self.configuration["deviceId"] == nil {
      let id = UserDefaults.standard.string(forKey: "rinkx.deviceId") ?? UUID().uuidString
      UserDefaults.standard.set(id, forKey: "rinkx.deviceId")
      self.configuration["deviceId"] = id
    }
  }
  func state() -> [String: Any] {
    var value = configuration
    value.removeValue(forKey: "accountSessions")
    value.removeValue(forKey: "accountLoginBlocks")
    value.removeValue(forKey: "pendingUnregistrations")
    value.removeValue(forKey: "devicePairings")
    value["incomingAccounts"] = incomingAccounts ?? (configured ? accounts : [])
    value["incomingAccountsConfigured"] = configured || incomingAccounts != nil
    value["configured"] = configured; value["connected"] = connected
    value["connectionState"] = connectionState; value["errorCode"] = errorCode
    value["apnsToken"] = apnsToken; value["voipToken"] = callkitEnabled ? voipToken : ""
    value["environment"] = environment
    return value
  }
  var environment: String {
    // These settings correspond to Xcode's Debug vs Archive provisioning.
    Bundle.main.object(forInfoDictionaryKey: "RindtAPNSEnvironment") as? String ?? "production"
  }
  func preparePairing(_ address: String) throws -> [String: Any] {
    guard let url = URL(string: address), let host = url.host,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.path.isEmpty,
          url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)) else {
      throw Self.error("invalid_url")
    }
    var pairings = configuration["devicePairings"] as? [String: String] ?? [:]
    let key: String
    if let existing = pairings[address] {
      key = existing
    } else if configuration["url"] as? String == address,
              let existing = configuration["token"] as? String, existing.hasPrefix("rindt_") {
      key = existing
    } else {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw Self.error("keychain_error") }
      key = "rindt_" + Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    pairings[address] = key
    var next = configuration; next["devicePairings"] = pairings
    // Save before contacting the server, making registration retries idempotent.
    try settingsWriter(next); configuration = next
    return ["token": key, "deviceId": deviceID, "environment": environment,
            "apnsToken": apnsToken, "voipToken": callkitEnabled ? voipToken : ""]
  }
  func configure(_ proposed: [String: Any], canCommit: @escaping () -> Bool = { true }, completion: @escaping (Result<Void, Error>) -> Void) {
    guard pendingConfiguration == nil else { completion(.failure(Self.error("configuration_in_progress"))); return }
    var next = proposed
    next["devicePairings"] = configuration["devicePairings"]
    next["localIncomingAccounts"] = configuration["localIncomingAccounts"]
    next["accountLoginBlocks"] = configuration["accountLoginBlocks"]
    next["deviceId"] = (proposed["deviceId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? deviceID
    let address = (proposed["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    next["url"] = address
    if address.isEmpty {
      let old = configuration
      var cleared: [String: Any] = ["deviceId": next["deviceId"] ?? deviceID, "callkitEnabled": next["callkitEnabled"] ?? true]
      cleared["localIncomingAccounts"] = configuration["localIncomingAccounts"]
      cleared["accountLoginBlocks"] = configuration["accountLoginBlocks"]
      cleared["pendingUnregistrations"] = configuration["pendingUnregistrations"]
      cleared["devicePairings"] = configuration["devicePairings"]
      queueUnregistration(old, in: &cleared)
      do { try settingsWriter(cleared) } catch { completion(.failure(error)); return }
      disconnect(); configuration = cleared; setState("disconnected")
      retryUnregistrations(); completion(.success(())); return
    }
    guard let url = URL(string: address), ["https", "http"].contains(url.scheme ?? ""), url.host != nil,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          !(next["token"] as? String ?? "").isEmpty else {
      completion(.failure(Self.error("invalid_configuration"))); return
    }
    // Persist cleanup before registering: an interrupted setup must not leave
    // the replacement server subscribed after the app returns to the old one.
    if !Self.sameRegistration(next, configuration) {
      var saved = configuration
      queueUnregistration(next, in: &saved)
      do { try settingsWriter(saved); configuration = saved }
      catch { completion(.failure(error)); return }
    }
    // Keep the working configuration until the replacement has registered AND
    // received the authenticated WebSocket snapshot. Import can briefly reload
    // Jochen, so retry only transient failures within this bounded attempt.
    let attempt = ConfigurationAttempt(next: next, previous: configuration, canCommit: canCommit, completion: completion)
    pendingConfiguration = attempt
    retry?.cancel(); retry = nil
    setState("connecting")
    let timeout = DispatchWorkItem { [weak self, weak attempt] in
      guard let self, let attempt, self.pendingConfiguration === attempt else { return }
      self.finishConfiguration(attempt, error: Self.error("connection_timeout"))
    }
    attempt.timeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    tryConfiguration(attempt)
  }
  private func tryConfiguration(_ attempt: ConfigurationAttempt) {
    guard pendingConfiguration === attempt else { return }
    // A DELETE already in flight must finish before reusing this device ID.
    if unregistering.values.contains(where: { Self.sameRegistration($0, attempt.next) }) {
      retryConfiguration(attempt, error: Self.error("connection_timeout")); return
    }
    register(config: attempt.next, timeout: 4) { [weak self, weak attempt] result in
      guard let self, let attempt, self.pendingConfiguration === attempt else { return }
      switch result {
      case .failure(let error): self.retryConfiguration(attempt, error: error)
      case .success:
        guard let request = self.socketRequest(config: attempt.next) else {
          self.finishConfiguration(attempt, error: Self.error("invalid_configuration")); return
        }
        let task = self.session.webSocketTask(with: request)
        attempt.socket = task
        task.resume()
        let timeout = DispatchWorkItem { [weak self, weak attempt, weak task] in
          guard let self, let attempt, let task, self.pendingConfiguration === attempt, attempt.socket === task else { return }
          self.retryConfiguration(attempt, error: Self.error("connection_timeout"))
        }
        attempt.socketTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
        task.receive { [weak self, weak attempt, weak task] result in DispatchQueue.main.async {
          guard let self, let attempt, let task, self.pendingConfiguration === attempt, attempt.socket === task else { return }
          attempt.socketTimeout?.cancel(); attempt.socketTimeout = nil
          switch result {
          case .failure(let error): self.retryConfiguration(attempt, error: error)
          case .success(let message):
            guard let snapshot = Self.decode(message), snapshot["type"] as? String == "snapshot" else {
              self.finishConfiguration(attempt, error: Self.error("invalid_response")); return
            }
            self.commitConfiguration(attempt, snapshot: snapshot)
          }
        } }
      }
    }
  }
  private func retryConfiguration(_ attempt: ConfigurationAttempt, error: Error) {
    attempt.socket?.cancel(with: .goingAway, reason: nil); attempt.socket = nil
    attempt.socketTimeout?.cancel(); attempt.socketTimeout = nil
    guard Self.retryable(error) else { finishConfiguration(attempt, error: error); return }
    let work = DispatchWorkItem { [weak self, weak attempt] in
      guard let self, let attempt else { return }; self.tryConfiguration(attempt)
    }
    attempt.retry = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }
  private func commitConfiguration(_ attempt: ConfigurationAttempt, snapshot: [String: Any]) {
    guard attempt.canCommit() else { finishConfiguration(attempt, error: Self.error("call_in_progress")); return }
    var next = attempt.next
    next["pendingUnregistrations"] = pendingUnregistrations.filter { !Self.sameRegistration($0, next) }
    if !Self.sameRegistration(attempt.previous, next) { queueUnregistration(attempt.previous, in: &next) }
    do { try settingsWriter(next) }
    catch { finishConfiguration(attempt, error: error); return }
    attempt.timeout?.cancel(); attempt.retry?.cancel()
    disconnect()
    configuration = next; socket = attempt.socket; attempt.socket = nil
    pendingConfiguration = nil
    socketReady = true; confirmedNetworkUnavailable = false
    setState("connected")
    // VoiceBridge clears its direct sessions before processing this snapshot.
    attempt.completion(.success(()))
    acceptIncomingPreferences(snapshot)
    onEvent?(snapshot)
    if let socket { receive(socket, epoch: generation) }
    flushCommands(); backfill(); heartbeat(epoch: generation)
    refreshRegistration()
    retryUnregistrations()
  }
  private func finishConfiguration(_ attempt: ConfigurationAttempt, error: Error) {
    guard pendingConfiguration === attempt else { return }
    attempt.timeout?.cancel(); attempt.retry?.cancel(); attempt.socketTimeout?.cancel()
    attempt.socket?.cancel(with: .goingAway, reason: nil); attempt.socket = nil
    pendingConfiguration = nil
    setState(connected ? "connected" : "failed", error: error)
    attempt.completion(.failure(error))
    // A same-server registration may have temporarily replaced subscriptions.
    // Restore them as well as retaining the prior Keychain configuration.
    retryUnregistrations()
    if configured {
      if connected { refreshRegistration() } else { connect() }
    }
  }
  private func setState(_ state: String, error: Error? = nil) {
    // Automatic retries have a connecting phase. Preserve proven reachability
    // failure until an authenticated snapshot arrives or a different error
    // explains why this server must not be taken over locally.
    if let error { confirmedNetworkUnavailable = Self.isNetworkUnavailable(error) }
    else if state == "disconnected" { confirmedNetworkUnavailable = false }
    connectionState = state; errorCode = error.map(Self.code) ?? ""; onStatus?()
  }
  func updateAccounts(_ values: [String]) {
    guard configured, pendingConfiguration == nil else { return }
    configuration["accounts"] = Array(Set(values)).sorted()
    try? settingsWriter(configuration)
    refreshRegistration()
  }
  func refreshRegistration() { refreshRegistration(completion: {}) }
  func refreshRegistration(completion: @escaping () -> Void) {
    guard configured, pendingConfiguration == nil else { completion(); return }
    let epoch = generation
    let preferenceRevision = incomingPreferencesRevision
    register(config: configuration) { [weak self] result in
      guard let self, self.generation == epoch, self.pendingConfiguration == nil else { completion(); return }
      defer { completion() }
      switch result {
      case .failure(let error): self.setState(self.connected ? "connected" : "failed", error: error)
      case .success(let response):
        self.acceptIncomingPreferences(response, expectedRevision: preferenceRevision)
        if self.connected, !self.errorCode.isEmpty { self.setState("connected") }
        for account in response["accounts"] as? [[String: Any]] ?? [] {
          var event = account; event["type"] = ["ready", "online"].contains(account["state"] as? String ?? "") ? "ready" : "status"; self.onEvent?(event)
        }
      }
    }
  }
  func connect() {
    retryUnregistrations()
    guard configured, socket == nil, !connecting, pendingConfiguration == nil else { return }
    connecting = true
    let epoch = generation
    setState("connecting")
    register(config: configuration) { [weak self] result in
      guard let self, epoch == self.generation else { return }
      guard self.pendingConfiguration == nil else { self.connecting = false; return }
      switch result {
      case .failure(let error): self.failed(error, epoch: epoch)
      case .success:
        guard let request = self.socketRequest(config: self.configuration) else { self.failed(Self.error("invalid_configuration"), epoch: epoch); return }
        let task = self.session.webSocketTask(with: request)
        self.socket = task; task.resume(); self.receive(task, epoch: epoch)
        task.sendPing { [weak self] error in DispatchQueue.main.async {
          guard let self, epoch == self.generation else { return }
          if let error { self.failed(error, epoch: epoch) }
          else { self.socketReady = true; self.connecting = false; self.setState("connected"); self.flushCommands(); self.backfill(); self.heartbeat(epoch: epoch) }
        } }
      }
    }
  }
  private func heartbeat(epoch: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
      guard let self, epoch == self.generation, let socket = self.socket else { return }
      socket.sendPing { [weak self] error in DispatchQueue.main.async {
        guard let self, epoch == self.generation else { return }
        if let error { self.failed(error, epoch: epoch) } else { self.heartbeat(epoch: epoch) }
      } }
    }
  }
  private func receive(_ task: URLSessionWebSocketTask, epoch: Int) {
    task.receive { [weak self] result in DispatchQueue.main.async {
      guard let self, epoch == self.generation else { return }
      switch result {
      case .failure(let error): self.failed(error, epoch: epoch)
      case .success(let message):
        if let event = Self.decode(message) {
          if event["type"] as? String == "snapshot" { self.confirmedNetworkUnavailable = false; self.acceptIncomingPreferences(event) }
          self.onEvent?(event)
        }
        self.receive(task, epoch: epoch)
      }
    } }
  }
  private func flushCommands() {
    let commands = pendingCommands; pendingCommands.removeAll()
    for (deadline, event, completion) in commands {
      if Date() < deadline { send(event, completion: completion) }
      else { completion?(Self.error("connection_timeout")) }
    }
  }
  func send(_ event: [String: Any], completion: ((Error?) -> Void)? = nil) {
    if configured && !connected && event["type"] as? String != "call_audio" {
      pendingCommands.append((Date().addingTimeInterval(15), event, completion)); connect()
      DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
        guard let self, !self.connected else { return }
        let expired = self.pendingCommands.filter { $0.0 <= Date() }
        self.pendingCommands.removeAll { $0.0 <= Date() }
        for item in expired { item.2?(Self.error("connection_timeout")) }
      }
      return
    }
    guard connected, let socket, let data = try? JSONSerialization.data(withJSONObject: event), let text = String(data: data, encoding: .utf8) else {
      completion?(Self.error("not_connected")); return
    }
    socket.send(.string(text)) { error in DispatchQueue.main.async { completion?(error) } }
  }
  func discardMediaCommands(account: String, callID: String) {
    pendingCommands.removeAll { item in
      let type = item.1["type"] as? String ?? ""
      return ["call_media_ready", "call_media_fallback"].contains(type)
        && item.1["account"] as? String == account && item.1["call_id"] as? String == callID
    }
  }
  private func failed(_ error: Error, epoch: Int) {
    guard epoch == generation else { return }
    disconnect()
    if pendingConfiguration != nil { setState("connecting"); return }
    setState("failed", error: error)
    guard Self.retryable(error) else { return }
    let work = DispatchWorkItem { [weak self] in self?.connect() }; retry = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
  }
  func disconnect() {
    generation += 1; connecting = false; retry?.cancel(); retry = nil
    socket?.cancel(with: .goingAway, reason: nil); socket = nil; socketReady = false
  }
  private var pendingUnregistrations: [[String: String]] {
    configuration["pendingUnregistrations"] as? [[String: String]] ?? []
  }
  private static func sameRegistration(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
    lhs["url"] as? String == rhs["url"] as? String && lhs["deviceId"] as? String == rhs["deviceId"] as? String
  }
  private func queueUnregistration(_ old: [String: Any], in settings: inout [String: Any]) {
    guard let url = old["url"] as? String, !url.isEmpty else { return }
    var pending = settings["pendingUnregistrations"] as? [[String: String]] ?? []
    pending.removeAll { Self.sameRegistration($0, old) }
    pending.append(["id": UUID().uuidString, "url": url,
                    "token": old["token"] as? String ?? "", "deviceId": old["deviceId"] as? String ?? ""])
    settings["pendingUnregistrations"] = pending
  }
  private func retryUnregistrations() {
    unregisterRetry?.cancel(); unregisterRetry = nil
    for entry in pendingUnregistrations {
      guard let id = entry["id"], unregistering[id] == nil,
            !Self.sameRegistration(entry, configuration),
            pendingConfiguration.map({ !Self.sameRegistration(entry, $0.next) }) ?? true else { continue }
      unregistering[id] = entry
      request(config: entry, path: "/api/mobile/register", method: "DELETE", body: ["device_id": entry["deviceId"] ?? ""], timeout: 4) { [weak self] result in
        guard let self else { return }
        self.unregistering.removeValue(forKey: id)
        if case .success(let value) = result, value["ok"] as? Bool == true {
          var next = self.configuration
          next["pendingUnregistrations"] = self.pendingUnregistrations.filter { $0["id"] != id }
          do { try self.settingsWriter(next); self.configuration = next } catch { /* Keep the persisted task for retry. */ }
        }
        if !self.pendingUnregistrations.isEmpty {
          self.unregisterRetry?.cancel()
          let work = DispatchWorkItem { [weak self] in self?.retryUnregistrations() }
          self.unregisterRetry = work
          DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
        }
      }
    }
  }
  private func register(config: [String: Any], timeout: TimeInterval = 15, completion: @escaping (Result<[String: Any], Error>) -> Void) {
    request(config: config, path: "/api/mobile/register", method: "POST", body: [
      "device_id": config["deviceId"] ?? deviceID, "environment": environment,
      "accounts": config["accounts"] ?? [], "apns_token": apnsToken,
      "voip_token": (config["callkitEnabled"] as? Bool ?? true) ? voipToken : ""
    ], timeout: timeout) { result in
      switch result {
      case .success(let value):
        guard value["ok"] as? Bool == true, value["accounts"] is [[String: Any]] else {
          completion(.failure(Self.error("invalid_response"))); return
        }
        completion(.success(value))
      case .failure(let error): completion(.failure(error))
      }
    }
  }
  // Account ownership is local state. Persist before any provider login so a
  // terminated app can return ownership on its next launch without logging in.
  var accountSessions: [String: [String: Any]] { configuration["accountSessions"] as? [String: [String: Any]] ?? [:] }
  func saveAccountSessions(_ sessions: [String: [String: Any]]) throws {
    var next = configuration; next["accountSessions"] = sessions
    try settingsWriter(next); configuration = next
  }
  var accountLoginBlocks: [String: [String: String]] { configuration["accountLoginBlocks"] as? [String: [String: String]] ?? [:] }
  func saveAccountLoginBlocks(_ blocks: [String: [String: String]]) throws {
    var next = configuration; next["accountLoginBlocks"] = blocks
    configuration = next; try settingsWriter(next)
  }
  func acquireAccount(_ account: String, sessionID: String, userInitiated: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
    sessionRequest("acquire", account: account, sessionID: sessionID, expected: "local", explicit: userInitiated, completion: completion)
  }
  func releaseAccount(_ account: String, sessionID: String, explicitRestore: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
    sessionRequest("release", account: account, sessionID: sessionID, expected: "server", explicit: explicitRestore, completion: completion)
  }
  func invalidateAccount(_ account: String, sessionID: String, reason: String, credentialRevision: String, completion: @escaping (Result<Void, Error>) -> Void) {
    request(config: configuration, path: "/api/mobile/session/invalidate", method: "POST",
            body: ["device_id": deviceID, "account": account, "session_id": sessionID, "reason": reason, "credential_revision": credentialRevision], timeout: 15) { result in
      switch result {
      case .failure(let error): completion(.failure(error))
      case .success(let value):
        guard value["ok"] as? Bool == true else { completion(.failure(Self.error("invalid_response"))); return }
        completion(.success(()))
      }
    }
  }
  func reportAccountActivity(_ account: String, sessionID: String, active: Bool, readyID: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
    // Older servers ignore the opt-in field on acquire. Do not send them a
    // new endpoint they do not implement, or assume they can expire ownership.
    guard leasedSessions[account] == sessionID else { completion(.success(())); return }
    var body: [String: Any] = ["device_id": deviceID, "account": account, "session_id": sessionID, "active": active]
    if let readyID { body["ready_id"] = readyID }
    request(config: configuration, path: "/api/mobile/session/activity", method: "POST", body: body, timeout: 10) { result in
      switch result {
      case .failure(let error): completion(.failure(error))
      case .success(let value):
        guard value["ok"] as? Bool == true else { completion(.failure(Self.error("invalid_response"))); return }
        completion(.success(()))
      }
    }
  }
  private func sessionRequest(_ action: String, account: String, sessionID: String, expected: String, explicit: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
    var body: [String: Any] = ["device_id": deviceID, "account": account, "session_id": sessionID]
    if explicit { body[action == "acquire" ? "user_initiated" : "explicit_restore"] = true }
    if action == "acquire", accountSessions[account]?["purpose"] as? String == "outgoing" { body["lease_seconds"] = 180 }
    request(config: configuration, path: "/api/mobile/session/\(action)", method: "POST", body: body, timeout: 20) { [weak self] result in
      switch result {
      case .failure(let error): completion(.failure(error))
      case .success(let value):
        guard value["ok"] as? Bool == true, value["state"] as? String == expected else {
          completion(.failure(Self.error("invalid_response"))); return
        }
        if action == "acquire", value["lease_seconds"] as? Int == 180 { self?.leasedSessions[account] = sessionID }
        if action == "release" { self?.leasedSessions.removeValue(forKey: account) }
        completion(.success(()))
      }
    }
  }
  func refreshMessages() { if configured { backfill() } }
  private func backfill() {
    let epoch = generation
    for account in accounts {
      var parts = URLComponents(); parts.queryItems = [URLQueryItem(name: "device_id", value: deviceID), URLQueryItem(name: "account", value: account), URLQueryItem(name: "limit", value: "100")]
      // URLComponents leaves '+' literal; HTTP form query decoding turns it
      // into a space, so preserve the E.164 prefix explicitly.
      let query = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
      request(config: configuration, path: "/api/mobile/messages?\(query)", method: "GET", body: nil) { [weak self] result in
        guard let self, self.generation == epoch, self.configured, self.accounts.contains(account) else { return }
        if case .success(let value) = result, let messages = value["messages"] as? [[String: Any]] {
          for var message in messages { message["type"] = "sms"; message["source"] = "history"; self.onEvent?(message) }
        }
      }
    }
  }
  private func socketRequest(config: [String: Any]) -> URLRequest? {
    guard var parts = URLComponents(string: (config["url"] as? String ?? "") + "/api/mobile/ws") else { return nil }
    parts.scheme = parts.scheme == "https" ? "wss" : "ws"
    parts.queryItems = [URLQueryItem(name: "device_id", value: config["deviceId"] as? String ?? deviceID)]
    guard let url = parts.url else { return nil }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(config["token"] as? String ?? "")", forHTTPHeaderField: "Authorization")
    return request
  }
  private static func decode(_ message: URLSessionWebSocketTask.Message) -> [String: Any]? {
    let data: Data?
    switch message { case .data(let bytes): data = bytes; case .string(let string): data = string.data(using: .utf8); @unknown default: data = nil }
    return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }
  private func request(config: [String: Any], path: String, method: String, body: [String: Any]?, timeout: TimeInterval = 15, completion: @escaping (Result<[String: Any], Error>) -> Void) {
    guard let base = config["url"] as? String, let url = URL(string: base + path) else { completion(.failure(Self.error("invalid_configuration"))); return }
    var request = URLRequest(url: url); request.httpMethod = method; request.timeoutInterval = timeout
    request.setValue("Bearer \(config["token"] as? String ?? "")", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) }
    session.dataTask(with: request) { data, response, error in DispatchQueue.main.async {
      if let error { completion(.failure(error)); return }
      guard let response = response as? HTTPURLResponse else { completion(.failure(Self.error("invalid_response"))); return }
      guard (200..<300).contains(response.statusCode) else {
        let code: String
        switch response.statusCode {
        case 401, 403: code = "unauthorized"
        case 400, 422: code = "invalid_request"
        case 404: code = "unsupported_server"
        case 409: code = "account_busy"
        case 502, 503, 504: code = "server_unavailable"
        default: code = "server_error"
        }
        let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let serverCode = payload?["code"] as? String ?? ""
        let known = ["account_busy", "session_owned", "session_mismatch", "monitor_unavailable", "handoff_pending", "credentials_changed", "authentication_expired", "session_replaced", "credential_check_failed"]
        completion(.failure(Self.error(known.contains(serverCode) ? serverCode : code))); return
      }
      guard let value = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else { completion(.failure(Self.error("invalid_response"))); return }
      completion(.success(value))
    } }.resume()
  }
  static func code(_ error: Error) -> String {
    let value = error as NSError
    if value.domain == "Jochen", let code = value.userInfo["errorCode"] as? String { return code }
    if value.domain == NSURLErrorDomain {
      switch value.code {
      case NSURLErrorTimedOut: return "connection_timeout"
      case NSURLErrorUserAuthenticationRequired: return "unauthorized"
      case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
           NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
           NSURLErrorSecureConnectionFailed: return "tls_error"
      default: return "network_error"
      }
    }
    return "connection_failed"
  }
  private static func retryable(_ error: Error) -> Bool {
    ["connection_timeout", "network_error", "server_unavailable"].contains(code(error))
  }
  private static func error(_ code: String) -> NSError { NSError(domain: "Jochen", code: 1, userInfo: [NSLocalizedDescriptionKey: code, "errorCode": code]) }
  private static let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "rinkx.jochen", kSecAttrAccount as String: "configuration"]
  private static func readSettings() -> [String: Any]? {
    var query = key; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }
  private static func saveSettings(_ value: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: value)
    let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    let result = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
    if result == errSecItemNotFound {
      var entry = key; attributes.forEach { entry[$0.key] = $0.value }
      guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw error("settings_save_failed") }
    } else if result != errSecSuccess { throw error("settings_save_failed") }
  }
}

private final class ConfigurationAttempt {
  let next: [String: Any]
  let previous: [String: Any]
  let completion: (Result<Void, Error>) -> Void
  let canCommit: () -> Bool
  var socket: URLSessionWebSocketTask?
  var timeout: DispatchWorkItem?
  var socketTimeout: DispatchWorkItem?
  var retry: DispatchWorkItem?
  init(next: [String: Any], previous: [String: Any], canCommit: @escaping () -> Bool, completion: @escaping (Result<Void, Error>) -> Void) {
    self.next = next; self.previous = previous; self.canCommit = canCommit; self.completion = completion
  }
}
