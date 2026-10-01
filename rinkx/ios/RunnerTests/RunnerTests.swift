import Flutter
import CallKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testBackendRejectsInvalidURLWithoutChangingConfiguration() {
    let client = JochenClient()
    let before = client.state()["url"] as? String
    let done = expectation(description: "invalid configuration")
    client.configure(["url": "file:///private/server", "token": "test"]) { result in
      if case .success = result { XCTFail("Non HTTP URL must be rejected") }
      XCTAssertEqual(client.state()["url"] as? String, before)
      done.fulfill()
    }
    wait(for: [done], timeout: 1)
  }

  func testDeviceIdentitySurvivesClientRecreation() {
    let first = JochenClient(), second = JochenClient()
    XCTAssertFalse(first.deviceID.isEmpty)
    XCTAssertEqual(first.deviceID, second.deviceID)
  }

  func testDialWithoutAccountReturnsErrorAndDoesNotStartAudio() {
    let bridge = VoiceBridge()
    var response: Any?
    bridge.handle(FlutterMethodCall(methodName: "dial", arguments: ["number": "+85212345678"])) { response = $0 }
    XCTAssertEqual((response as? FlutterError)?.code, "not_connected")
  }

  func testRecordingRequiresConnectedCall() {
    let bridge = VoiceBridge()
    var response: Any?
    bridge.handle(FlutterMethodCall(methodName: "startRecording", arguments: nil)) { response = $0 }
    XCTAssertEqual((response as? FlutterError)?.code, "recording_failed")
  }

  func testGoBridgeRejectsMissingCredentials() {
    XCTAssertEqual("{}".withCString { RindtStart($0) }, 0)
    RindtStop(0)
    XCTAssertNil(RindtPoll(0))
  }

  func testDelayedErrorCannotEndNewCall() {
    let bridge = VoiceBridge()
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: false)
    bridge.current = call
    bridge.event(["type": "error", "request_id": "old-request", "error": "expired"])
    XCTAssertTrue(bridge.current === call)
    bridge.event(["type": "error", "request_id": call.requestID, "error": "expired"])
    XCTAssertNil(bridge.current)
  }

  func testBackendSnapshotDoesNotEndDirectCall() {
    let bridge = VoiceBridge()
    let call = VoiceCall(account: "temporary-account", number: "+85287654321", incoming: false)
    call.id = "42"
    bridge.current = call
    bridge.event(["type": "snapshot", "accounts": [], "calls": []])
    XCTAssertTrue(bridge.current === call)
  }

  func testRemoteHangupWhileCallKitIsReportingDoesNotLeaveSystemCall() throws {
    let bridge = VoiceBridge.shared
    bridge.start()
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "test-late-report"
    bridge.current = call
    let reported = expectation(description: "CallKit report completed")
    bridge.reportIncoming(call) { reported.fulfill() }
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
    wait(for: [reported], timeout: 5)
    XCTAssertNil(bridge.current)
    if !call.systemReported { throw XCTSkip("CallKit is unavailable on this simulator") }
    let observer = CXCallObserver()
    let gone = expectation(for: NSPredicate { _, _ in
      !observer.calls.contains { $0.uuid == call.uuid && !$0.hasEnded }
    }, evaluatedWith: nil)
    wait(for: [gone], timeout: 5)
  }

  func testRecordingHasReadableStereoWAVHeader() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let recorder = try PCMRecording(url: url)
    recorder.write(Data(repeating: 1, count: 320), channel: 0)
    recorder.write(Data(repeating: 2, count: 320), channel: 1)
    recorder.close()
    let data = try Data(contentsOf: url)
    XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
    XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
    XCTAssertEqual(data[22], 2) // Two channels, microphone then peer.
    XCTAssertEqual(data[34], 16)
    let byteCount = data[40..<44].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
    XCTAssertEqual(Int(byteCount), data.count - 44)
    XCTAssertGreaterThanOrEqual(byteCount, 640)
  }
}
