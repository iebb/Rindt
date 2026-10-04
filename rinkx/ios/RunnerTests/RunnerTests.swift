import Flutter
import AVFoundation
import CallKit
import UIKit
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

  func testBackendRejectsUnauthorizedReplacementAndKeepsOriginalConfiguration() {
    let stub = stubSession(statuses: [401])
    let session = stub.session
    let client = JochenClient(configuration: ["url": "https://original.test", "token": "original", "deviceId": "test-device", "accounts": ["+85212345678"]], session: session)
    let done = expectation(description: "unauthorized replacement rejected")
    client.configure(["url": "https://replacement.test", "token": "wrong", "accounts": []]) { result in
      guard case .failure(let error) = result else { XCTFail("Expected failure"); done.fulfill(); return }
      XCTAssertEqual(JochenClient.code(error), "unauthorized")
      XCTAssertEqual(client.configuration["url"] as? String, "https://original.test")
      XCTAssertEqual(client.configuration["token"] as? String, "original")
      XCTAssertEqual(client.accounts, ["+85212345678"])
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
    client.disconnect(); session.invalidateAndCancel()
  }

  func testBackendRetriesReloadButDoesNotRetryRejectedCredentials() {
    let stub = stubSession(statuses: [503, 503, 401])
    let session = stub.session
    let client = JochenClient(configuration: ["deviceId": "test-device"], session: session)
    let done = expectation(description: "reload retries finish")
    client.configure(["url": "https://replacement.test", "token": "wrong", "accounts": []]) { result in
      guard case .failure(let error) = result else { XCTFail("Expected failure"); done.fulfill(); return }
      XCTAssertEqual(JochenClient.code(error), "unauthorized")
      XCTAssertEqual(stub.fixture.requestCount, 3)
      XCTAssertFalse(client.configured)
      XCTAssertEqual(client.connectionState, "failed")
      done.fulfill()
    }
    wait(for: [done], timeout: 4)
    session.invalidateAndCancel()
  }

  func testBackendDoesNotAcceptUnrelatedSuccessfulHTTPPage() {
    let stub = stubSession(statuses: [200], body: "<html>Login</html>")
    let session = stub.session
    let client = JochenClient(configuration: ["deviceId": "test-device"], session: session)
    let done = expectation(description: "invalid server rejected")
    client.configure(["url": "https://replacement.test", "token": "token", "accounts": []]) { result in
      guard case .failure(let error) = result else { XCTFail("Expected failure"); done.fulfill(); return }
      XCTAssertEqual(JochenClient.code(error), "invalid_response")
      XCTAssertFalse(client.configured)
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
    session.invalidateAndCancel()
  }

  func testHistoryResponseAfterBackendGenerationChangesIsDiscarded() {
    let body = "{\"messages\":[{\"event_id\":\"old-history\",\"account\":\"+85212345678\",\"sender\":\"+85287654321\",\"text\":\"Old server\"}]}"
    let stub = stubSession(statuses: [200], body: body)
    let client = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: stub.session)
    let staleEvent = expectation(description: "Old server history must not reach the replacement session")
    staleEvent.isInverted = true
    client.onEvent = { _ in staleEvent.fulfill() }
    client.refreshMessages()
    // A configuration replacement calls disconnect before adopting the new
    // server. HTTP requests can still complete after the socket generation ends.
    client.disconnect()
    wait(for: [staleEvent], timeout: 0.3)
    XCTAssertEqual(stub.fixture.requestCount, 1)
    stub.session.invalidateAndCancel()
  }

  func testCurrentSubscribedHistoryStillArrives() {
    let stub = stubSession(statuses: [200], body: "{\"messages\":[{\"event_id\":\"current-history\",\"account\":\"+85212345678\"}]}")
    let client = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: stub.session)
    let arrived = expectation(description: "Current history delivered")
    client.onEvent = { event in
      XCTAssertEqual(event["event_id"] as? String, "current-history")
      XCTAssertEqual(event["source"] as? String, "history")
      arrived.fulfill()
    }
    client.refreshMessages()
    wait(for: [arrived], timeout: 2)
    client.disconnect(); stub.session.invalidateAndCancel()
  }

  private func stubSession(statuses: [Int], body: String = "{}") -> (session: URLSession, fixture: BackendHTTPFixture) {
    let id = UUID().uuidString
    let fixture = BackendHTTPFixture(statuses: statuses, body: body)
    BackendURLProtocol.register(fixture, id: id)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [BackendURLProtocol.self]
    configuration.httpAdditionalHeaders = [BackendURLProtocol.fixtureHeader: id]
    return (URLSession(configuration: configuration), fixture)
  }

  func testDialWithoutAccountReturnsErrorAndDoesNotStartAudio() {
    let bridge = VoiceBridge()
    var response: Any?
    bridge.handle(FlutterMethodCall(methodName: "dial", arguments: ["number": "+85212345678"])) { response = $0 }
    XCTAssertEqual((response as? FlutterError)?.code, "not_connected")
  }

  func testSystemRouteNotificationReadsActualOutputWithoutOverridingIt() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    bridge.current = call
    for speaker in [true, false, true, false] {
      audio.speakerOutput = speaker
      NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
      XCTAssertEqual(call.speaker, speaker)
    }
    XCTAssertTrue(audio.speakerRequests.isEmpty)
    XCTAssertEqual(audio.preparations, 0)
  }

  func testSpeakerRequestReturnsActualRouteWhileSystemChangeIsPending() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    bridge.current = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    var response: Bool?
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": true])) { response = $0 as? Bool }
    XCTAssertEqual(audio.speakerRequests, [true])
    XCTAssertEqual(response, false)
    XCTAssertEqual(bridge.current?.speaker, false)
    audio.speakerOutput = true
    NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
    XCTAssertEqual(bridge.current?.speaker, true)
  }

  func testCallKitInterruptionWaitsForSystemAudioActivation() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    call.state = "connected"; call.systemReported = true; bridge.current = call
    let provider = CXProvider(configuration: CXProviderConfiguration(localizedName: "Test"))
    defer { provider.invalidate() }
    func resume() {
      NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue, AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
    }
    resume()
    XCTAssertTrue(audio.starts.isEmpty, "A system call must not activate its own session")
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    XCTAssertEqual(audio.starts, [false])
    bridge.provider(provider, didDeactivate: AVAudioSession.sharedInstance())
    resume()
    XCTAssertEqual(audio.starts, [false])
    call.systemReported = false
    resume()
    XCTAssertEqual(audio.starts, [false, true], "Direct calls still resume their own session")
    XCTAssertEqual(audio.preparations, 0)
  }

  func testKeypadFeedbackDoesNotConfigureOrActivateCallAudio() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    bridge.handle(FlutterMethodCall(methodName: "playDialTone", arguments: ["digit": "1"])) { _ in }
    bridge.current = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    bridge.handle(FlutterMethodCall(methodName: "playDialTone", arguments: ["digit": "#"])) { _ in }
    XCTAssertEqual(audio.tones.map { $0.0 }, ["1", "#"])
    XCTAssertEqual(audio.tones.map { $0.1 }, [false, true])
    XCTAssertEqual(audio.preparations, 0)
    XCTAssertTrue(audio.starts.isEmpty)
    XCTAssertTrue(audio.speakerRequests.isEmpty)
  }

  func testKeypadWAVsAreShortPlayableTones() throws {
    for digit in "0123456789*#ABCD" {
      let samples = try XCTUnwrap(KeypadSounds.samples(String(digit)))
      XCTAssertTrue(samples.contains { $0 != 0 })
      let player = try AVAudioPlayer(data: KeypadSounds.wav(samples))
      XCTAssertEqual(player.duration, 0.12, accuracy: 0.001)
      XCTAssertEqual(player.numberOfChannels, 1)
    }
    XCTAssertNil(KeypadSounds.samples("invalid"))
  }

  func testSystemKeypadActionCompletesWithoutWaitingForTimeout() {
    let bridge = VoiceBridge(audio: AudioSpy())
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    call.state = "connected"; bridge.current = call
    let provider = CXProvider(configuration: CXProviderConfiguration(localizedName: "Test"))
    defer { provider.invalidate() }
    let action = DTMFActionSpy(call: call.uuid, digits: "12#", type: .singleTone)
    bridge.provider(provider, perform: action)
    XCTAssertTrue(action.fulfilled)
    XCTAssertEqual(bridge.current?.state, "connected")
  }

  func testBackendAccountSelectionWithoutReadyReturnsImmediatelyOnlyOnce() {
    let stub = stubSession(statuses: [401])
    let session = stub.session
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: session)
    let bridge = VoiceBridge(backend: backend)
    var responses: [[String: Any]] = []
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: ["e164": "+85212345678", "accountKey": "saved-account"])) { result in
      guard let value = result as? [String: Any] else { XCTFail("Expected account state"); return }
      responses.append(value)
    }
    XCTAssertEqual(responses.count, 1)
    XCTAssertEqual(responses.first?["loggedIn"] as? Bool, false)
    XCTAssertEqual(responses.first?["status"] as? String, "offline")
    bridge.event(["type": "ready", "account": "+85212345678"])
    XCTAssertEqual(responses.count, 1, "Later readiness must use accountStatus, not complete login again")
    bridge.handle(FlutterMethodCall(methodName: "logout", arguments: nil)) { _ in }
    XCTAssertEqual(responses.count, 1)
    backend.disconnect(); session.invalidateAndCancel()
  }

  func testBackendAccountSelectionReturnsExistingUpstreamReadiness() {
    let stub = stubSession(statuses: [401])
    let session = stub.session
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: session)
    let bridge = VoiceBridge(backend: backend)
    backend.connect()
    bridge.event(["type": "ready", "account": "+85212345678"])
    var response: [String: Any]?
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: ["e164": "+85212345678", "accountKey": "saved-account"])) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["loggedIn"] as? Bool, true)
    XCTAssertEqual(response?["status"] as? String, "online")
    backend.disconnect(); session.invalidateAndCancel()
  }

  func testBackendDisconnectClearsAccountReadinessUntilNextReadyEvent() {
    let stub = stubSession(statuses: [401])
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: stub.session)
    let bridge = VoiceBridge(backend: backend)
    backend.connect()
    bridge.event(["type": "ready", "account": "+85212345678"])
    backend.onStatus?()
    var response: [String: Any]?
    let login = FlutterMethodCall(methodName: "login", arguments: ["e164": "+85212345678", "accountKey": "saved-account"])
    bridge.handle(login) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["loggedIn"] as? Bool, false)
    XCTAssertEqual(response?["status"] as? String, "offline")
    bridge.event(["type": "ready", "account": "+85212345678"])
    bridge.handle(login) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["loggedIn"] as? Bool, true)
    backend.disconnect(); stub.session.invalidateAndCancel()
  }

  func testEmptyBackendSnapshotClearsDeletedAccountReadiness() {
    let stub = stubSession(statuses: [401])
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "deviceId": "test-device", "accounts": ["+85212345678"]], session: stub.session)
    let bridge = VoiceBridge(backend: backend)
    backend.connect()
    bridge.event(["type": "ready", "account": "+85212345678"])
    bridge.event(["type": "snapshot", "accounts": [], "calls": []])
    var response: [String: Any]?
    let login = FlutterMethodCall(methodName: "login", arguments: ["e164": "+85212345678", "accountKey": "saved-account"])
    bridge.handle(login) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["loggedIn"] as? Bool, false)
    XCTAssertEqual(response?["status"] as? String, "offline")
    bridge.event(["type": "snapshot", "accounts": [["account": "+85212345678", "state": "ready"]], "calls": []])
    bridge.handle(login) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["loggedIn"] as? Bool, true)
    backend.disconnect(); stub.session.invalidateAndCancel()
  }

  func testPushRegistrationFailureSurvivesStatusRefreshUntilRegistrationSucceeds() {
    let previous = UserDefaults.standard.object(forKey: "rinkx.apns")
    defer { UserDefaults.standard.set(previous, forKey: "rinkx.apns") }
    let bridge = VoiceBridge(backend: JochenClient(configuration: ["callkitEnabled": false]))
    bridge.apnsFailed(NSError(domain: "test", code: 1))
    var state: [String: Any]?
    let initialize = FlutterMethodCall(methodName: "initialize", arguments: nil)
    bridge.handle(initialize) { state = $0 as? [String: Any] }
    XCTAssertEqual(state?["pushErrorCode"] as? String, "push_registration_failed")
    bridge.backend.onStatus?()
    bridge.handle(initialize) { state = $0 as? [String: Any] }
    XCTAssertEqual(state?["pushErrorCode"] as? String, "push_registration_failed")
    bridge.apnsRegistered(Data([1, 2, 3]))
    bridge.handle(initialize) { state = $0 as? [String: Any] }
    XCTAssertEqual(state?["pushErrorCode"] as? String, "")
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

  func testLateOutgoingEventsCannotClaimOrEndNextDialOnSameNumber() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]))
    let old = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: false)
    bridge.current = old
    bridge.handle(FlutterMethodCall(methodName: "hangup", arguments: nil)) { _ in }
    let next = VoiceCall(account: old.account, number: "+85287650000", incoming: false)
    bridge.current = next
    var event: [String: Any] = ["type": "call", "account": old.account, "direction": "outgoing", "request_id": old.requestID, "call_id": "old-provider-id", "state": "dialing"]
    bridge.event(event)
    XCTAssertTrue(bridge.current === next)
    XCTAssertEqual(next.id, "")
    event["state"] = "ended"
    bridge.event(event)
    XCTAssertTrue(bridge.current === next)
    event["state"] = "dialing"; event["request_id"] = next.requestID; event["call_id"] = "new-provider-id"
    bridge.event(event)
    XCTAssertEqual(next.id, "new-provider-id")
    event["state"] = "ended"
    bridge.event(event)
    XCTAssertNil(bridge.current)
  }

  func testOutgoingFailureWithUnassignedIDMatchesOnlyItsRequest() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]))
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: false)
    bridge.current = call
    var event: [String: Any] = ["type": "call", "account": call.account, "direction": "outgoing", "request_id": "old-request", "call_id": "0", "state": "dial_rejected"]
    bridge.event(event)
    XCTAssertTrue(bridge.current === call)
    XCTAssertEqual(call.id, "")
    event["request_id"] = call.requestID
    bridge.event(event)
    XCTAssertNil(bridge.current)
    XCTAssertEqual(call.id, "", "The monitor's unassigned ID is not a provider call ID")
  }

  func testDisconnectedBackendCallEndsAfterGracePeriod() {
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "accounts": ["+85212345678"]])
    let bridge = VoiceBridge(backend: backend, backendDisconnectGrace: 0.02)
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "disconnected-call"; call.state = "connected"
    bridge.current = call
    backend.onStatus?()
    XCTAssertTrue(bridge.current === call, "A brief disconnect must allow recovery")
    let ended = expectation(for: NSPredicate { _, _ in bridge.current == nil }, evaluatedWith: nil)
    // Predicate expectations poll periodically; allow more than one interval.
    wait(for: [ended], timeout: 3)
    XCTAssertEqual(call.state, "ended")
  }

  func testRecoveredSnapshotCancelsDisconnectedCallDeadline() {
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "accounts": ["+85212345678"]])
    let bridge = VoiceBridge(backend: backend, backendDisconnectGrace: 0.02)
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "recovered-call"; call.state = "connected"
    bridge.current = call
    backend.onStatus?()
    // A repeated ringing snapshot must confirm identity without rewinding the
    // accepted call or starting real microphone hardware in this regression.
    bridge.event(["type": "snapshot", "accounts": [], "calls": [["account": call.account, "call_id": call.id, "state": "ringing"]]])
    let deadlinePassed = expectation(description: "Previous disconnect deadline elapsed")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { deadlinePassed.fulfill() }
    wait(for: [deadlinePassed], timeout: 1)
    XCTAssertTrue(bridge.current === call)
    XCTAssertEqual(call.state, "connected")
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
  }

  func testDisconnectDeadlineCannotEndReplacementCall() {
    let backend = JochenClient(configuration: ["url": "https://original.test", "token": "token", "accounts": ["+85212345678"]])
    let bridge = VoiceBridge(backend: backend, backendDisconnectGrace: 0.02)
    let old = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    old.id = "old-disconnected-call"; old.state = "connected"
    bridge.current = old
    backend.onStatus?()
    bridge.event(["type": "call", "account": old.account, "call_id": old.id, "state": "ended"])
    let next = VoiceCall(account: old.account, number: "+85287650000", incoming: true)
    next.id = "replacement-call"
    bridge.current = next
    let deadlinePassed = expectation(description: "Old call deadline elapsed")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { deadlinePassed.fulfill() }
    wait(for: [deadlinePassed], timeout: 1)
    XCTAssertTrue(bridge.current === next)
    bridge.event(["type": "call", "account": next.account, "call_id": next.id, "state": "ended"])
  }

  func testForegroundCallUsesCallKitAndLateVoipPushKeepsSamePresentation() throws {
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: AudioSpy(), provider: provider, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "initialize", arguments: nil)) { _ in }
    let event: [String: Any] = ["type": "call", "account": "+85212345678", "call_id": "foreground-call", "call_uuid": UUID().uuidString, "state": "ringing"]
    bridge.event(event)
    let call = try XCTUnwrap(bridge.current)
    XCTAssertEqual(provider.reports.map { $0.uuid }, [call.uuid])
    XCTAssertTrue(call.systemIncomingPresentation, "Keep the existing system ringtone without also showing Flutter")
    let reported = expectation(description: "Late PushKit report completed")
    bridge.incomingVoipPush(event) { reported.fulfill() }
    XCTAssertTrue(bridge.current === call)
    XCTAssertEqual(provider.reports.map { $0.uuid }, [call.uuid, call.uuid])
    XCTAssertTrue(call.systemIncomingPresentation, "Reserve presentation before the asynchronous report finishes")
    bridge.event(event)
    XCTAssertEqual(provider.reports.count, 2, "The matching WebSocket event must not report another incoming call")
    provider.reports[0].completion(nil)
    provider.reports[1].completion(NSError(domain: CXErrorDomainIncomingCall, code: CXErrorCodeIncomingCallError.callUUIDAlreadyExists.rawValue))
    wait(for: [reported], timeout: 1)
    XCTAssertTrue(call.systemReported)
    XCTAssertTrue(call.systemIncomingPresentation)
  }

  func testBackgroundCallKeepsSystemPresentationAfterReturningToApp() throws {
    var state: UIApplication.State = .background
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: AudioSpy(), provider: provider, applicationState: { state })
    bridge.handle(FlutterMethodCall(methodName: "initialize", arguments: nil)) { _ in }
    let event: [String: Any] = ["type": "call", "account": "+85212345678", "call_id": "background-call", "call_uuid": UUID().uuidString, "state": "ringing"]
    let reported = expectation(description: "Background PushKit report completed")
    bridge.incomingVoipPush(event) { reported.fulfill() }
    let call = try XCTUnwrap(bridge.current)
    XCTAssertTrue(call.systemIncomingPresentation)
    state = .active
    bridge.event(event)
    XCTAssertTrue(bridge.current === call)
    XCTAssertTrue(call.systemIncomingPresentation)
    XCTAssertEqual(provider.reports.count, 1)
    provider.reports[0].completion(nil)
    wait(for: [reported], timeout: 1)
    XCTAssertTrue(call.systemIncomingPresentation)
  }

  func testFailedSystemReportRestoresAppPresentationAfterAllReportsFinish() throws {
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: AudioSpy(), provider: provider, applicationState: { .active })
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    bridge.current = call
    let first = expectation(description: "First duplicate report failed")
    let second = expectation(description: "Second duplicate report failed")
    bridge.reportIncoming(call) { first.fulfill() }
    bridge.reportIncoming(call) { second.fulfill() }
    provider.reports[0].completion(NSError(domain: "test", code: 1))
    wait(for: [first], timeout: 1)
    XCTAssertTrue(call.systemIncomingPresentation, "A pending duplicate may still succeed")
    provider.reports[1].completion(NSError(domain: "test", code: 1))
    wait(for: [second], timeout: 1)
    XCTAssertFalse(call.systemIncomingPresentation)
    XCTAssertFalse(call.systemReported)
    XCTAssertTrue(bridge.current === call)
    XCTAssertEqual(call.state, "incoming", "A failed system report must leave the invitation answerable")
  }

  func testVoipPushAfterAppAnsweredAdvancesCallKitWithoutAnsweringProviderAgain() throws {
    let provider = IncomingProviderSpy()
    let controller = CallControllerSpy()
    let audio = AudioSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio, provider: provider, calls: controller, applicationState: { .active })
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "already-answered"; call.state = "connected"; bridge.current = call
    let reported = expectation(description: "Already-answered call reported")
    bridge.incomingVoipPush(["call_id": call.id, "account": call.account, "call_uuid": call.uuid.uuidString]) { reported.fulfill() }
    provider.reports[0].completion(nil)
    wait(for: [reported], timeout: 1)
    let action = try XCTUnwrap(controller.transactions.first?.actions.first as? CXAnswerCallAction)
    XCTAssertEqual(action.callUUID, call.uuid)
    let answered = AnswerActionSpy(call: call.uuid)
    bridge.provider(provider, perform: answered)
    XCTAssertTrue(answered.fulfilled)
    XCTAssertEqual(call.state, "connected", "Do not rewind or answer the provider call twice")
    XCTAssertEqual(audio.preparations, 1)
    XCTAssertTrue(bridge.current === call)
  }

  func testLeavingForegroundRetriesFailedSystemPresentationOnce() throws {
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: AudioSpy(), provider: provider, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "initialize", arguments: nil)) { _ in }
    bridge.event(["type": "call", "account": "+85212345678", "call_id": "leave-foreground", "state": "ringing"])
    let call = try XCTUnwrap(bridge.current)
    XCTAssertEqual(provider.reports.count, 1)
    provider.reports[0].completion(NSError(domain: "test", code: 1))
    let failed = expectation(description: "Initial system report failed")
    DispatchQueue.main.async { failed.fulfill() }
    wait(for: [failed], timeout: 1)
    XCTAssertFalse(call.systemIncomingPresentation)
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertEqual(provider.reports.map { $0.uuid }, [call.uuid, call.uuid])
    XCTAssertTrue(call.systemIncomingPresentation)
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertEqual(provider.reports.count, 2)
  }

  func testCallKitDisabledLeavesIncomingCallInApp() throws {
    let bridge = VoiceBridge(backend: JochenClient(configuration: ["callkitEnabled": false]), audio: AudioSpy(), applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "initialize", arguments: nil)) { _ in }
    bridge.event(["type": "call", "account": "+85212345678", "call_id": "app-only-call", "state": "ringing"])
    let call = try XCTUnwrap(bridge.current)
    XCTAssertFalse(call.systemIncomingPresentation)
    XCTAssertEqual(call.state, "incoming")
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertFalse(call.systemIncomingPresentation)
    XCTAssertTrue(bridge.current === call)
  }

  func testRepeatedIncomingEventKeepsCallIdentityAndAnsweredState() {
    let bridge = VoiceBridge()
    let event: [String: Any] = ["type": "call", "account": "+85212345678", "call_id": "incoming-1", "call_uuid": UUID().uuidString, "state": "ringing"]
    bridge.event(event)
    let first = bridge.current
    XCTAssertNotNil(first)
    first?.state = "connecting"
    bridge.event(event)
    XCTAssertTrue(bridge.current === first)
    XCTAssertEqual(bridge.current?.state, "connecting")
  }

  func testLateIncomingEventDoesNotRecreateEndedCall() {
    let bridge = VoiceBridge()
    var event: [String: Any] = ["type": "call", "account": "+85212345678", "call_id": "incoming-2", "call_uuid": UUID().uuidString, "state": "ringing"]
    bridge.event(event)
    XCTAssertNotNil(bridge.current)
    event["state"] = "ended"
    bridge.event(event)
    XCTAssertNil(bridge.current)
    event["state"] = "ringing"
    bridge.event(event)
    XCTAssertNil(bridge.current)
  }

  func testEndEventBeforeRingingStillPreventsLateIncomingCall() {
    let bridge = VoiceBridge()
    var event: [String: Any] = ["type": "call", "account": "+85212345678", "call_id": "incoming-3", "call_uuid": UUID().uuidString, "state": "ended"]
    bridge.event(event)
    event["state"] = "ringing"
    bridge.event(event)
    XCTAssertNil(bridge.current)
  }

  func testRepeatedAPNsMessageIsPresentedOnce() {
    let bridge = VoiceBridge()
    let message: [String: Any] = ["type": "sms", "event_id": "notification-1"]
    XCTAssertTrue(bridge.shouldPresentNotification(message))
    XCTAssertFalse(bridge.shouldPresentNotification(message))
  }

  func testReceivedWebSocketMessageWithoutFlutterPresentationKeepsAPNsFallback() {
    let bridge = VoiceBridge()
    let message: [String: Any] = ["type": "sms", "event_id": "unpresented-message", "account": "+85212345678", "sender": "+85287654321", "text": "Hello", "delivery_id": "delivery-1"]
    bridge.event(message)
    bridge.event(message)
    XCTAssertTrue(bridge.shouldPresentNotification(message), "Receiving even duplicate WS messages must not count as displaying them")
    XCTAssertFalse(bridge.shouldPresentNotification(message))
  }

  func testFlutterPresentationClaimSuppressesLaterAPNsOnlyWhileActive() {
    let bridge = VoiceBridge()
    let message: [String: Any] = ["type": "sms", "event_id": "claimed-message", "sender": "+85287654321", "text": "Hello"]
    bridge.event(message)
    var claimed: Bool?
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["messageId": "claimed-message"])) { claimed = $0 as? Bool }
    let active = UIApplication.shared.applicationState == .active
    XCTAssertEqual(claimed, active)
    XCTAssertEqual(bridge.shouldPresentNotification(message), !active)
  }

  func testAPNsPresentationPreventsFlutterFromClaimingSameMessage() {
    let bridge = VoiceBridge()
    XCTAssertTrue(bridge.shouldPresentNotification(["type": "sms", "event_id": "apns-first-message"]))
    var claimed: Bool?
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["messageId": "apns-first-message"])) { claimed = $0 as? Bool }
    XCTAssertEqual(claimed, false)
  }

  func testOpeningNotificationDoesNotPresentItAgain() {
    let bridge = VoiceBridge()
    let message: [String: Any] = ["type": "sms", "event_id": "notification-2"]
    bridge.notificationOpened(message)
    XCTAssertFalse(bridge.shouldPresentNotification(message))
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

private final class BackendHTTPFixture {
  private var statuses: [Int]
  private let body: String
  private var count = 0
  private let lock = NSLock()
  init(statuses: [Int], body: String) { self.statuses = statuses; self.body = body }
  var requestCount: Int {
    lock.lock(); defer { lock.unlock() }
    return count
  }
  func nextResponse() -> (status: Int, body: String) {
    lock.lock(); defer { lock.unlock() }
    count += 1
    return (statuses.isEmpty ? 401 : statuses.removeFirst(), body)
  }
}

private final class CallControllerSpy: CXCallController {
  var transactions: [CXTransaction] = []
  override func request(_ transaction: CXTransaction, completion: @escaping (Error?) -> Void) {
    transactions.append(transaction); completion(nil)
  }
}

private final class AnswerActionSpy: CXAnswerCallAction {
  var fulfilled = false
  override func fulfill() { fulfilled = true }
}

private final class IncomingProviderSpy: CXProvider {
  struct Report {
    let uuid: UUID
    let completion: (Error?) -> Void
  }
  var reports: [Report] = []
  init() { super.init(configuration: CXProviderConfiguration(localizedName: "Test")) }
  override func reportNewIncomingCall(with UUID: UUID, update: CXCallUpdate, completion: ((Error?) -> Void)? = nil) {
    reports.append(Report(uuid: UUID, completion: completion ?? { _ in }))
  }
}

private final class DTMFActionSpy: CXPlayDTMFCallAction {
  var fulfilled = false
  override func fulfill() { fulfilled = true }
}

private final class AudioSpy: VoiceAudio {
  var speakerOutput = false
  var speakerRequests: [Bool] = []
  var starts: [Bool] = []
  var preparations = 0
  var tones: [(String, Bool)] = []
  override var isSpeaker: Bool { speakerOutput }
  override func prepareSession() throws { preparations += 1 }
  override func start(activate: Bool) { starts.append(activate) }
  override func stop(deactivate: Bool) {}
  override func setSpeaker(_ value: Bool) throws { speakerRequests.append(value) }
  override func playDialTone(_ digit: String, inCall: Bool) { tones.append((digit, inCall)) }
}

private final class BackendURLProtocol: URLProtocol {
  static let fixtureHeader = "X-Rindt-Test-Fixture"
  private static var fixtures: [String: BackendHTTPFixture] = [:]
  private static let lock = NSLock()
  static func register(_ fixture: BackendHTTPFixture, id: String) {
    lock.lock(); defer { lock.unlock() }
    fixtures[id] = fixture
  }
  private static func fixture(for request: URLRequest) -> BackendHTTPFixture? {
    lock.lock(); defer { lock.unlock() }
    return fixtures[request.value(forHTTPHeaderField: fixtureHeader) ?? ""]
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    // Each session owns its response sequence: a cancelled request can still
    // arrive after the next test starts, but cannot consume that test's reply.
    guard let fixture = Self.fixture(for: request) else {
      client?.urlProtocol(self, didFailWithError: NSError(domain: "BackendURLProtocol", code: 1))
      return
    }
    let reply = fixture.nextResponse()
    let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
