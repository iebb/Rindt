import AVFoundation
import AudioToolbox

/// Hardware audio is confined to one queue. The wire format matches Jochen:
/// signed 16-bit little-endian, mono, 8 kHz. No audio runs while merely logged in.
class VoiceAudio {
  private let queue = DispatchQueue(label: "rinkx.audio")
  private let recordingCatalogQueue = DispatchQueue(label: "rinkx.recordings", qos: .utility)
  private let graphFactory: () -> VoiceAudioGraph
  private let recoveryDelay: TimeInterval
  private var graph: VoiceAudioGraph?
  private var graphGeneration: UInt64 = 0
  private var pendingRecovery: UInt64?
  private var recoveryWork: DispatchWorkItem?
  private var audioCallID: UUID?
  private let keypadSounds = KeypadSounds()
  private var queuedBuffers = 0
  private var muted = false
  private var recording: PCMRecording?
  private let recordingLibrary: RecordingLibrary
  private var diagnostics = VoiceAudioDiagnostics()
  var onRecordingFinished: (([String: Any]) -> Void)?
  /// Called on the audio queue, only while diagnostics are enabled for a call.
  var onDiagnosticEvent: ((String, String) -> Void)?

  init(recordingsDirectory: URL? = nil, recoveryDelay: TimeInterval = 0.12, graphFactory: @escaping () -> VoiceAudioGraph = { VoiceAudioGraph() }) {
    self.graphFactory = graphFactory
    self.recoveryDelay = recoveryDelay
    recordingLibrary = RecordingLibrary(directory: recordingsDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("recordings", isDirectory: true))
  }
  var onPCM: ((Data, UUID?) -> Void)?
  var onError: ((Error, UUID?) -> Void)?
  /// Runtime recovery is independent of optional diagnostic collection.
  /// The bridge authorizes recovery only while this call owns an active session.
  var onConfigurationChange: ((UInt64) -> Void)?

  /// Opt-in instrumentation only. This never starts or configures audio.
  func setDiagnosticsEnabled(_ enabled: Bool, completion: (() -> Void)? = nil) {
    queue.async { [self] in
      diagnostics.setEnabled(enabled)
      completion?()
    }
  }

  func beginDiagnostics(_ callID: String) {
    queue.async { [self] in
      guard diagnostics.enabled else { return }
      diagnostics.begin(callID)
    }
  }

  /// The callback runs on the audio queue. No session state is read while off.
  func diagnosticSnapshot(for callID: String, completion: @escaping ([String: Any]?) -> Void) {
    queue.async { [self] in
      guard var values = diagnostics.snapshot(for: callID) else { completion(nil); return }
      values["engine_exists"] = graph != nil
      values["engine_running"] = graph?.isRunning ?? false
      values["queued_buffers"] = queuedBuffers
      values["muted"] = muted
      let session = AVAudioSession.sharedInstance()
      values["category"] = session.category.rawValue
      values["mode"] = session.mode.rawValue
      values["category_options"] = session.categoryOptions.rawValue
      switch session.recordPermission {
      case .granted: values["record_permission"] = "granted"
      case .denied: values["record_permission"] = "denied"
      case .undetermined: values["record_permission"] = "undetermined"
      @unknown default: values["record_permission"] = "unknown"
      }
      values["sample_rate"] = session.sampleRate
      values["input_channels"] = session.inputNumberOfChannels
      values["output_channels"] = session.outputNumberOfChannels
      values["output_volume"] = session.outputVolume
      // Port types describe routing without exposing device names or UIDs.
      values["input_ports"] = session.currentRoute.inputs.map { $0.portType.rawValue }
      values["output_ports"] = session.currentRoute.outputs.map { $0.portType.rawValue }
      completion(values)
    }
  }

