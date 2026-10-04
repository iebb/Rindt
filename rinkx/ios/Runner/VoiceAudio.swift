import AVFoundation
import AudioToolbox

/// Hardware audio is confined to one queue. The wire format matches Jochen:
/// signed 16-bit little-endian, mono, 8 kHz. No audio runs while merely logged in.
class VoiceAudio {
  private let queue = DispatchQueue(label: "rinkx.audio")
  private var engine: AVAudioEngine?
  private var player: AVAudioPlayerNode?
  private var tonePlayer: AVAudioPlayerNode?
  private let keypadSounds = KeypadSounds()
  private var queuedBuffers = 0
  private var muted = false
  private var recording: PCMRecording?
  var onPCM: ((Data) -> Void)?
  var onError: ((Error) -> Void)?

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

  func start(activate: Bool) {
    queue.async { [self] in
      guard engine == nil else { return }
      do {
        let session = AVAudioSession.sharedInstance()
        if activate {
          try prepareSession()
          try session.setActive(true)
        }
        let audio = AVAudioEngine()
        let input = audio.inputNode
        // Voice processing provides echo cancellation on device. Simulator
        // hardware can reject it; ordinary audio remains usable in that case.
        try? input.setVoiceProcessingEnabled(true)
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 8000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hardware, to: wire),
              let playback = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false) else {
          throw NSError(domain: "RindtAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风音频设备"])
        }
        let output = AVAudioPlayerNode()
        audio.attach(output)
        audio.connect(output, to: audio.mainMixerNode, format: playback)
        let tone = AVAudioPlayerNode()
        audio.attach(tone)
        audio.connect(tone, to: audio.mainMixerNode, format: playback)
        input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
          let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 8000 / hardware.sampleRate)) + 16
          guard let converted = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: capacity) else { return }
          var supplied = false
          var failure: NSError?
          converter.convert(to: converted, error: &failure) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
          }
          guard failure == nil, converted.frameLength > 0,
                let samples = converted.int16ChannelData?[0] else { return }
          let data = Data(bytes: samples, count: Int(converted.frameLength) * 2)
          self?.queue.async { [weak self] in
            guard let self, self.engine != nil else { return }
            let transmitted = self.muted ? Data(count: data.count) : data
            self.recording?.write(transmitted, channel: 0)
            self.onPCM?(transmitted)
          }
        }
        audio.prepare()
        do { try audio.start() } catch { input.removeTap(onBus: 0); throw error }
        output.play()
        engine = audio; player = output; tonePlayer = tone
      } catch { onError?(error) }
    }
  }

  func playDialTone(_ digit: String, inCall: Bool) {
    queue.async { [self] in
      guard let samples = KeypadSounds.samples(digit) else { return }
      if let engine, engine.isRunning, let tonePlayer,
         let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false),
         let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
         let output = buffer.floatChannelData?[0] {
        buffer.frameLength = buffer.frameCapacity
        for (index, sample) in samples.enumerated() { output[index] = Float(sample) / 32768 }
        tonePlayer.stop(); tonePlayer.scheduleBuffer(buffer); tonePlayer.play()
      } else if !inCall {
        keypadSounds.play(digit, samples: samples)
      }
    }
  }

  func receive(_ data: Data) {
    queue.async { [self] in
      guard let player, data.count % 2 == 0, !data.isEmpty else { return }
      recording?.write(data, channel: 1)
      // Bound playback latency after a stalled network or interrupted audio route.
      guard queuedBuffers < 25,
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
            let samples = buffer.floatChannelData?[0] else { return }
      buffer.frameLength = buffer.frameCapacity
      data.withUnsafeBytes { raw in
        for index in 0..<Int(buffer.frameLength) {
          let lo = UInt16(raw[index * 2]), hi = UInt16(raw[index * 2 + 1]) << 8
          samples[index] = Float(Int16(bitPattern: lo | hi)) / 32768
        }
      }
      queuedBuffers += 1
      player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        self?.queue.async { [weak self] in self?.queuedBuffers = max(0, (self?.queuedBuffers ?? 1) - 1) }
      }
    }
  }

  func setMuted(_ value: Bool) { queue.async { self.muted = value } }
  func setSpeaker(_ value: Bool) throws {
    try AVAudioSession.sharedInstance().overrideOutputAudioPort(value ? .speaker : .none)
  }
  func startRecording(completion: @escaping (Result<String, Error>) -> Void) {
    queue.async { [self] in
      do {
        if let recording { completion(.success(recording.url.path)); return }
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = try PCMRecording(url: directory.appendingPathComponent("call-\(UUID().uuidString).wav"))
        recording = file; completion(.success(file.url.path))
      } catch { completion(.failure(error)) }
    }
  }
  func stopRecording(completion: @escaping (String?) -> Void) {
    queue.async { [self] in let path = recording?.url.path; recording?.close(); recording = nil; completion(path) }
  }
  func stop(deactivate: Bool) {
    queue.async { [self] in
      recording?.close(); recording = nil
      engine?.inputNode.removeTap(onBus: 0)
      player?.stop(); tonePlayer?.stop(); engine?.stop(); engine = nil; player = nil; tonePlayer = nil; queuedBuffers = 0
      if deactivate { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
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
  private let file: FileHandle
  private let started = ProcessInfo.processInfo.systemUptime
  private var cursors = [Int64(0), Int64(0)]
  private var frames: Int64 = 0
  init(url: URL) throws {
    self.url = url
    FileManager.default.createFile(atPath: url.path, contents: Data(count: 44))
    file = try FileHandle(forUpdating: url)
  }
  func write(_ data: Data, channel: Int) {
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
    var header = Data()
    func text(_ value: String) { header.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
    func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
    let size = UInt32(clamping: frames * 4)
    text("RIFF"); u32(size + 36); text("WAVEfmt "); u32(16); u16(1); u16(2); u32(8000); u32(32000); u16(4); u16(16); text("data"); u32(size)
    try? file.seek(toOffset: 0); try? file.write(contentsOf: header); try? file.close()
  }
}
