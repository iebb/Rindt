import Foundation
import Security

final class JochenClient {
  private(set) var configuration: [String: Any]
  private(set) var connected = false
  private(set) var status = "未配置 Jochen"
  private var socket: URLSessionWebSocketTask?
  private var retry: DispatchWorkItem?
  private var generation = 0
  private var connecting = false
  private var pendingCommands: [(Date, [String: Any], ((Error?) -> Void)?)] = []
  private let session = URLSession(configuration: .default)
  var onEvent: (([String: Any]) -> Void)?
  var onStatus: (() -> Void)?
  var apnsToken: String = UserDefaults.standard.string(forKey: "rinkx.apns") ?? ""
  var voipToken: String = UserDefaults.standard.string(forKey: "rinkx.voip") ?? ""
  var configured: Bool { !(configuration["url"] as? String ?? "").isEmpty }
  var callkitEnabled: Bool { configuration["callkitEnabled"] as? Bool ?? true }
  var accounts: [String] { configuration["accounts"] as? [String] ?? [] }
  var deviceID: String { configuration["deviceId"] as? String ?? "" }

  init() {
    configuration = Self.readSettings() ?? [:]
    if configuration["deviceId"] == nil {
      let id = UserDefaults.standard.string(forKey: "rinkx.deviceId") ?? UUID().uuidString
      UserDefaults.standard.set(id, forKey: "rinkx.deviceId")
      configuration["deviceId"] = id
    }
  }
  func state() -> [String: Any] {
    var value = configuration
    value["configured"] = configured; value["connected"] = connected; value["status"] = status
    value["apnsToken"] = apnsToken; value["voipToken"] = callkitEnabled ? voipToken : ""
    value["environment"] = environment
    return value
  }
  var environment: String {
    // These settings correspond to Xcode's Debug vs Archive provisioning.
    Bundle.main.object(forInfoDictionaryKey: "RindtAPNSEnvironment") as? String ?? "production"
  }
  func configure(_ proposed: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
    var next = proposed
    next["deviceId"] = (proposed["deviceId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? deviceID
    let address = (proposed["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    next["url"] = address
    if address.isEmpty {
      let old = configuration
      let cleared: [String: Any] = ["deviceId": next["deviceId"] ?? deviceID, "callkitEnabled": next["callkitEnabled"] ?? true]
      do { try Self.saveSettings(cleared) } catch { completion(.failure(error)); return }
      if configured { request(config: old, path: "/api/mobile/register", method: "DELETE", body: ["device_id": deviceID]) { _ in } }
      disconnect(); configuration = cleared; status = "未配置 Jochen"; onStatus?(); completion(.success(())); return
    }
    guard let url = URL(string: address), ["https", "http"].contains(url.scheme ?? ""), url.host != nil,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          !(next["token"] as? String ?? "").isEmpty else {
      completion(.failure(Self.error("填写完整的 Jochen 地址和手机接入令牌"))); return
    }
    // Verify the new credentials before replacing the working configuration.
    register(config: next) { [self] result in
      switch result {
      case .failure(let error): completion(.failure(error))
      case .success:
        do { try Self.saveSettings(next) } catch { completion(.failure(error)); return }
        let old = configuration
        disconnect(); configuration = next
        if let oldURL = old["url"] as? String, !oldURL.isEmpty, oldURL != address {
          request(config: old, path: "/api/mobile/register", method: "DELETE", body: ["device_id": old["deviceId"] ?? ""]) { _ in }
        }
        connect(); completion(.success(()))
      }
    }
  }
  func updateAccounts(_ values: [String]) {
    guard configured else { return }
    configuration["accounts"] = Array(Set(values)).sorted()
    try? Self.saveSettings(configuration)
    refreshRegistration()
  }
  func refreshRegistration() {
    guard configured else { return }
    register(config: configuration) { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure(let error): self.status = error.localizedDescription; self.onStatus?()
      case .success(let response):
        for account in response["accounts"] as? [[String: Any]] ?? [] {
          var event = account; event["type"] = ["ready", "online"].contains(account["state"] as? String ?? "") ? "ready" : "status"; self.onEvent?(event)
        }
      }
    }
  }
  func connect() {
    guard configured, socket == nil, !connecting else { return }
    connecting = true
    let epoch = generation
    status = "正在连接 Jochen"; onStatus?()
    register(config: configuration) { [weak self] result in
      guard let self, epoch == self.generation else { return }
      switch result {
      case .failure(let error): self.failed(error, epoch: epoch)
      case .success:
        guard var components = URLComponents(string: (self.configuration["url"] as? String ?? "") + "/api/mobile/ws") else { return }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "device_id", value: self.deviceID)]
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(self.configuration["token"] as? String ?? "")", forHTTPHeaderField: "Authorization")
        let task = self.session.webSocketTask(with: request)
        self.socket = task; task.resume(); self.receive(task, epoch: epoch)
        task.sendPing { [weak self] error in DispatchQueue.main.async {
          guard let self, epoch == self.generation else { return }
          if let error { self.failed(error, epoch: epoch) }
          else { self.connected = true; self.status = "Jochen 已连接"; self.onStatus?(); self.flushCommands(); self.backfill(); self.heartbeat(epoch: epoch) }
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
        let data: Data?
        switch message { case .data(let bytes): data = bytes; case .string(let string): data = string.data(using: .utf8); @unknown default: data = nil }
        if let data, let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.onEvent?(event) }
        self.receive(task, epoch: epoch)
      }
    } }
  }
  private func flushCommands() {
    let commands = pendingCommands; pendingCommands.removeAll()
    for (deadline, event, completion) in commands {
      if Date() < deadline { send(event, completion: completion) }
      else { completion?(Self.error("Jochen 通话连接超时")) }
    }
  }
  func send(_ event: [String: Any], completion: ((Error?) -> Void)? = nil) {
    if configured && !connected && event["type"] as? String != "call_audio" {
      pendingCommands.append((Date().addingTimeInterval(15), event, completion)); connect()
      DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
        guard let self, !self.connected else { return }
        let expired = self.pendingCommands.filter { $0.0 <= Date() }
        self.pendingCommands.removeAll { $0.0 <= Date() }
        for item in expired { item.2?(Self.error("Jochen 通话连接超时")) }
      }
      return
    }
    guard connected, let socket, let data = try? JSONSerialization.data(withJSONObject: event), let text = String(data: data, encoding: .utf8) else {
      completion?(Self.error("Jochen 未连接")); return
    }
    socket.send(.string(text)) { error in DispatchQueue.main.async { completion?(error) } }
  }
  private func failed(_ error: Error, epoch: Int) {
    guard epoch == generation else { return }
    disconnect(); status = "Jochen: \(error.localizedDescription)"; onStatus?()
    let work = DispatchWorkItem { [weak self] in self?.connect() }; retry = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
  }
  func disconnect() {
    generation += 1; connecting = false; retry?.cancel(); retry = nil
    socket?.cancel(with: .goingAway, reason: nil); socket = nil; connected = false
  }
  private func register(config: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
    request(config: config, path: "/api/mobile/register", method: "POST", body: [
      "device_id": config["deviceId"] ?? deviceID, "environment": environment,
      "accounts": config["accounts"] ?? [], "apns_token": apnsToken,
      "voip_token": (config["callkitEnabled"] as? Bool ?? true) ? voipToken : ""
    ], completion: completion)
  }
  func refreshMessages() { if configured { backfill() } }
  private func backfill() {
    for account in accounts {
      var parts = URLComponents(); parts.queryItems = [URLQueryItem(name: "device_id", value: deviceID), URLQueryItem(name: "account", value: account), URLQueryItem(name: "limit", value: "100")]
      // URLComponents leaves '+' literal; HTTP form query decoding turns it
      // into a space, so preserve the E.164 prefix explicitly.
      let query = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
      request(config: configuration, path: "/api/mobile/messages?\(query)", method: "GET", body: nil) { [weak self] result in
        if case .success(let value) = result, let messages = value["messages"] as? [[String: Any]] {
          for var message in messages { message["type"] = "sms"; message["source"] = "history"; self?.onEvent?(message) }
        }
      }
    }
  }
  private func request(config: [String: Any], path: String, method: String, body: [String: Any]?, completion: @escaping (Result<[String: Any], Error>) -> Void) {
    guard let base = config["url"] as? String, let url = URL(string: base + path) else { completion(.failure(Self.error("Jochen 地址无效"))); return }
    var request = URLRequest(url: url); request.httpMethod = method; request.timeoutInterval = 15
    request.setValue("Bearer \(config["token"] as? String ?? "")", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) }
    session.dataTask(with: request) { data, response, error in DispatchQueue.main.async {
      if let error { completion(.failure(error)); return }
      let value = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
      guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
        completion(.failure(Self.error(value["error"] as? String ?? "Jochen 请求失败（检查地址与手机接入令牌）"))); return
      }
      completion(.success(value))
    } }.resume()
  }
  private static func error(_ message: String) -> NSError { NSError(domain: "Jochen", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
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
      guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw error("无法保存 Jochen 配置到钥匙串") }
    } else if result != errSecSuccess { throw error("无法更新 Jochen 钥匙串配置") }
  }
}