  var usesReceiver: Bool {
    AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInReceiver }
  }

  var isSpeaker: Bool {
    AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
  }

  /// Configure before CallKit activates the session. Reapplying the category
  /// after activation can clear the user's temporary speaker override.
  func prepareSession() throws {
    let session = AVAudioSession.sharedInstance()
    let options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
    if session.category != .playAndRecord || session.mode != .voiceChat || session.categoryOptions != options {
      try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    }
  }

  func start(activate: Bool, callID: UUID? = nil) {
    queue.async { [self] in audioCallID = callID; startGraph(activate: activate) }
  }

  func recoverConfiguration(_ generation: UInt64) {
    queue.async { [self] in
      guard graph != nil, graphGeneration == generation else { return }
      // Route changes can briefly expose a zero or outdated hardware format.
      // Coalesce their notifications before rebuilding the capture tap.
      scheduleRecovery(generation, delay: recoveryDelay, attemptsRemaining: 2)
    }
  }

  private func scheduleRecovery(_ generation: UInt64, delay: TimeInterval, attemptsRemaining: Int) {
    recoveryWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.graph != nil, self.graphGeneration == generation else { return }
      self.recoveryWork = nil
      self.startGraph(activate: false, recoveryAttemptsRemaining: attemptsRemaining)
    }
    recoveryWork = work
    if delay <= 0 { work.perform() }
    else { queue.asyncAfter(deadline: .now() + delay, execute: work) }
  }

  private func startGraph(activate: Bool, recoveryAttemptsRemaining: Int = 0) {
    guard graph?.isRunning != true else { return }
    recoveryWork?.cancel(); recoveryWork = nil
    let callID = audioCallID
    do {
      if activate {
        try prepareSession()
        try AVAudioSession.sharedInstance().setActive(true)
      }
      let isNewGraph = graph == nil
      let current = graph ?? graphFactory()
      graph = current
      graphGeneration &+= 1
      let generation = graphGeneration
      pendingRecovery = nil; queuedBuffers = 0
      diagnostics.invalidateEngineCallbacks()
      if isNewGraph { current.onConfigurationChange = { [weak self, weak current] in
        // AVAudioEngine posts from an internal queue. Never tear down or
        // reconnect its nodes synchronously inside that notification.
        self?.queue.async { [weak self, weak current] in
          guard let self, let current, self.graph === current else { return }
          let generation = self.graphGeneration
          if let callID = self.diagnostics.activeCallID { self.onDiagnosticEvent?(callID, "engine_configuration_changed") }
          guard !current.isRunning, self.pendingRecovery != generation else { return }
          self.pendingRecovery = generation
          self.onConfigurationChange?(generation)
        }
      } }
      try current.start { [weak self, weak current] data in
        self?.queue.async { [weak self, weak current] in
          guard let self, let current, self.graph === current,
                self.graphGeneration == generation else { return }
          if self.diagnostics.active { self.diagnostics.recordPCM(data, input: true) }
          let transmitted = self.muted ? Data(count: data.count) : data
          self.recording?.write(transmitted, channel: 0)
          self.onPCM?(transmitted, callID)
        }
      }
      if diagnostics.active {
        diagnostics.record(.engineStarts)
        if let callID = diagnostics.activeCallID { onDiagnosticEvent?(callID, "engine_started") }
      }
    } catch {
      if recoveryAttemptsRemaining > 0, graph != nil {
        pendingRecovery = graphGeneration
        scheduleRecovery(graphGeneration, delay: recoveryDelay * 2, attemptsRemaining: recoveryAttemptsRemaining - 1)
        return
      }
      let failed = graph
      graph = nil; graphGeneration &+= 1; pendingRecovery = nil; queuedBuffers = 0
      diagnostics.invalidateEngineCallbacks(); failed?.stop()
      if diagnostics.active {
        diagnostics.recordFailure(error)
        if let callID = diagnostics.activeCallID { onDiagnosticEvent?(callID, "engine_failed") }
      }
      onError?(error, callID)
    }
  }

  func playDialTone(_ digit: String, inCall: Bool) {
    queue.async { [self] in
      guard let samples = KeypadSounds.samples(digit) else { return }
      if let graph, graph.isRunning { graph.playTone(samples) }
      else if !inCall { keypadSounds.play(digit, samples: samples) }
    }
  }

  func receive(_ data: Data) {
    queue.async { [self] in
      if diagnostics.active {
        diagnostics.recordPCM(data, input: false)
        if graph == nil { diagnostics.record(.dropsNoPlayer) }
        else if data.count % 2 == 0, !data.isEmpty, queuedBuffers >= 25 { diagnostics.record(.dropsQueueFull) }
      }
      guard let graph, data.count % 2 == 0, !data.isEmpty else { return }
      recording?.write(data, channel: 1)
      guard graph.isRunning, queuedBuffers < 25 else { return }
      let generation = graphGeneration
      queuedBuffers += 1
      let diagnosticGeneration = diagnostics.active ? diagnostics.playbackScheduled() : nil
      let scheduled = graph.play(data) { [weak self, weak graph] in
        self?.queue.async { [weak self, weak graph] in
          guard let self, let graph, self.graph === graph, self.graphGeneration == generation else { return }
          self.queuedBuffers = max(0, self.queuedBuffers - 1)
          if self.diagnostics.active { self.diagnostics.playbackCompleted(generation: diagnosticGeneration) }
        }
      }
      if !scheduled { queuedBuffers = max(0, queuedBuffers - 1) }
    }
  }

  func setMuted(_ value: Bool) { queue.async { self.muted = value } }
  func setSpeaker(_ value: Bool, completion: @escaping (Result<Bool, Error>) -> Void) {
    queue.async {
      do {
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(value ? .speaker : .none)
        completion(.success(self.isSpeaker))
      } catch { completion(.failure(error)) }
    }
  }
  func startRecording(metadata: [String: Any] = [:], completion: @escaping (Result<RecordingSegment, Error>) -> Void) {
    queue.async { [self] in
      do {
        if let recording { completion(.success(RecordingSegment(id: recording.url.lastPathComponent, startedAt: recording.createdAt))); return }
        let file = try recordingLibrary.create(metadata: metadata)
        recording = file; completion(.success(RecordingSegment(id: file.url.lastPathComponent, startedAt: file.createdAt)))
      } catch { completion(.failure(error)) }
    }
  }
  func stopRecording(id: String? = nil, completion: @escaping (String?) -> Void) {
    queue.async { [self] in
      guard id == nil || recording?.url.lastPathComponent == id else { completion(nil); return }
      completion(finishRecording())
    }
  }
  private func finishRecording() -> String? {
    guard let file = recording else { return nil }
    file.close(); recording = nil
    if let entry = try? recordingLibrary.entry(file.url, active: false) { onRecordingFinished?(entry) }
    return file.url.lastPathComponent
  }
  func listRecordings(completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    queue.async { [self] in
      let activeID = recording?.url.lastPathComponent
      recordingCatalogQueue.async { [self] in
        completion(Result { try recordingLibrary.list(activeID: activeID) })
      }
    }
  }
  func recordingURL(id: String, completion: @escaping (Result<URL, Error>) -> Void) {
    queue.async { [self] in
      completion(Result {
        let file = try recordingLibrary.resolve(id)
        guard recording?.url.lastPathComponent != file.lastPathComponent,
              try recordingLibrary.entry(file, active: false)["ready"] as? Bool == true else { throw RecordingLibrary.failure("录音尚未保存完成") }
        return file
      })
    }
  }
  func stop(deactivate: Bool) {
    queue.async { [self] in
      _ = finishRecording()
      let previous = graph
      recoveryWork?.cancel(); recoveryWork = nil
      graphGeneration &+= 1; pendingRecovery = nil; audioCallID = nil; graph = nil; queuedBuffers = 0
      diagnostics.invalidateEngineCallbacks()
      previous?.stop()
      if deactivate { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
      if diagnostics.active, previous != nil {
        diagnostics.record(.engineStops)
        if let callID = diagnostics.activeCallID { onDiagnosticEvent?(callID, "engine_stopped") }
      }
    }
  }

}

/// The AVAudioEngine and its nodes survive a configuration change together.
/// Re-enabling voice processing on a new engine can itself change the hardware
/// format again; only the capture tap/converter are rebuilt during recovery.
class VoiceAudioGraph {
  private lazy var engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let tone = AVAudioPlayerNode()
  private var configured = false
  private var tapInstalled = false
  private var observer: NSObjectProtocol?
  var onConfigurationChange: (() -> Void)?

  var isRunning: Bool { engine.isRunning }

  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  func start(onPCM: @escaping (Data) -> Void) throws {
    let input = engine.inputNode
    if !configured {
      observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in self?.onConfigurationChange?() }
      try? input.setVoiceProcessingEnabled(true)
      guard let playback = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false) else { throw unavailableInput() }
      engine.attach(player); engine.attach(tone)
      // Leave mainMixer -> output implicit: AVAudioEngine updates that format
      // automatically on restart as the hardware changes sample rate/channels.
      engine.connect(player, to: engine.mainMixerNode, format: playback)
      engine.connect(tone, to: engine.mainMixerNode, format: playback)
      configured = true
    }
    engine.stop(); player.stop(); tone.stop()
    if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
    let hardware = input.outputFormat(forBus: 0)
    guard hardware.sampleRate > 0, hardware.channelCount > 0,
          let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 8000, channels: 1, interleaved: true),
          let converter = AVAudioConverter(from: hardware, to: wire) else { throw unavailableInput() }
    input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { buffer, _ in
      let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 8000 / hardware.sampleRate)) + 16
      guard let converted = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: capacity) else { return }
      var supplied = false
      var failure: NSError?
      converter.convert(to: converted, error: &failure) { _, status in
        if supplied { status.pointee = .noDataNow; return nil }
        supplied = true; status.pointee = .haveData; return buffer
      }
      guard failure == nil, converted.frameLength > 0, let samples = converted.int16ChannelData?[0] else { return }
      onPCM(Data(bytes: samples, count: Int(converted.frameLength) * 2))
    }
    tapInstalled = true
    engine.prepare()
    do { try engine.start() }
    catch { input.removeTap(onBus: 0); tapInstalled = false; throw error }
    player.play()
  }

  private func unavailableInput() -> Error {
    NSError(domain: "RindtAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风音频设备"])
  }

  func play(_ data: Data, completion: @escaping () -> Void) -> Bool {
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
          let samples = buffer.floatChannelData?[0] else { return false }
    buffer.frameLength = buffer.frameCapacity
    data.withUnsafeBytes { raw in
      for index in 0..<Int(buffer.frameLength) {
        let lo = UInt16(raw[index * 2]), hi = UInt16(raw[index * 2 + 1]) << 8
        samples[index] = Float(Int16(bitPattern: lo | hi)) / 32768
      }
    }
    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
    return true
  }

  func playTone(_ samples: [Int16]) {
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
          let output = buffer.floatChannelData?[0] else { return }
    buffer.frameLength = buffer.frameCapacity
    for (index, sample) in samples.enumerated() { output[index] = Float(sample) / 32768 }
    tone.stop(); tone.scheduleBuffer(buffer); tone.play()
  }

  func stop() {
    if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
    if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
    player.stop(); tone.stop(); engine.stop()
  }
}

/// Queue-confined counts only: no PCM, account, route identity, or error text is retained.
/// Generation tokens keep delayed playback completions out of later calls/engines.
struct VoiceAudioDiagnostics {
  enum Counter: String, CaseIterable {
    case inputBuffers = "input_buffers", inputBytes = "input_bytes", inputNonzeroBuffers = "input_nonzero_buffers"
    case receivedBuffers = "received_buffers", receivedBytes = "received_bytes", receivedNonzeroBuffers = "received_nonzero_buffers"
    case playbackScheduled = "playback_scheduled", playbackCompleted = "playback_completed"
    case dropsNoPlayer = "drops_no_player", dropsQueueFull = "drops_queue_full"
    case engineStarts = "engine_starts", engineFailures = "engine_failures", engineStops = "engine_stops"
  }
  private(set) var enabled = false
  private var callID: String?
  private var generation: UInt64 = 0
  private var counts: [Counter: Int] = [:]
  private var lastError: (domain: String, code: Int)?
  var active: Bool { enabled && callID != nil }
  var activeCallID: String? { active ? callID : nil }

  mutating func setEnabled(_ value: Bool) {
    guard enabled != value else { return }
    enabled = value; generation &+= 1
    callID = nil; counts.removeAll(); lastError = nil
  }
  mutating func begin(_ id: String) {
    guard enabled else { return }
    generation &+= 1; callID = id; counts.removeAll(); lastError = nil
  }
  mutating func record(_ counter: Counter) {
    guard active else { return }
    counts[counter, default: 0] += 1
  }
  mutating func recordPCM(_ data: Data, input: Bool) {
    guard active else { return }
    record(input ? .inputBuffers : .receivedBuffers)
    counts[input ? .inputBytes : .receivedBytes, default: 0] += data.count
    if data.contains(where: { $0 != 0 }) { record(input ? .inputNonzeroBuffers : .receivedNonzeroBuffers) }
  }
  mutating func playbackScheduled() -> UInt64? {
    guard active else { return nil }
    record(.playbackScheduled); return generation
  }
  mutating func playbackCompleted(generation token: UInt64?) {
    guard active, token == generation else { return }
    record(.playbackCompleted)
  }
  mutating func invalidateEngineCallbacks() {
    guard active else { return }
    generation &+= 1
  }
  mutating func recordFailure(_ error: Error) {
    guard active else { return }
    record(.engineFailures)
    let error = error as NSError
    lastError = (error.domain, error.code)
  }
  func snapshot(for id: String) -> [String: Any]? {
    guard active, callID == id else { return nil }
    var values = Dictionary(uniqueKeysWithValues: Counter.allCases.map { ($0.rawValue, counts[$0, default: 0] as Any) })
    if let lastError {
      values["last_error_domain"] = lastError.domain
      values["last_error_code"] = lastError.code
    }
    return values
  }
}

struct RecordingSegment {
  let id: String
  let startedAt: Int64
}

/// The library resolves only WAV basenames in the app's recording directory.
/// Old sandbox paths can be looked up after reinstall/restore without opening
/// the original path or exposing the rest of Documents.
final class RecordingLibrary {
  let directory: URL
  init(directory: URL) { self.directory = directory.standardizedFileURL }
  static func failure(_ message: String) -> NSError { NSError(domain: "RindtRecording", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }

  func create(metadata: [String: Any]) throws -> PCMRecording {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("call-\(UUID().uuidString).wav")
    var stored = metadata.filter { ["account", "number", "callUUID", "accountKey"].contains($0.key) && $0.value is String }
    let file = try PCMRecording(url: url)
    stored["createdAt"] = file.createdAt
    do {
      try JSONSerialization.data(withJSONObject: stored).write(to: url.appendingPathExtension("json"), options: .atomic)
      return file
    } catch {
      file.close()
      throw error
    }
  }
  func resolve(_ value: String) throws -> URL {
    guard !value.isEmpty, !value.contains("\u{0}"), value.first == "/" || !value.contains("/") else { throw Self.failure("录音不存在") }
    let name = (value as NSString).lastPathComponent
    guard name != ".", name != "..", (name as NSString).pathExtension.lowercased() == "wav" else { throw Self.failure("录音不存在") }
    let file = directory.appendingPathComponent(name)
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
          file.resolvingSymlinksInPath().deletingLastPathComponent() == directory.resolvingSymlinksInPath() else { throw Self.failure("录音不存在") }
    return file
  }
  func entry(_ file: URL, active: Bool) throws -> [String: Any] {
    let attrs = try file.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
    let metadataURL = file.appendingPathExtension("json")
    let metadata = (try? Data(contentsOf: metadataURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    var item: [String: Any] = ["id": file.lastPathComponent,
      "createdAt": metadata["createdAt"] as? NSNumber ?? NSNumber(value: Int64((attrs.creationDate ?? attrs.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000)),
      "size": attrs.fileSize ?? 0, "active": active, "ready": false, "duration": 0.0]
    for field in ["account", "number", "callUUID", "accountKey"] { if let value = metadata[field] as? String { item[field] = value } }
    if !active, let audio = try? AVAudioFile(forReading: file), audio.fileFormat.sampleRate > 0 {
      item["duration"] = Double(audio.length) / audio.fileFormat.sampleRate
      item["ready"] = true
    }
    return item
  }
  func list(activeID: String? = nil) throws -> [[String: Any]] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
      .filter { $0.pathExtension.lowercased() == "wav" }
      .compactMap { file -> [String: Any]? in
        guard let resolved = try? resolve(file.lastPathComponent) else { return nil }
        return try? entry(resolved, active: resolved.lastPathComponent == activeID)
      }
      .sorted { (($0["createdAt"] as? NSNumber)?.doubleValue ?? 0) > (($1["createdAt"] as? NSNumber)?.doubleValue ?? 0) }
  }
}

/// Local keypad feedback never changes the call's audio session or sends PCM
/// to the peer. During a call VoiceAudio mixes it into the existing output.
final class KeypadSounds {
  private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rindt-keypad-\(UUID().uuidString)", isDirectory: true)
  private var sounds: [String: SystemSoundID] = [:]

  static func samples(_ digit: String) -> [Int16]? {
    let keys = Array("123A456B789C*0#D").map(String.init)
    guard let index = keys.firstIndex(of: digit) else { return nil }
    let low = [697.0, 770.0, 852.0, 941.0][index / 4]
    let high = [1209.0, 1336.0, 1477.0, 1633.0][index % 4]
    let count = 960 // 120 ms at 8 kHz, with a 5 ms fade to avoid clicks.
    return (0..<count).map { frame in
      let time = Double(frame) / 8000
      let fade = min(1.0, Double(min(frame, count - 1 - frame)) / 40)
      return Int16((sin(2 * .pi * low * time) + sin(2 * .pi * high * time)) * 5000 * fade)
    }
  }

  static func wav(_ samples: [Int16]) -> Data {
    var data = Data()
    func text(_ value: String) { data.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    let size = UInt32(samples.count * 2)
    text("RIFF"); u32(size + 36); text("WAVEfmt "); u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16); text("data"); u32(size)
    for sample in samples { u16(UInt16(bitPattern: sample)) }
    return data
  }

  func play(_ digit: String, samples: [Int16]) {
    if let sound = sounds[digit] { AudioServicesPlaySystemSound(sound); return }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let file = directory.appendingPathComponent("\(digit.utf8.first!).wav")
      try Self.wav(samples).write(to: file)
      var sound: SystemSoundID = 0
      guard AudioServicesCreateSystemSoundID(file as CFURL, &sound) == kAudioServicesNoError else { return }
      sounds[digit] = sound
      AudioServicesPlaySystemSound(sound)
    } catch { /* Key feedback must not prevent dialing. */ }
  }

  deinit {
    for sound in sounds.values { AudioServicesDisposeSystemSoundID(sound) }
    try? FileManager.default.removeItem(at: directory)
  }
}

/// Two channels preserve both sides and their timing without doubling duration.
final class PCMRecording {
  let url: URL
  let createdAt = Int64(Date().timeIntervalSince1970 * 1000)
  private let file: FileHandle
  private let started = ProcessInfo.processInfo.systemUptime
  private var cursors = [Int64(0), Int64(0)]
  private var frames: Int64 = 0
  private var closed = false
  init(url: URL) throws {
    self.url = url
    FileManager.default.createFile(atPath: url.path, contents: Data(count: 44))
    file = try FileHandle(forUpdating: url)
  }
  func write(_ data: Data, channel: Int) {
    guard !closed else { return }
    let count = Int64(data.count / 2)
    let now = max(0, Int64((ProcessInfo.processInfo.systemUptime - started) * 8000) - count)
    let offset = max(cursors[channel], now)
    let length = Int(count * 4)
    do {
      try file.seek(toOffset: UInt64(44 + offset * 4))
      var interleaved = try file.read(upToCount: length) ?? Data()
      if interleaved.count < length { interleaved.append(Data(count: length - interleaved.count)) }
      for i in 0..<Int(count) { interleaved[i * 4 + channel * 2] = data[i * 2]; interleaved[i * 4 + channel * 2 + 1] = data[i * 2 + 1] }
      try file.seek(toOffset: UInt64(44 + offset * 4)); try file.write(contentsOf: interleaved)
      cursors[channel] = offset + count; frames = max(frames, offset + count)
    } catch { /* A failed recording must not disconnect the voice call. */ }
  }
  func close() {
    guard !closed else { return }
    closed = true
    var header = Data()
    func text(_ value: String) { header.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
    func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
    let size = UInt32(clamping: frames * 4)
    text("RIFF"); u32(size + 36); text("WAVEfmt "); u32(16); u16(1); u16(2); u32(8000); u32(32000); u16(4); u16(16); text("data"); u32(size)
    try? file.seek(toOffset: 0); try? file.write(contentsOf: header); try? file.close()
  }
}
