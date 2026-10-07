import Flutter
import AVFoundation
import CallKit
import QuickLook
import UIKit
import UserNotifications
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

  func testOfflineTakeoverEligibilitySurvivesRetryButNotAuthenticationRejection() {
    let stub = stubSession(statuses: [NSURLErrorNotConnectedToInternet, 401])
    let client = JochenClient(configuration: ["url": "https://offline.test", "token": "fixture", "deviceId": "fixture-device"], session: stub.session)
    let offline = expectation(description: "Network failure is confirmed")
    client.onStatus = { if client.connectionState == "failed" { offline.fulfill() } }
    client.connect(); wait(for: [offline], timeout: 2)
    XCTAssertTrue(client.canTakeOverOffline)
    let rejected = expectation(description: "Authentication rejection overrides old network evidence")
    client.onStatus = { if client.errorCode == "unauthorized" { rejected.fulfill() } }
    client.connect()
    XCTAssertEqual(client.connectionState, "connecting")
    XCTAssertTrue(client.canTakeOverOffline, "Retrying must not erase a confirmed offline server")
    wait(for: [rejected], timeout: 2)
    XCTAssertFalse(client.canTakeOverOffline)
    client.onStatus = nil; client.disconnect(); stub.session.invalidateAndCancel()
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

  func testDialFromServerOwnedAccountRequiresLocalTakeover() {
    let backend = OwnershipBackendSpy(), audio = AudioSpy()
    let bridge = VoiceBridge(backend: backend, audio: audio)
    bridge.event(["type": "ready", "account": ownershipAccount])
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: ["e164": ownershipAccount])) { _ in }
    var response: Any?
    bridge.handle(FlutterMethodCall(methodName: "dial", arguments: ["number": "+85287654321"])) { response = $0 }
    XCTAssertEqual((response as? FlutterError)?.code, "local_connection_required")
    XCTAssertTrue(backend.sent.isEmpty); XCTAssertTrue(audio.starts.isEmpty)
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

  func testEarlySpeakerRequestWaitsForCallKitThenCompletesOnActualRouteChange() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    call.systemReported = true; call.dialSent = true; call.state = "dialing"; bridge.current = call
    let provider = IncomingProviderSpy()
    defer { provider.invalidate() }
    var response: Bool?
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": true])) { response = $0 as? Bool }
    XCTAssertTrue(audio.speakerRequests.isEmpty, "Do not override a session before CallKit activates it")
    XCTAssertNil(response)
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    drainMainQueue()
    XCTAssertEqual(audio.speakerRequests, [true])
    XCTAssertNil(response, "Wait for the requested output instead of returning the stale receiver route")
    XCTAssertEqual(bridge.current?.speaker, false)
    audio.speakerOutput = true
    NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
    XCTAssertEqual(response, true)
    XCTAssertEqual(bridge.current?.speaker, true)
    XCTAssertTrue(bridge.current === call)
  }

  func testSpeakerRequestsAreSerializedAndRouteFailureDoesNotEndCall() {
    let audio = AudioSpy(), backend = MediaBackendSpy()
    let bridge = VoiceBridge(backend: backend, audio: audio)
    let call = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    call.id = "speaker-errors"; call.state = "connected"; bridge.current = call
    var first: Any?, duplicate: Any?, failure: Any?
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": true])) { first = $0 }
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": false])) { duplicate = $0 }
    drainMainQueue()
    XCTAssertNil(first); XCTAssertEqual((duplicate as? FlutterError)?.code, "speaker_pending")
    XCTAssertEqual(audio.speakerRequests, [true])
    audio.speakerOutput = true
    NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
    XCTAssertEqual(first as? Bool, true)
    audio.speakerError = NSError(domain: "AudioFixture", code: -1)
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": false])) { failure = $0 }
    drainMainQueue()
    XCTAssertEqual((failure as? FlutterError)?.code, "speaker_failed")
    XCTAssertTrue(bridge.current === call); XCTAssertEqual(call.state, "connected")
    XCTAssertTrue(call.speaker); XCTAssertTrue(backend.sent.isEmpty)
  }

  func testSpeakerRequestWithoutRouteNotificationFallsBackToActualOutput() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(audio: audio)
    let call = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    call.state = "connected"; bridge.current = call
    let finished = expectation(description: "Speaker fallback reads current hardware output")
    bridge.handle(FlutterMethodCall(methodName: "setSpeaker", arguments: ["speaker": true])) { value in
      XCTAssertEqual(value as? Bool, true); finished.fulfill()
    }
    drainMainQueue()
    XCTAssertFalse(call.speaker)
    // The route changed successfully, but the system notification was absent.
    audio.speakerOutput = true
    wait(for: [finished], timeout: 2)
    XCTAssertTrue(call.speaker); XCTAssertTrue(bridge.current === call)
  }

  func testProximityMonitoringRequiresAuthorizedReceiverRoute() {
    let audio = AudioSpy()
    var proximity: [Bool] = []
    let bridge = VoiceBridge(proximityMonitoring: { proximity.append($0) }, audio: audio)
    let call = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    call.id = "proximity"; call.state = "connected"; call.systemReported = true; bridge.current = call
    let provider = IncomingProviderSpy()
    defer { provider.invalidate() }
    func route(speaker: Bool, receiver: Bool) {
      audio.speakerOutput = speaker; audio.receiverOutput = receiver
      NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
    }
    route(speaker: false, receiver: true)
    XCTAssertEqual(proximity.last, false)
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    XCTAssertEqual(proximity.last, true)
    route(speaker: true, receiver: false)
    XCTAssertEqual(proximity.last, false, "Speakerphone must leave the display available")
    route(speaker: false, receiver: false)
    XCTAssertEqual(proximity.last, false, "A wired or Bluetooth headset does not use proximity")
    route(speaker: false, receiver: true)
    XCTAssertEqual(proximity.last, true)
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
    route(speaker: false, receiver: true)
    XCTAssertEqual(proximity.last, false)
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    XCTAssertEqual(proximity.last, true)
    bridge.provider(provider, didDeactivate: AVAudioSession.sharedInstance())
    XCTAssertEqual(proximity.last, false)
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
    XCTAssertEqual(proximity.last, false)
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
    call.dialSent = true
    resume()
    XCTAssertEqual(audio.starts, [false, true], "Direct calls still resume their own session")
    XCTAssertEqual(audio.preparations, 0)
  }

  func testAudioConfigurationRecoveryRequiresActiveCallKitAndIgnoresLateEvents() throws {
    let suite = "rindt-audio-recovery-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let audio = AudioSpy()
    let bridge = VoiceBridge(diagnosticDefaults: defaults, backend: JochenClient(configuration: [:]), audio: audio)
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: true)
    call.id = "recovery-call"; call.state = "connected"; call.systemReported = true
    bridge.current = call
    let provider = IncomingProviderSpy()
    defer { provider.invalidate() }
    XCTAssertFalse(bridge.diagnosticsEnabled)
    audio.onConfigurationChange?(10)
    drainMainQueue()
    XCTAssertTrue(audio.recoveries.isEmpty)
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    audio.onConfigurationChange?(11)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [11], "Recovery must work even with diagnostics disabled")
    XCTAssertEqual(audio.starts, [false])
    bridge.provider(provider, didDeactivate: AVAudioSession.sharedInstance())
    audio.onConfigurationChange?(12)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [11])
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    audio.onConfigurationChange?(13)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [11, 13])
    // The main-queue callback was posted before hangup, but arrives afterward.
    audio.onConfigurationChange?(14)
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
    drainMainQueue()
    XCTAssertNil(bridge.current)
    XCTAssertEqual(audio.recoveries, [11, 13])
    XCTAssertEqual(audio.preparations, 0)
    XCTAssertTrue(audio.speakerRequests.isEmpty)
  }

  func testConnectedEventDuringPendingSystemReportCannotStartFallbackSession() {
    let audio = AudioSpy(), provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio, provider: provider, calls: CallControllerSpy())
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: true)
    call.id = "pending-report"; bridge.current = call
    bridge.reportIncoming(call) {}
    XCTAssertEqual(call.pendingSystemReports, 1)
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "connected"])
    audio.onConfigurationChange?(20)
    drainMainQueue()
    XCTAssertTrue(audio.starts.isEmpty)
    XCTAssertTrue(audio.recoveries.isEmpty)
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance())
    XCTAssertTrue(audio.starts.isEmpty, "Wait for the matching system report rather than activating an app session")
    provider.reports[0].completion(nil)
    drainMainQueue()
    XCTAssertTrue(call.systemReported)
    XCTAssertEqual(audio.starts, [false], "A report completing after activation must catch up without setActive(true)")
    audio.onConfigurationChange?(21)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [21])
    provider.invalidate()
  }

  func testAudioRecoveryForFallbackRequiresDialSentOrAnsweredIncomingCall() {
    let audio = AudioSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio)
    let outgoing = VoiceCall(account: "test", number: "+85212345678", incoming: false)
    outgoing.id = "outgoing-recovery"; bridge.current = outgoing
    audio.onConfigurationChange?(30)
    drainMainQueue()
    XCTAssertTrue(audio.recoveries.isEmpty, "An outgoing CallKit transaction has not dialled yet")
    outgoing.dialSent = true
    for state in ["dialing", "ringing", "connecting", "connected"] {
      outgoing.state = state
      audio.onConfigurationChange?(31)
      drainMainQueue()
    }
    XCTAssertEqual(audio.recoveries, [31, 31, 31, 31])
    let incoming = VoiceCall(account: "test", number: "+85212345678", incoming: true)
    bridge.current = incoming
    audio.onConfigurationChange?(32)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries.count, 4, "An unanswered in-app invitation cannot start audio")
    incoming.state = "connecting"
    audio.onConfigurationChange?(33)
    drainMainQueue()
    incoming.state = "connected"
    audio.onConfigurationChange?(34)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [31, 31, 31, 31, 33, 34])
    XCTAssertTrue(audio.starts.isEmpty, "Recovery must use its generation API, not activate a new session")
  }

  func testFailedIncomingSystemReportStartsFallbackOnlyAfterReportCompletes() {
    let audio = AudioSpy(), provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio, provider: provider, calls: CallControllerSpy())
    let call = VoiceCall(account: "test", number: "+85212345678", incoming: true)
    call.id = "failed-report"; call.state = "connected"; bridge.current = call
    bridge.reportIncoming(call) {}
    audio.onConfigurationChange?(40)
    drainMainQueue()
    XCTAssertTrue(audio.starts.isEmpty)
    XCTAssertTrue(audio.recoveries.isEmpty)
    provider.reports[0].completion(NSError(domain: "test", code: 1))
    drainMainQueue()
    XCTAssertEqual(call.pendingSystemReports, 0)
    XCTAssertFalse(call.systemReported)
    XCTAssertEqual(audio.starts, [true])
    audio.onConfigurationChange?(41)
    drainMainQueue()
    XCTAssertEqual(audio.recoveries, [41])
    provider.invalidate()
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

  func testAuthenticationExpiryCannotBeClearedByReadyOrOrdinaryAuthValid() {
    let backend = OwnershipBackendSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy())
    let account = ownershipAccount
    bridge.event(["type": "auth", "account": account, "state": "expired", "error_code": "authentication_expired"])
    for event: [String: Any] in [["type": "ready", "account": account, "auth_expired": false], ["type": "auth", "account": account, "state": "valid"], ["type": "status", "account": account, "state": "reconnecting"]] { bridge.event(event) }
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: ["e164": account])) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "authentication_expired")
    XCTAssertEqual(backend.loginBlocks[account]?["reason"], "authentication_expired")
  }

  func testSnapshotAuthenticationStateDoesNotEndAnOngoingCall() {
    let backend = OwnershipBackendSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy())
    let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: true)
    call.id = "auth-expired-live-call"; call.state = "connected"; bridge.current = call
    bridge.event(["type": "snapshot", "accounts": [["account": call.account, "state": "online", "auth_expired": true, "error_code": ""]], "calls": [["account": call.account, "call_id": call.id, "state": "ringing"]]])
    XCTAssertTrue(bridge.current === call); XCTAssertEqual(call.state, "connected")
    XCTAssertEqual(backend.loginBlocks[call.account]?["reason"], "authentication_expired")
    bridge.event(["type": "auth", "account": call.account, "state": "valid"])
    XCTAssertNotNil(backend.loginBlocks[call.account])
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

  private func mediaOffer(for call: VoiceCall, revision: Int = 1, state: String = "offer") -> [String: Any] {
    ["type": "call_media", "account": call.account, "call_id": call.id,
     "request_id": call.requestID, "media_revision": revision, "state": state,
     "media_fields": ["endpoint": "endpoint.test:123", "content": "content.test:123"], "codec_payload_type": 8]
  }

  private func drainMainQueue() {
    let drained = expectation(description: "Queued audio delivered")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 1)
  }

  private let ownershipAccount = "+85212345678"
  private var ownershipArgs: [String: Any] {
    ["e164": ownershipAccount, "accountKey": "fixture", "password": "fixture-token", "sipPwd": "fixture-sip",
     "rootDer": Data("fixture-ca".utf8).base64EncodedString(), "purpose": "outgoing"]
  }

  func testIncomingCallKitAnswerAlwaysRequestsServerRelay() {
    for state in [UIApplication.State.active, .background] {
      let backend = OwnershipBackendSpy(), audio = AudioSpy(), media = DirectMediaSpy()
      let bridge = VoiceBridge(backend: backend, audio: audio, directMedia: media, applicationState: { state })
      let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: true)
      call.id = "relay-1"; bridge.current = call
      // Invoke the provider's accepted state directly; permission is separately
      // covered by the existing system answer action tests.
      bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "connected", "media_mode": "direct_mobile"])
      XCTAssertEqual(call.mediaRoute, .relay)
      bridge.event(mediaOffer(for: call))
      XCTAssertTrue(media.starts.isEmpty, "A server offer must never start phone-only media now")
      let pcm = Data([1, 2]); audio.onPCM?(pcm, call.uuid); drainMainQueue()
      XCTAssertEqual(backend.sent.last?["type"] as? String, "call_audio")
      XCTAssertFalse(backend.sent.contains { $0["media_mode"] as? String == "direct_mobile" })
    }
  }

  func testTakeoverWaitsForServerAcknowledgementAndActualLocalReady() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    var results: [Any?] = []
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { results.append($0) }
    XCTAssertEqual(backend.acquisitions.count, 1); XCTAssertTrue(runtime.starts.isEmpty); XCTAssertTrue(results.isEmpty)
    backend.onEvent?(["type": "ready", "account": ownershipAccount])
    XCTAssertTrue(results.isEmpty, "Server readiness cannot complete phone login")
    backend.completeAcquire()
    XCTAssertEqual(runtime.starts.count, 1); XCTAssertTrue(results.isEmpty)
    bridge.poll()
    XCTAssertEqual(results.count, 1); XCTAssertEqual((results[0] as? [String: Any])?["loggedIn"] as? Bool, true)
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { results.append($0) }
    XCTAssertEqual(runtime.starts.count, 1, "Another dial must reuse the already local account")
    XCTAssertEqual(backend.acquisitions.count, 1)
  }

  func testRejectedTakeoverNeverStartsProviderLoginOrKeepsOwnership() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { error = $0 as? FlutterError }
    backend.completeAcquire(error: NSError(domain: "Jochen", code: 1, userInfo: ["errorCode": "account_busy"]))
    XCTAssertEqual(error?.code, "account_busy"); XCTAssertTrue(runtime.starts.isEmpty); XCTAssertTrue(backend.saved.isEmpty)
    XCTAssertTrue(backend.releases.isEmpty)
  }

  func testExplicitTakeoverFallsBackLocallyWhenFirstAcquireTimesOut() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    var ready = false
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { ready = ($0 as? [String: Any])?["loggedIn"] as? Bool == true }
    let sessionID = backend.saved[ownershipAccount]?["session_id"] as? String
    backend.completeAcquire(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
    XCTAssertEqual(runtime.starts.count, 1); XCTAssertFalse(ready)
    XCTAssertEqual(backend.saved[ownershipAccount]?["session_id"] as? String, sessionID)
    XCTAssertEqual(backend.saved[ownershipAccount]?["needsAcquire"] as? Bool, true)
    bridge.poll(); XCTAssertTrue(ready)
    XCTAssertTrue(backend.releases.isEmpty)
  }

  func testExplicitServerAndSecurityErrorsNeverBypassHandoffAcknowledgement() {
    for code in ["account_busy", "handoff_pending", "monitor_unavailable", "unauthorized", "unsupported_server", "tls_error", "invalid_configuration"] {
      let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
      let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
      var result: FlutterError?
      bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { result = $0 as? FlutterError }
      backend.completeAcquire(error: NSError(domain: "Jochen", code: 1, userInfo: ["errorCode": code]))
      XCTAssertEqual(result?.code, code); XCTAssertTrue(runtime.starts.isEmpty, code)
      if ["tls_error", "invalid_configuration"].contains(code) {
        XCTAssertTrue(backend.saved.isEmpty, "An unsent request must not block correcting server settings")
      }
    }
    XCTAssertFalse(JochenClient.isNetworkUnavailable(NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)))
    XCTAssertFalse(JochenClient.isNetworkUnavailable(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
  }

  func testServerEventsAndDisconnectCannotReplaceAnActiveLocalCall() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, backendDisconnectGrace: 0.01, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: false)
    call.id = "local-1"; call.state = "connected"; bridge.current = call
    backend.onEvent?(["type": "snapshot", "accounts": [["account": ownershipAccount, "state": "paused"]], "calls": []])
    backend.onEvent?(["type": "call", "account": ownershipAccount, "call_id": call.id, "request_id": call.requestID, "direction": "outgoing", "state": "ended"])
    backend.reachable = false; backend.onStatus?()
    let waited = expectation(description: "Disconnect grace passes")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { waited.fulfill() }
    wait(for: [waited], timeout: 1)
    XCTAssertTrue(bridge.current === call); XCTAssertEqual(call.state, "connected"); XCTAssertTrue(runtime.stopped.isEmpty)
  }

  func testLocalHangupClosesTransportBeforeReturningServerOwnership() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(outgoingReadyDuration: 0.02, backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: false)
    call.id = "local-end"; call.state = "connected"; bridge.current = call
    let released = expectation(description: "Ownership returned after stop")
    backend.onRelease = { XCTAssertEqual(runtime.stopped, [1]); released.fulfill() }
    bridge.handle(FlutterMethodCall(methodName: "hangup", arguments: nil)) { _ in }
    XCTAssertEqual(runtime.commands.last?["type"] as? String, "hangup_call")
    wait(for: [released], timeout: 2)
    XCTAssertNil(bridge.current); XCTAssertTrue(backend.saved.isEmpty)
  }

  func testIdleForegroundOwnershipReturnsOnBackgroundButActiveCallDoesNot() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    var state = UIApplication.State.active
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { state })
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: false)
    call.state = "connected"; bridge.current = call
    state = .background
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertTrue(runtime.stopped.isEmpty); XCTAssertTrue(backend.releases.isEmpty)
    bridge.current = nil
    let released = expectation(description: "Idle account returned")
    backend.onRelease = { released.fulfill() }
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    wait(for: [released], timeout: 2)
    XCTAssertEqual(runtime.stopped, [1])
  }

  func testOfflineTakeoverReturnsWithoutReacquiringAndAllowsAnotherOfflineCall() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    backend.reachable = false; backend.failRelease = true
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    backend.onStatus?(); XCTAssertTrue(runtime.starts.isEmpty)
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    bridge.poll(); XCTAssertEqual(runtime.starts.count, 1); XCTAssertTrue(backend.acquisitions.isEmpty)
    let oldSession = backend.saved[ownershipAccount]?["session_id"] as? String
    let released = expectation(description: "Offline return attempted after stop")
    backend.onRelease = { XCTAssertEqual(runtime.stopped, [1]); released.fulfill() }
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { _ in }
    wait(for: [released], timeout: 2)
    XCTAssertTrue(backend.acquisitions.isEmpty, "Returning must not suspend an already restored server call")
    XCTAssertEqual(backend.saved[ownershipAccount]?["phase"] as? String, "releasing")
    var secondReady = false
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { secondReady = ($0 as? [String: Any])?["loggedIn"] as? Bool == true }
    bridge.poll()
    XCTAssertTrue(secondReady); XCTAssertEqual(runtime.starts.count, 2)
    XCTAssertEqual(backend.saved[ownershipAccount]?["session_id"] as? String, oldSession)
    XCTAssertTrue(backend.acquisitions.isEmpty)
  }

  private func backendState(of bridge: VoiceBridge) -> [String: Any] {
    let received = expectation(description: "Backend state refreshed")
    var state: [String: Any] = [:]
    bridge.handle(FlutterMethodCall(methodName: "getBackend", arguments: nil)) { state = $0 as? [String: Any] ?? [:]; received.fulfill() }
    wait(for: [received], timeout: 2)
    return state
  }

  func testRestoreServerOnlyLeaseAfterLocalOwnershipWasLost() throws {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime)
    let sessionID = UUID().uuidString
    backend.onEvent?(["type": "snapshot", "accounts": [["account": ownershipAccount, "state": "paused", "reception_owner": "this_device", "restore_session_id": sessionID]], "calls": []])
    let before = backendState(of: bridge)
    XCTAssertEqual(before["restorableAccounts"] as? [String], [ownershipAccount])
    let visible = String(data: try JSONSerialization.data(withJSONObject: before), encoding: .utf8) ?? ""
    XCTAssertFalse(visible.contains(sessionID), "Native ownership credentials must not be exposed to Flutter")
    var response: [String: Any] = [:]
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(backend.releases.first?.1, sessionID)
    XCTAssertEqual(response["state"] as? String, "server")
    XCTAssertTrue(runtime.starts.isEmpty); XCTAssertTrue(backend.saved.isEmpty)
  }

  func testRestoreRetryShowsPendingThenInProgressAndConfirmedReturn() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    backend.onEvent?(["type": "account_control", "account": ownershipAccount, "state": "paused", "reception_owner": "this_device", "restore_session_id": UUID().uuidString])
    backend.failRelease = true
    var response: [String: Any] = [:]
    let restore = FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])
    bridge.handle(restore) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "pending")
    XCTAssertEqual(response["restoreErrorCode"] as? String, "network_error")
    XCTAssertEqual((response["receptionRestoreErrors"] as? [String: String])?[ownershipAccount], "network_error")
    backend.failRelease = false; backend.delayRelease = true
    bridge.handle(restore) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "restoring")
    XCTAssertEqual(response["restoringAccounts"] as? [String], [ownershipAccount])
    bridge.handle(restore) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "restoring"); XCTAssertEqual(backend.releases.count, 2)
    backend.completeRelease()
    XCTAssertTrue(backend.saved.isEmpty)
    bridge.handle(restore) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "server")
    XCTAssertEqual(response["restoringAccounts"] as? [String], [])
    // A repeated restore tap during release must not cancel the next takeover.
    var ready = false
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { ready = ($0 as? [String: Any])?["loggedIn"] as? Bool == true }
    backend.completeAcquire(); bridge.poll(); XCTAssertTrue(ready)
  }

  func testRestoreRefusesAnotherDeviceAndClearsItsOldSessionHint() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime)
    backend.onEvent?(["type": "status", "account": ownershipAccount, "state": "paused", "reception_owner": "this_device", "restore_session_id": UUID().uuidString])
    backend.onEvent?(["type": "status", "account": ownershipAccount, "state": "paused", "reception_owner": "other_device"])
    var response: [String: Any] = [:]
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "pending")
    XCTAssertEqual(response["restoreErrorCode"] as? String, "session_owned")
    XCTAssertEqual(response["otherDeviceAccounts"] as? [String], [ownershipAccount])
    XCTAssertEqual(response["restorableAccounts"] as? [String], [])
    XCTAssertTrue(backend.releases.isEmpty); XCTAssertTrue(runtime.starts.isEmpty); XCTAssertTrue(backend.saved.isEmpty)
  }

  func testGetBackendDoesNotWaitForNotificationSettingsService() {
    let backend = OwnershipBackendSpy()
    var finishPermissionQuery: ((UNAuthorizationStatus) -> Void)?
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), notificationSettings: { finishPermissionQuery = $0 })
    var response: [String: Any]?
    let request = FlutterMethodCall(methodName: "getBackend", arguments: nil)
    bridge.handle(request) { response = $0 as? [String: Any] }
    XCTAssertNotNil(response, "Account state must return before the independent OS service responds")
    XCTAssertEqual(backend.registrationRefreshes, 1)
    XCTAssertNotNil(finishPermissionQuery)
    finishPermissionQuery?(.denied); drainMainQueue()
    bridge.handle(request) { response = $0 as? [String: Any] }
    XCTAssertEqual(response?["notificationAuthorization"] as? String, "denied", "Keep the actual known permission while its next refresh is pending")
  }

  func testGetBackendRefreshesAccountsWhenAlreadyConnected() {
    let backend = OwnershipBackendSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy())
    backend.refreshEvents = [["type": "status", "account": ownershipAccount, "state": "paused", "reception_owner": "unknown"]]
    let state = backendState(of: bridge)
    XCTAssertEqual(backend.registrationRefreshes, 1)
    XCTAssertEqual(state["restorableAccounts"] as? [String], [ownershipAccount])
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(backend.registrationRefreshes, 2)
    var response: [String: Any] = [:]
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { response = $0 as? [String: Any] ?? [:] }
    XCTAssertEqual(response["state"] as? String, "server")
    XCTAssertNotNil(backend.releases.first.flatMap { UUID(uuidString: $0.1) })
    XCTAssertTrue(backend.acquisitions.isEmpty, "Recovering an unknown owner only returns the account")
  }

  func testRestoreCannotChangeAnyActiveCall() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime)
    backend.onEvent?(["type": "status", "account": ownershipAccount, "state": "paused", "reception_owner": "unknown"])
    let active = VoiceCall(account: "+85287650000", number: "+85287654321", incoming: true)
    active.state = "connected"; bridge.current = active
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "call_in_progress"); XCTAssertTrue(bridge.current === active)
    XCTAssertTrue(backend.releases.isEmpty); XCTAssertTrue(runtime.stopped.isEmpty)
  }

  func testBackendStateDoesNotExposePersistedOwnershipSessionIDs() {
    let client = JochenClient(configuration: ["accountSessions": [ownershipAccount: ["session_id": UUID().uuidString, "phase": "releasing"]]])
    XCTAssertNil(client.state()["accountSessions"])
  }

  func testFailedOutgoingSystemTransactionDoesNotDisableLaterCallKit() {
    let backend = OwnershipBackendSpy(), provider = IncomingProviderSpy(), controller = CallControllerSpy()
    backend.systemCalling = true; controller.error = NSError(domain: CXErrorDomainRequestTransaction, code: 1)
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), provider: provider, calls: controller, applicationState: { .active })
    let outgoing = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: false)
    bridge.current = outgoing; bridge.startOutgoingCall(outgoing); drainMainQueue()
    XCTAssertTrue(outgoing.dialSent)
    bridge.current = nil; bridge.start()
    let incoming = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: true)
    bridge.current = incoming; bridge.reportIncoming(incoming) {}
    XCTAssertEqual(provider.reports.count, 1, "A failed outgoing transaction must not invalidate the provider")
  }

  func testLaunchRecoversPersistedOwnershipWithoutLoggingIntoProvider() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    backend.saved = [ownershipAccount: ["session_id": UUID().uuidString, "phase": "local", "needsAcquire": false]]
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.start()
    XCTAssertTrue(runtime.starts.isEmpty); XCTAssertEqual(backend.releases.count, 1); XCTAssertTrue(backend.saved.isEmpty)
  }

  func testServerRecoveryReturnsIdleForegroundReceptionButPreservesCallsAndOutgoingSetup() {
    for scenario in ["idle", "incoming", "outgoing"] {
      let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
      backend.reachable = false
      let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
      var args = ownershipArgs
      args["purpose"] = scenario == "outgoing" ? "outgoing" : "foreground"
      bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: args)) { _ in }
      bridge.poll()
      if scenario == "incoming" {
        let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: true)
        call.id = "7001"; call.state = "connected"; bridge.current = call
      }
      let returned = expectation(description: "Idle reception returned")
      returned.isInverted = scenario != "idle"
      backend.onRelease = { returned.fulfill() }
      backend.reachable = true; backend.onStatus?()
      wait(for: [returned], timeout: scenario == "idle" ? 1 : 0.05)
      if scenario == "idle" {
        XCTAssertEqual(runtime.stopped.count, 1)
        XCTAssertTrue(backend.acquisitions.isEmpty)
      } else {
        XCTAssertTrue(runtime.stopped.isEmpty)
        XCTAssertTrue(backend.releases.isEmpty)
      }
    }
  }

  func testOldServerWithoutMediaModeContinuesExistingRelayPath() {
    let backend = MediaBackendSpy(), media = DirectMediaSpy(), audio = AudioSpy()
    let bridge = VoiceBridge(backend: backend, audio: audio, directMedia: media)
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "7007"; call.mediaRoute = .awaitingDirect; bridge.current = call
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "connected"])
    XCTAssertEqual(call.mediaRoute, .relay)
    let pcm = Data([1, 2])
    audio.onPCM?(pcm, call.uuid); drainMainQueue()
    XCTAssertEqual(backend.sent.last?["type"] as? String, "call_audio")
    bridge.event(["type": "call_audio", "account": call.account, "call_id": call.id, "audio": pcm.base64EncodedString()])
    XCTAssertEqual(audio.received, [pcm])
    XCTAssertTrue(media.starts.isEmpty)
  }

  func testMediaBootstrapUsesBundledPinnedCAWithoutFlutterAccountPreparation() throws {
    let path = try DirectCallMedia().pinnedCAPath()
    let certificate = try String(contentsOfFile: path, encoding: .utf8)
    XCTAssertTrue(certificate.hasPrefix("-----BEGIN CERTIFICATE-----"))
    XCTAssertTrue(path.contains("flutter_assets"))
    XCTAssertEqual("{}".withCString { RindtStartMedia($0) }, 0)
  }

  func testOutgoingPreparationSendsBusyOnlyForNewInvitation() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": ownershipAccount])) { XCTAssertNil($0 as? FlutterError) }
    bridge.event(["type": "call", "_source": "server", "account": "+85287654321", "call_id": "other-number", "state": "ringing", "direction": "incoming"])
    XCTAssertNil(bridge.current)
    XCTAssertEqual(backend.sent.last?["type"] as? String, "device_busy")
    XCTAssertFalse(backend.sent.contains { $0["type"] as? String == "hangup_call" })
    var rejected: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": "+85287654321"])) { rejected = $0 as? FlutterError }
    XCTAssertEqual(rejected?.code, "call_in_progress")
    bridge.handle(FlutterMethodCall(methodName: "cancelPreparedCall", arguments: ["e164": ownershipAccount])) { _ in }
    bridge.event(["type": "call", "_source": "server", "account": "+85287654321", "call_id": "next-call", "state": "ringing"])
    XCTAssertEqual(bridge.current?.account, "+85287654321")
  }

  func testObservedSystemCallPreventsReservationAndReportsBusyForNewInvitation() {
    let backend = OwnershipBackendSpy()
    let bridge = VoiceBridge(backend: backend, applicationState: { .active }, externalCallBusy: { true })
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": ownershipAccount])) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "call_in_progress")
    bridge.event(["type": "call", "_source": "server", "account": ownershipAccount, "call_id": "busy", "state": "ringing"])
    XCTAssertNil(bridge.current); XCTAssertEqual(backend.sent.last?["type"] as? String, "device_busy")
  }

  func testBusyVoipPushStillReportsCallKitWithoutEndingCurrentCall() {
    let provider = IncomingProviderSpy(), backend = OwnershipBackendSpy()
    let bridge = VoiceBridge(backend: backend, provider: provider, applicationState: { .background })
    let active = VoiceCall(account: ownershipAccount, number: "+85210000000", incoming: false)
    active.id = "active"; active.state = "connected"; bridge.current = active
    let completed = expectation(description: "Busy push reported")
    bridge.incomingVoipPush(["account": "+85287654321", "call_id": "other-number", "call_uuid": UUID().uuidString]) { completed.fulfill() }
    XCTAssertTrue(bridge.current === active); XCTAssertEqual(backend.sent.last?["type"] as? String, "device_busy")
    XCTAssertEqual(provider.reports.count, 1)
    provider.reports[0].completion(nil)
    wait(for: [completed], timeout: 1)
    XCTAssertTrue(bridge.current === active)
    XCTAssertFalse(backend.sent.contains { $0["type"] as? String == "hangup_call" })
  }

  func testDisabledIncomingPreferenceDoesNotReportBusy() {
    let backend = OwnershipBackendSpy(), provider = IncomingProviderSpy()
    backend.acceptIncomingPreferences(["incoming_accounts": []])
    let bridge = VoiceBridge(backend: backend, provider: provider, applicationState: { .active })
    bridge.event(["type": "call", "_source": "server", "account": ownershipAccount, "call_id": "disabled-subscription", "state": "ringing"])
    XCTAssertTrue(backend.sent.isEmpty); XCTAssertNil(bridge.current)
    let completed = expectation(description: "Disabled stale push ended locally")
    bridge.incomingVoipPush(["account": ownershipAccount, "call_id": "disabled-subscription", "call_uuid": UUID().uuidString]) { completed.fulfill() }
    XCTAssertEqual(provider.reports.count, 1); provider.reports[0].completion(nil)
    wait(for: [completed], timeout: 1)
    XCTAssertFalse(backend.sent.contains { ["device_busy", "hangup_call"].contains($0["type"] as? String ?? "") })
    XCTAssertNil(bridge.current)
  }

  func testLocalIncomingTogglePreservesSMSAndOtherAccountRuntime() {
    let backend = JochenClient(configuration: ["callkitEnabled": false]), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    var first = ownershipArgs, second = ownershipArgs
    first["incomingEnabled"] = false
    second["e164"] = "+85287654321"; second["accountKey"] = "second"; second["incomingEnabled"] = true
    bridge.handle(FlutterMethodCall(methodName: "syncSmsAccounts", arguments: ["accounts": [first, second]])) { _ in }
    XCTAssertEqual(runtime.starts.count, 2); XCTAssertTrue(runtime.stopped.isEmpty)
    bridge.event(["type": "call", "_source": "local", "account": ownershipAccount, "call_id": "disabled", "state": "ringing"])
    XCTAssertNil(bridge.current); XCTAssertEqual(runtime.commands.last?["type"] as? String, "hangup_call")
    XCTAssertTrue(runtime.stopped.isEmpty, "Disabling reception must not stop SMS account sessions")
    bridge.event(["type": "call", "_source": "local", "account": "+85287654321", "call_id": "allowed", "state": "ringing"])
    XCTAssertEqual(bridge.current?.account, "+85287654321")
  }

  func testCancellingPendingTakeoverReturnsOnlyItsAccount() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    bridge.handle(FlutterMethodCall(methodName: "cancelPreparedCall", arguments: ["e164": ownershipAccount])) { _ in }
    backend.completeAcquire()
    XCTAssertTrue(runtime.starts.isEmpty)
    XCTAssertEqual(backend.releases.map { $0.0 }, [ownershipAccount])
  }

  func testOlderRegistrationResponseCannotUndoNewerWebSocketPreferences() {
    let stub = stubSession(statuses: [200], body: "{\"ok\":true,\"accounts\":[],\"incoming_accounts\":[\"+85212345678\"]}")
    let backend = JochenClient(configuration: ["url": "https://test.invalid", "token": "fixture", "accounts": ["+85212345678", "+85287654321"]], session: stub.session)
    let finished = expectation(description: "Old registration completed")
    backend.refreshRegistration { finished.fulfill() }
    backend.acceptIncomingPreferences(["incoming_accounts": ["+85287654321"]])
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(backend.incomingAccounts, ["+85287654321"])
  }

  func testOlderPreferenceSaveResponseCannotUndoNewerWebSocketPreferences() {
    let stub = stubSession(statuses: [200], body: "{\"ok\":true,\"incoming_accounts\":[\"+85212345678\"]}")
    let backend = JochenClient(configuration: ["url": "https://test.invalid", "token": "fixture"], session: stub.session)
    let finished = expectation(description: "Old preference save completed")
    backend.setIncomingAccounts(["+85212345678"]) { _ in finished.fulfill() }
    backend.acceptIncomingPreferences(["incoming_accounts": ["+85287654321"]])
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(backend.incomingAccounts, ["+85287654321"])
  }

  func testStableMessageKeyDeduplicatesLocalAndServerEventIDs() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), applicationState: { .active })
    var claimed: Bool?
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["account": "+85212345678", "messageId": "local-index-zero", "messageKey": "stable-message"])) { claimed = $0 as? Bool }
    XCTAssertEqual(claimed, true)
    XCTAssertFalse(bridge.shouldPresentNotification(["type": "sms", "account": "+85212345678", "event_id": "server-index-one", "message_key": "stable-message"]))
    XCTAssertTrue(bridge.shouldPresentNotification(["type": "sms", "account": "+85287654321", "event_id": "server-index-one", "message_key": "stable-message"]))
  }

  func testLegacyPresentationAndStableReplayShareAliases() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), applicationState: { .active })
    let legacy: [String: Any] = ["type": "sms", "account": "+85212345678", "event_id": "legacy-message"]
    XCTAssertTrue(bridge.shouldPresentNotification(legacy))
    bridge.event(["type": "sms", "account": "+85212345678", "event_id": "legacy-message", "message_key": "stable-message", "sender": "+85287654321", "text": "same message"])
    XCTAssertFalse(bridge.shouldPresentNotification(["type": "sms", "account": "+85212345678", "event_id": "different-index-id", "message_key": "stable-message"]))
    XCTAssertFalse(bridge.shouldPresentNotification(legacy))
  }

  func testLegacyFlutterClaimUsesStableAliasLearnedFromMessage() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), applicationState: { .active })
    bridge.event(["type": "sms", "account": "+85212345678", "event_id": "legacy-message", "message_key": "stable-message", "sender": "+85287654321", "text": "same message"])
    var claimed: Bool?
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["account": "+85212345678", "messageId": "legacy-message"])) { claimed = $0 as? Bool }
    XCTAssertEqual(claimed, true)
    XCTAssertFalse(bridge.shouldPresentNotification(["type": "sms", "account": "+85212345678", "event_id": "different-index-id", "message_key": "stable-message"]))
  }

  func testServerIdentityRefreshDoesNotErasePreparedLocalCredentials() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "takeOverAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    bridge.handle(FlutterMethodCall(methodName: "syncSmsAccounts", arguments: ["accounts": [["e164": ownershipAccount, "accountKey": ownershipAccount, "password": "", "sipPwd": "", "incomingEnabled": true]]])) { _ in }
    XCTAssertEqual(runtime.starts.count, 1); XCTAssertTrue(runtime.stopped.isEmpty)
    XCTAssertTrue(backend.releases.isEmpty)
  }

  func testSameMessageIDCanBePresentedOnceForEachAccount() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), applicationState: { .active })
    let first: [String: Any] = ["type": "sms", "account": "+85212345678", "event_id": "shared-id"]
    let second: [String: Any] = ["type": "sms", "account": "+85287654321", "event_id": "shared-id"]
    XCTAssertTrue(bridge.shouldPresentNotification(first))
    XCTAssertTrue(bridge.shouldPresentNotification(second))
    XCTAssertFalse(bridge.shouldPresentNotification(first))
    XCTAssertFalse(bridge.shouldPresentNotification(second))
    var claimed: Bool?
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["account": "+85212345678", "messageId": "shared-id"])) { claimed = $0 as? Bool }
    XCTAssertEqual(claimed, false)
    bridge.handle(FlutterMethodCall(methodName: "claimMessagePresentation", arguments: ["account": "+85312345678", "messageId": "shared-id"])) { claimed = $0 as? Bool }
    XCTAssertEqual(claimed, true)
  }

  func testFinishingTemporaryAccountDoesNotStopSavedAccounts() {
    let backend = JochenClient(configuration: ["callkitEnabled": false]), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "syncSmsAccounts", arguments: ["accounts": [ownershipArgs]])) { _ in }
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": ownershipAccount])) { _ in }
    var guest = ownershipArgs
    guest["e164"] = "temporary-user"; guest["registerGateway"] = false; guest["outgoingAccount"] = ownershipAccount
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: guest)) { _ in }
    XCTAssertEqual(runtime.starts.count, 2)
    let finished = expectation(description: "Temporary account closed")
    bridge.handle(FlutterMethodCall(methodName: "finishTemporaryAccount", arguments: ["e164": "temporary-user"])) { _ in finished.fulfill() }
    wait(for: [finished], timeout: 1)
    XCTAssertEqual(runtime.stopped, [2], "The saved account must keep receiving SMS")
    bridge.handle(FlutterMethodCall(methodName: "finishTemporaryAccount", arguments: ["e164": "temporary-user"])) { _ in }
    XCTAssertEqual(runtime.stopped, [2])
  }

  func testCallKitShowsOnlyCallerNumber() {
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), provider: provider)
    let call = VoiceCall(account: "+85212345678", number: "+8613800000000", incoming: true)
    bridge.current = call
    bridge.reportIncoming(call) {}
    XCTAssertEqual(provider.reports.first?.update.remoteHandle?.value, call.number)
    XCTAssertEqual(provider.reports.first?.update.localizedCallerName, call.number)
    XCTAssertFalse(provider.reports.first?.update.localizedCallerName?.contains(call.account) ?? true)
  }

  func testLocalIncomingPreferenceDistinguishesUnsetAndNone() {
    var persisted: [String: Any]?
    let backend = JochenClient(configuration: ["callkitEnabled": false], settingsWriter: { persisted = $0 })
    XCTAssertFalse(backend.state()["incomingAccountsConfigured"] as? Bool ?? true)
    XCTAssertTrue(backend.acceptsIncoming(ownershipAccount))
    let saved = expectation(description: "Preference saved")
    backend.setIncomingAccounts([]) { result in
      if case .failure(let error) = result { XCTFail("\(error)") }
      saved.fulfill()
    }
    wait(for: [saved], timeout: 1)
    XCTAssertEqual(persisted?["localIncomingAccounts"] as? [String], [])
    XCTAssertTrue(backend.state()["incomingAccountsConfigured"] as? Bool ?? false)
    XCTAssertFalse(backend.acceptsIncoming(ownershipAccount))
    let restored = JochenClient(configuration: persisted, settingsWriter: { _ in })
    XCTAssertTrue(restored.state()["incomingAccountsConfigured"] as? Bool ?? false)
    XCTAssertFalse(restored.acceptsIncoming(ownershipAccount), "Persisted empty means all reception disabled after restart")
  }

  func testFailedLocalIncomingPreferenceWritePreservesOriginalSelection() {
    let original: [String: Any] = ["callkitEnabled": false, "localIncomingAccounts": [ownershipAccount]]
    var writes = 0
    let storageError = NSError(domain: "FixtureStorage", code: 1)
    let backend = JochenClient(configuration: original, settingsWriter: { _ in writes += 1; throw storageError })
    let before = backend.configuration
    var failure: NSError?
    backend.setIncomingAccounts([]) { result in
      switch result {
      case .success: XCTFail("A failed durable write must not appear successful")
      case .failure(let error): failure = error as NSError
      }
    }
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(failure, storageError)
    XCTAssertEqual(backend.configuration["localIncomingAccounts"] as? [String], before["localIncomingAccounts"] as? [String])
    XCTAssertTrue(backend.acceptsIncoming(ownershipAccount))
  }

  func testAudioDiagnosticsAreOffByDefaultAndDiscardDisabledTraffic() {
    let audio = VoiceAudio()
    var events: [String] = []
    audio.onDiagnosticEvent = { _, stage in events.append(stage) }
    audio.beginDiagnostics("disabled-call")
    audio.receive(Data([1, 0, 2, 0]))
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: "disabled-call"))
    audio.setDiagnosticsEnabled(true)
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: "disabled-call"), "Enabling must not restore a call that began while off")
    audio.beginDiagnostics("enabled-call")
    audio.receive(Data([0, 0]))
    let active = audioDiagnosticSnapshot(audio, callID: "enabled-call")
    XCTAssertEqual(active?["received_buffers"] as? Int, 1)
    XCTAssertEqual(active?["received_nonzero_buffers"] as? Int, 0)
    XCTAssertEqual(active?["engine_exists"] as? Bool, false, "Enabling diagnostics must never start audio")
    let disabled = expectation(description: "Disable completes on audio queue")
    audio.setDiagnosticsEnabled(false) { disabled.fulfill() }
    wait(for: [disabled], timeout: 1)
    audio.receive(Data([3, 0])); audio.beginDiagnostics("ignored-call")
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: "enabled-call"))
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: "ignored-call"))
    audio.setDiagnosticsEnabled(true); audio.beginDiagnostics("next-call")
    let next = audioDiagnosticSnapshot(audio, callID: "next-call")
    XCTAssertEqual(next?["received_buffers"] as? Int, 0)
    XCTAssertEqual(next?["received_bytes"] as? Int, 0)
    XCTAssertTrue(events.isEmpty)
  }

  func testAudioDiagnosticsIdentifyIncomingPCMDiscardedWithoutPlayerAndResetPerCall() {
    let audio = VoiceAudio()
    audio.setDiagnosticsEnabled(true); audio.beginDiagnostics("first")
    audio.receive(Data([0, 0, 0, 0]))
    audio.receive(Data([1, 0, 0, 128]))
    let first = audioDiagnosticSnapshot(audio, callID: "first")
    XCTAssertEqual(first?["received_buffers"] as? Int, 2)
    XCTAssertEqual(first?["received_bytes"] as? Int, 8)
    XCTAssertEqual(first?["received_nonzero_buffers"] as? Int, 1)
    XCTAssertEqual(first?["drops_no_player"] as? Int, 2)
    XCTAssertEqual(first?["playback_scheduled"] as? Int, 0)
    XCTAssertEqual(first?["engine_starts"] as? Int, 0)
    audio.beginDiagnostics("second")
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: "first"))
    audio.receive(Data([0, 1]))
    let second = audioDiagnosticSnapshot(audio, callID: "second")
    XCTAssertEqual(second?["received_buffers"] as? Int, 1)
    XCTAssertEqual(second?["received_bytes"] as? Int, 2)
    XCTAssertEqual(second?["received_nonzero_buffers"] as? Int, 1)
    XCTAssertEqual(second?["drops_no_player"] as? Int, 1)
  }

  func testAudioDiagnosticsKeepRawMicrophoneCountsSeparateFromReceivedPCM() {
    var diagnostics = VoiceAudioDiagnostics()
    diagnostics.begin("off"); diagnostics.recordPCM(Data([1, 0]), input: true)
    XCTAssertNil(diagnostics.snapshot(for: "off"))
    diagnostics.setEnabled(true); diagnostics.begin("active")
    diagnostics.recordPCM(Data([0, 0, 0, 0]), input: true)
    diagnostics.recordPCM(Data([0, 128]), input: true)
    diagnostics.recordPCM(Data([0, 0]), input: false)
    let values = diagnostics.snapshot(for: "active")
    XCTAssertEqual(values?["input_buffers"] as? Int, 2)
    XCTAssertEqual(values?["input_bytes"] as? Int, 6)
    XCTAssertEqual(values?["input_nonzero_buffers"] as? Int, 1)
    XCTAssertEqual(values?["received_buffers"] as? Int, 1)
    XCTAssertEqual(values?["received_nonzero_buffers"] as? Int, 0)
  }

  func testAudioDiagnosticsIgnoreDelayedPlaybackFromEarlierCallEngineAndOptInSession() {
    var diagnostics = VoiceAudioDiagnostics()
    diagnostics.setEnabled(true); diagnostics.begin("first")
    let firstCall = diagnostics.playbackScheduled()
    diagnostics.begin("second")
    let priorEngine = diagnostics.playbackScheduled()
    diagnostics.invalidateEngineCallbacks()
    let current = diagnostics.playbackScheduled()
    let completed = expectation(description: "Playback completions arrive after replacement")
    DispatchQueue.main.async {
      diagnostics.playbackCompleted(generation: firstCall)
      diagnostics.playbackCompleted(generation: priorEngine)
      diagnostics.playbackCompleted(generation: current)
      let values = diagnostics.snapshot(for: "second")
      XCTAssertEqual(values?["playback_scheduled"] as? Int, 2)
      XCTAssertEqual(values?["playback_completed"] as? Int, 1)
      completed.fulfill()
    }
    wait(for: [completed], timeout: 1)
    diagnostics.setEnabled(false); diagnostics.setEnabled(true); diagnostics.begin("second")
    let fresh = diagnostics.playbackScheduled()
    let optedBackIn = expectation(description: "Prior opt-in completion is ignored")
    DispatchQueue.main.async {
      diagnostics.playbackCompleted(generation: current)
      diagnostics.playbackCompleted(generation: fresh)
      XCTAssertEqual(diagnostics.snapshot(for: "second")?["playback_completed"] as? Int, 1)
      optedBackIn.fulfill()
    }
    wait(for: [optedBackIn], timeout: 1)
  }

  func testAudioDiagnosticSnapshotUsesSafeScalarAndPortTypeAllowlist() throws {
    let audio = VoiceAudio()
    let marker = "private-call-identifier-fixture"
    audio.setDiagnosticsEnabled(true); audio.beginDiagnostics(marker)
    let snapshot = try XCTUnwrap(audioDiagnosticSnapshot(audio, callID: marker))
    let allowed: Set<String> = ["input_buffers", "input_bytes", "input_nonzero_buffers", "received_buffers", "received_bytes", "received_nonzero_buffers", "playback_scheduled", "playback_completed", "drops_no_player", "drops_queue_full", "engine_starts", "engine_failures", "engine_stops", "engine_exists", "engine_running", "queued_buffers", "muted", "category", "mode", "category_options", "record_permission", "sample_rate", "input_channels", "output_channels", "output_volume", "input_ports", "output_ports"]
    XCTAssertEqual(Set(snapshot.keys), allowed)
    for (key, value) in snapshot {
      if key == "input_ports" || key == "output_ports" {
        XCTAssertTrue(value is [String])
      } else {
        XCTAssertTrue(value is String || value is NSNumber, "Unexpected diagnostic value for \(key)")
      }
    }
    let session = AVAudioSession.sharedInstance()
    XCTAssertEqual(snapshot["input_ports"] as? [String], session.currentRoute.inputs.map { $0.portType.rawValue })
    XCTAssertEqual(snapshot["output_ports"] as? [String], session.currentRoute.outputs.map { $0.portType.rawValue })
    let json = String(data: try JSONSerialization.data(withJSONObject: snapshot), encoding: .utf8) ?? ""
    XCTAssertFalse(json.contains(marker))

    var counters = VoiceAudioDiagnostics()
    counters.setEnabled(true); counters.begin(marker)
    counters.recordFailure(NSError(domain: "AudioFixture", code: -7, userInfo: [NSLocalizedDescriptionKey: "private-error-detail-fixture", "deviceUID": "private-device-fixture"]))
    let failure = try XCTUnwrap(counters.snapshot(for: marker))
    XCTAssertEqual(failure["engine_failures"] as? Int, 1)
    XCTAssertEqual(failure["last_error_domain"] as? String, "AudioFixture")
    XCTAssertEqual(failure["last_error_code"] as? Int, -7)
    let failureJSON = String(data: try JSONSerialization.data(withJSONObject: failure), encoding: .utf8) ?? ""
    XCTAssertFalse(failureJSON.contains("private-"))
  }

  func testBridgeDiagnosticsStayOffUntilOptInAndPreserveFinishedReportAfterOptOut() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let url = directory.appendingPathComponent("calls.json")
    let suite = "rindt-diagnostics-test-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
    let store = CallDiagnosticStore(url: url), audio = AudioSpy(), backend = MediaBackendSpy()
    let bridge = VoiceBridge(diagnosticStore: store, diagnosticDefaults: defaults, backend: backend, audio: audio, applicationState: { .active }, externalCallBusy: { false })
    func exerciseCall() {
      let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
      call.id = UUID().uuidString; bridge.current = call
      bridge.reportIncoming(call) {}
      bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "connected"])
      bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
    }
    exerciseCall(); flushDiagnostics(store)
    XCTAssertFalse(bridge.diagnosticsEnabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertEqual(store.callCount, 0)
    let startsBeforeToggle = audio.starts.count, commandsBeforeToggle = backend.sent.count
    let enabled = setBridgeDiagnostics(bridge, enabled: true)
    XCTAssertEqual(enabled?["enabled"] as? Bool, true)
    XCTAssertEqual(audio.starts.count, startsBeforeToggle)
    XCTAssertEqual(audio.preparations, 0)
    XCTAssertEqual(backend.sent.count, commandsBeforeToggle)
    exerciseCall()
    let startsBeforeDisable = audio.starts.count
    let disabled = setBridgeDiagnostics(bridge, enabled: false)
    XCTAssertEqual(disabled?["enabled"] as? Bool, false)
    XCTAssertEqual(disabled?["callCount"] as? Int, 1)
    XCTAssertEqual(audio.starts.count, startsBeforeDisable, "Opting out must not touch audio")
    XCTAssertEqual(backend.sent.count, commandsBeforeToggle)
    let saved = try Data(contentsOf: url)
    let report = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    let calls = try XCTUnwrap(report["calls"] as? [[String: Any]])
    let events = try XCTUnwrap(calls.first?["events"] as? [[String: Any]])
    XCTAssertTrue(events.contains { $0["stage"] as? String == "incoming_report" })
    XCTAssertTrue(events.contains { $0["state"] as? String == "connected" })
    XCTAssertTrue(events.contains { $0["state"] as? String == "ended" })
    exerciseCall(); flushDiagnostics(store)
    XCTAssertEqual(try Data(contentsOf: url), saved, "Calls made after opting out must not overwrite the report")
    let exported = try store.export()
    defer { try? FileManager.default.removeItem(at: exported) }
    XCTAssertEqual(try Data(contentsOf: exported), saved)
  }

  func testBridgeDiagnosticsRejectDelayedEngineEventFromPreviousCall() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let url = directory.appendingPathComponent("calls.json")
    let suite = "rindt-diagnostics-event-test-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
    let store = CallDiagnosticStore(url: url), audio = AudioSpy()
    let bridge = VoiceBridge(diagnosticStore: store, diagnosticDefaults: defaults, backend: MediaBackendSpy(), audio: audio, applicationState: { .active }, externalCallBusy: { false })
    _ = setBridgeDiagnostics(bridge, enabled: true)
    let previous = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    previous.id = "previous"; bridge.current = previous
    bridge.reportIncoming(previous) {}
    bridge.event(["type": "call", "account": previous.account, "call_id": previous.id, "state": "ended"])
    let current = VoiceCall(account: previous.account, number: previous.number, incoming: true)
    current.id = "current"; bridge.current = current
    bridge.reportIncoming(current) {}
    audio.onDiagnosticEvent?(previous.uuid.uuidString, "engine_stopped")
    audio.onDiagnosticEvent?(current.uuid.uuidString, "engine_configuration_changed")
    drainMainQueue()
    bridge.event(["type": "call", "account": current.account, "call_id": current.id, "state": "ended"])
    _ = setBridgeDiagnostics(bridge, enabled: false)
    let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let records = try XCTUnwrap(report["calls"] as? [[String: Any]])
    let record = try XCTUnwrap(records.first { $0["id"] as? String == current.uuid.uuidString })
    let events = try XCTUnwrap(record["events"] as? [[String: Any]])
    XCTAssertFalse(events.contains { $0["stage"] as? String == "engine_stopped" })
    XCTAssertTrue(events.contains { $0["stage"] as? String == "engine_configuration_changed" })
  }

  func testDiagnosticStoreBoundsCallsAndEventsAndDropsUnlistedPrivateFields() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let url = directory.appendingPathComponent("calls.json")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = CallDiagnosticStore(url: url)
    store.record(callID: "not-a-call-uuid", metadata: [:], event: [:], audio: [:])
    XCTAssertEqual(store.callCount, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    var ids: [String] = []
    for call in 0..<7 {
      let id = UUID().uuidString; ids.append(id)
      for event in 0..<30 {
        store.record(callID: id,
          metadata: ["app_version": "fixture", "token": "private-token-fixture", "phone": "private-number-fixture"],
          event: ["time": call * 100 + event, "stage": "sample-\(event)", "state": "connected", "phone": "private-number-fixture"],
          audio: ["input_buffers": event, "input_ports": ["MicrophoneBuiltIn"], "audio_data": "private-audio-fixture", "deviceUID": "private-device-fixture"])
      }
    }
    flushDiagnostics(store)
    let data = try Data(contentsOf: url)
    let text = String(data: data, encoding: .utf8) ?? ""
    XCTAssertFalse(text.contains("private-"))
    let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let records = try XCTUnwrap(report["calls"] as? [[String: Any]])
    XCTAssertEqual(records.count, 6)
    XCTAssertEqual(records.compactMap { $0["id"] as? String }, Array(ids.suffix(6)))
    for record in records {
      let events = try XCTUnwrap(record["events"] as? [[String: Any]])
      XCTAssertEqual(events.count, 24)
      XCTAssertEqual(events.first?["stage"] as? String, "sample-0")
      XCTAssertEqual(events.last?["stage"] as? String, "sample-29")
    }
    let reloaded = CallDiagnosticStore(url: url)
    XCTAssertEqual(reloaded.callCount, 6)
    XCTAssertEqual(reloaded.updatedAt, 629)
  }

  private func setBridgeDiagnostics(_ bridge: VoiceBridge, enabled: Bool) -> [String: Any]? {
    let done = expectation(description: "Diagnostic preference persisted")
    var state: [String: Any]?
    bridge.handle(FlutterMethodCall(methodName: "setCallDiagnostics", arguments: ["enabled": enabled])) { value in
      if let failure = value as? FlutterError { XCTFail("Unexpected diagnostic setting failure: \(failure.code)") }
      state = value as? [String: Any]; done.fulfill()
    }
    wait(for: [done], timeout: 2)
    return state
  }

  private func flushDiagnostics(_ store: CallDiagnosticStore) {
    let done = expectation(description: "Diagnostic file writes completed")
    store.flush { done.fulfill() }
    wait(for: [done], timeout: 2)
  }

  private func audioDiagnosticSnapshot(_ audio: VoiceAudio, callID: String) -> [String: Any]? {
    let done = expectation(description: "Audio diagnostic snapshot")
    var snapshot: [String: Any]?
    audio.diagnosticSnapshot(for: callID) { snapshot = $0; done.fulfill() }
    wait(for: [done], timeout: 1)
    return snapshot
  }

  func testRecordingClockStartsOnlyOnSuccessAndResetsForEachSegment() {
    let audio = RecordingCallbackAudio()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio)
    let call = VoiceCall(account: "+85212345678", number: "+85287654321", incoming: true)
    call.id = "recording-clock"; call.state = "connected"; bridge.current = call
    bridge.handle(FlutterMethodCall(methodName: "startRecording", arguments: nil)) { _ in }
    XCTAssertNil(call.recordingStartedAt)
    audio.startCompletion?(.failure(NSError(domain: "recording-fixture", code: 1))); drainMainQueue()
    XCTAssertNil(call.recordingStartedAt); XCTAssertFalse(call.recording)
    bridge.handle(FlutterMethodCall(methodName: "startRecording", arguments: nil)) { _ in }
    audio.startCompletion?(.success(RecordingSegment(id: "segment-one.wav", startedAt: 1000))); drainMainQueue()
    XCTAssertEqual(call.recordingStartedAt, 1000); XCTAssertTrue(call.recording)
    bridge.handle(FlutterMethodCall(methodName: "stopRecording", arguments: nil)) { _ in }
    audio.stopCompletion?("segment-one.wav"); drainMainQueue()
    XCTAssertNil(call.recordingStartedAt)
    bridge.handle(FlutterMethodCall(methodName: "startRecording", arguments: nil)) { _ in }
    audio.startCompletion?(.success(RecordingSegment(id: "segment-two.wav", startedAt: 9000))); drainMainQueue()
    XCTAssertEqual(call.recordingStartedAt, 9000)
    audio.onRecordingFinished?(["id": "segment-one.wav", "callUUID": call.uuid.uuidString, "ready": true]); drainMainQueue()
    XCTAssertEqual(call.recordingStartedAt, 9000, "A late prior segment completion must not reset the current timer")
    bridge.event(["type": "call", "account": call.account, "call_id": call.id, "state": "ended"])
    XCTAssertNil(call.recordingStartedAt); XCTAssertFalse(call.recording)
  }

  func testAudioRecordingStartTimestampIsStableForAnExistingSegment() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let audio = VoiceAudio(recordingsDirectory: directory)
    let earliest = Int64(Date().timeIntervalSince1970 * 1000)
    var first: RecordingSegment?, duplicate: RecordingSegment?
    let started = expectation(description: "First segment created")
    audio.startRecording { result in first = try? result.get(); started.fulfill() }
    wait(for: [started], timeout: 1)
    let again = expectation(description: "Existing segment returned")
    audio.startRecording { result in duplicate = try? result.get(); again.fulfill() }
    wait(for: [again], timeout: 1)
    XCTAssertNotNil(first)
    XCTAssertEqual(first?.id, duplicate?.id)
    XCTAssertEqual(first?.startedAt, duplicate?.startedAt)
    XCTAssertGreaterThanOrEqual(first?.startedAt ?? 0, earliest)
    let stopped = expectation(description: "Segment finalized")
    audio.stopRecording { _ in stopped.fulfill() }
    wait(for: [stopped], timeout: 1)
  }

  func testCallKitDoesNotShowReceivingAccountWhenCallerIsUnknown() {
    let provider = IncomingProviderSpy()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), provider: provider)
    let call = VoiceCall(account: "+85212345678", number: "", incoming: true)
    bridge.current = call; bridge.reportIncoming(call) {}
    XCTAssertEqual(provider.reports.first?.update.localizedCallerName, "Rindt")
    XCTAssertFalse(provider.reports.first?.update.localizedCallerName?.contains(call.account) ?? true)
  }

  func testGeneratedRecordingIsReadableAndSupportedByQuickLook() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let recording = try RecordingLibrary(directory: directory).create(metadata: [:])
    recording.write(Data(repeating: 1, count: 16000), channel: 0)
    recording.write(Data(repeating: 2, count: 16000), channel: 1)
    recording.close()
    let file = try AVAudioFile(forReading: recording.url)
    XCTAssertEqual(file.fileFormat.channelCount, 2)
    XCTAssertGreaterThanOrEqual(file.length, 8000)
    XCTAssertTrue(QLPreviewController.canPreview(recording.url as NSURL), "System preview must recognize the generated WAV")
  }

  func testRecordingLibraryFindsLegacyWAVAndRestrictsPaths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = RecordingLibrary(directory: directory)
    let legacyURL = directory.appendingPathComponent("legacy.wav")
    let recording = try PCMRecording(url: legacyURL)
    recording.write(Data(repeating: 1, count: 320), channel: 0); recording.close()
    let items = try library.list()
    XCTAssertEqual(items.count, 1); XCTAssertEqual(items[0]["id"] as? String, "legacy.wav")
    XCTAssertNil(items[0]["account"]); XCTAssertEqual(items[0]["ready"] as? Bool, true)
    XCTAssertGreaterThan(items[0]["duration"] as? Double ?? 0, 0)
    XCTAssertEqual(try library.resolve("/old/sandbox/Documents/recordings/legacy.wav"), legacyURL)
    XCTAssertThrowsError(try library.resolve("../legacy.wav"))
    XCTAssertThrowsError(try library.resolve("other.json"))
    let link = directory.appendingPathComponent("linked.wav")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: legacyURL)
    XCTAssertThrowsError(try library.resolve(link.lastPathComponent))
    XCTAssertEqual(try library.list().count, 1)
  }

  func testRecordingSegmentsKeepMetadataAndBecomeReadyOnlyAfterClose() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = RecordingLibrary(directory: directory)
    let metadata = ["account": "+85212345678", "number": "+85287654321", "callUUID": "same-call"]
    let first = try library.create(metadata: metadata)
    first.write(Data(repeating: 1, count: 320), channel: 0)
    let active = try XCTUnwrap(library.list(activeID: first.url.lastPathComponent).first)
    XCTAssertEqual(active["active"] as? Bool, true); XCTAssertEqual(active["ready"] as? Bool, false)
    first.close()
    let second = try library.create(metadata: metadata)
    second.write(Data(repeating: 2, count: 320), channel: 1); second.close()
    let items = try library.list()
    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(Set(items.compactMap { $0["id"] as? String }).count, 2)
    for item in items {
      XCTAssertEqual(item["account"] as? String, metadata["account"])
      XCTAssertEqual(item["callUUID"] as? String, "same-call")
      XCTAssertEqual(item["ready"] as? Bool, true); XCTAssertEqual(item["active"] as? Bool, false)
      XCTAssertGreaterThan(item["size"] as? Int ?? 0, 44)
    }
  }

  func testLateRecordingStartAndStopDoNotChangeNextCall() {
    let audio = RecordingCallbackAudio()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio, applicationState: { .active })
    let first = VoiceCall(account: "+85212345678", number: "+85211111111", incoming: false)
    first.id = "first"; first.state = "connected"; bridge.current = first
    var started: String?
    bridge.handle(FlutterMethodCall(methodName: "startRecording", arguments: nil)) { started = $0 as? String }
    XCTAssertEqual(audio.metadata["callUUID"] as? String, first.uuid.uuidString)
    let next = VoiceCall(account: "+85287654321", number: "+85222222222", incoming: false)
    next.id = "next"; next.state = "connected"; bridge.current = next
    audio.startCompletion?(.success(RecordingSegment(id: "first.wav", startedAt: 1000))); drainMainQueue()
    XCTAssertEqual(started, "first.wav"); XCTAssertFalse(next.recording); XCTAssertTrue(next.recordingIds.isEmpty); XCTAssertNil(next.recordingStartedAt)
    bridge.current = first; first.recording = true
    bridge.handle(FlutterMethodCall(methodName: "stopRecording", arguments: nil)) { _ in }
    bridge.current = next; next.recording = true; next.recordingPath = "next.wav"; next.recordingStartedAt = 2000
    audio.stopCompletion?("first.wav"); drainMainQueue()
    XCTAssertTrue(next.recording); XCTAssertEqual(next.recordingPath, "next.wav"); XCTAssertEqual(next.recordingStartedAt, 2000)
  }

  func testAudioFinalizationKeepsSegmentsAndClearsRecordingState() {
    let audio = RecordingCallbackAudio()
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: audio)
    let call = VoiceCall(account: "+85212345678", number: "+85211111111", incoming: true)
    call.state = "connected"; call.recording = true; call.recordingPath = "segment.wav"; call.recordingStartedAt = 1000; bridge.current = call
    audio.onRecordingFinished?(["id": "segment.wav", "callUUID": call.uuid.uuidString, "ready": true])
    drainMainQueue()
    XCTAssertFalse(call.recording); XCTAssertNil(call.recordingStartedAt); XCTAssertEqual(call.recordingIds, ["segment.wav"])
  }

  func testRecordingPreviewAndShareAreBlockedDuringCallsOrOutgoingPreparation() {
    let bridge = VoiceBridge(backend: JochenClient(configuration: [:]), audio: AudioSpy(), applicationState: { .active })
    let call = VoiceCall(account: "+85212345678", number: "+85211111111", incoming: false)
    call.state = "connected"; bridge.current = call
    for method in ["previewRecording", "shareRecording"] {
      var error: FlutterError?
      bridge.handle(FlutterMethodCall(methodName: method, arguments: ["id": "recording.wav"])) { error = $0 as? FlutterError }
      XCTAssertEqual(error?.code, "call_in_progress")
    }
    bridge.current = nil
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": call.account])) { _ in }
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "previewRecording", arguments: ["id": "recording.wav"])) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "call_in_progress")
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

extension RunnerTests {
  func testLocalSessionReplacementStopsReadyWindowAndNeverReturnsThroughResume() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(outgoingReadyDuration: 0.03, backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    var args = ownershipArgs; args["httpCredentialRevision"] = "old-http"
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: args)) { _ in }
    backend.completeAcquire(); bridge.poll()
    let stopped = expectation(description: "Terminal local session stopped")
    bridge.event(["type": "account_control", "_source": "local", "account": ownershipAccount, "state": "paused", "error_code": "session_replaced"])
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { stopped.fulfill() }
    wait(for: [stopped], timeout: 1)
    XCTAssertEqual(runtime.stopped, [1]); XCTAssertTrue(backend.releases.isEmpty)
    XCTAssertEqual(backend.invalidations.count, 1)
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    var error: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: args)) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "session_replaced")
    args["password"] = "ordinary-csb-refresh"
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: args)) { error = $0 as? FlutterError }
    XCTAssertEqual(error?.code, "session_replaced", "A Router token refresh is not a new interactive login")
    args["httpCredentialRevision"] = "new-http"
    bridge.handle(FlutterMethodCall(methodName: "login", arguments: args)) { _ in }
    XCTAssertNil(backend.loginBlocks[ownershipAccount])
  }

  func testInvalidationDuringAcquireCannotStartProviderOrResumeServer() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    var args = ownershipArgs; args["httpCredentialRevision"] = "expired-http"
    var response: FlutterError?
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: args)) { response = $0 as? FlutterError }
    bridge.handle(FlutterMethodCall(methodName: "invalidateAccount", arguments: ["e164": ownershipAccount, "httpCredentialRevision": "expired-http", "reason": "authentication_expired"])) { _ in }
    backend.completeAcquire()
    XCTAssertEqual(response?.code, "authentication_expired")
    XCTAssertTrue(runtime.starts.isEmpty); XCTAssertTrue(backend.releases.isEmpty)
    XCTAssertEqual(backend.invalidations.count, 1)
  }

  func testExplicitRestoreAfterSessionReplacementClearsBlockOnlyOnAcknowledgement() {
    let backend = OwnershipBackendSpy()
    backend.delayRelease = true
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "invalidateAccount", arguments: ["e164": ownershipAccount, "httpCredentialRevision": "old-http", "reason": "session_replaced"])) { _ in }
    XCTAssertNotNil(backend.loginBlocks[ownershipAccount])
    bridge.handle(FlutterMethodCall(methodName: "releaseLocalAccount", arguments: ["e164": ownershipAccount])) { _ in }
    XCTAssertEqual(backend.explicitRestores, [true])
    XCTAssertNotNil(backend.loginBlocks[ownershipAccount])
    backend.completeRelease()
    XCTAssertNil(backend.loginBlocks[ownershipAccount])
  }

  func testInvalidationSurvivesRelaunchAndServerAuthValidCannotUnblockIt() {
    let backend = OwnershipBackendSpy()
    backend.saved[ownershipAccount] = ["phase": "invalidating", "session_id": UUID().uuidString, "reason": "authentication_expired", "revision": "expired-http"]
    backend.loginBlocks[ownershipAccount] = ["reason": "authentication_expired", "revision": "expired-http"]
    let runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    backend.onStatus?()
    XCTAssertEqual(backend.invalidations.count, 1); XCTAssertTrue(backend.releases.isEmpty)
    bridge.event(["type": "auth", "account": ownershipAccount, "state": "valid"])
    var args = ownershipArgs; args["httpCredentialRevision"] = "expired-http"
    bridge.handle(FlutterMethodCall(methodName: "syncSmsAccounts", arguments: ["accounts": [args]])) { _ in }
    XCTAssertTrue(runtime.starts.isEmpty); XCTAssertNotNil(backend.loginBlocks[ownershipAccount])
  }
}

extension RunnerTests {
  func testOutgoingReadyPeriodStartsOnlyAfterReadyAndReturnsIdleAccount() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(outgoingReadyDuration: 0.05, backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: ownershipArgs)) { _ in }
    XCTAssertEqual(backendState(of: bridge)["preparingAccount"] as? String, ownershipAccount)
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    backend.completeAcquire(); bridge.poll()
    let state = backendState(of: bridge)
    XCTAssertEqual(state["preparingAccount"] as? String, "")
    XCTAssertNotNil((state["outgoingReadyUntil"] as? [String: Int64])?[ownershipAccount])
    XCTAssertEqual(backend.activities.map { $0.1 }, [false])
    let returned = expectation(description: "Undialed account returned after ready period")
    backend.onRelease = { returned.fulfill() }
    wait(for: [returned], timeout: 1)
    XCTAssertEqual(runtime.stopped, [1]); XCTAssertTrue(backend.saved.isEmpty)
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
  }

  func testActiveCallPausesOutgoingDeadlineAndHangupRestartsWholePeriod() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(outgoingReadyDuration: 0.08, backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    let call = VoiceCall(account: ownershipAccount, number: "+85287654321", incoming: false)
    call.id = "lease-call"; call.dialSent = true; bridge.current = call
    bridge.event(["type": "call", "account": ownershipAccount, "call_id": call.id, "state": "connected"])
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    XCTAssertEqual(backend.activities.map { $0.1 }, [false, true])
    let active = expectation(description: "Call outlives original idle timeout")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { active.fulfill() }
    wait(for: [active], timeout: 1)
    XCTAssertTrue(backend.releases.isEmpty); XCTAssertTrue(bridge.current === call)
    bridge.event(["type": "call", "account": ownershipAccount, "call_id": call.id, "state": "ended"])
    XCTAssertNil(bridge.current); XCTAssertTrue(backend.releases.isEmpty)
    let until = (backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64])?[ownershipAccount] ?? 0
    XCTAssertGreaterThan(until, Int64(Date().timeIntervalSince1970 * 1000))
    XCTAssertEqual(backend.activities.map { $0.1 }, [false, true, false])
    let returned = expectation(description: "New post-call period returns ownership")
    backend.onRelease = { returned.fulfill() }
    wait(for: [returned], timeout: 1)
    XCTAssertEqual(runtime.stopped, [1]); XCTAssertTrue(backend.saved.isEmpty)
  }

  func testReadyAccountAcceptsLocalIncomingCallAndPreservesItsLease() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    backend.acceptIncomingPreferences(["incoming_accounts": []])
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    bridge.event(["type": "call", "_source": "local", "account": ownershipAccount, "call_id": "idle-incoming", "state": "ringing"])
    XCTAssertEqual(bridge.current?.id, "idle-incoming")
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    XCTAssertEqual(backend.activities.last?.1, true)
    XCTAssertFalse(runtime.commands.contains { $0["type"] as? String == "hangup_call" })
  }

  func testStandaloneOutgoingPreparationHasNoReturnDeadline() {
    let backend = JochenClient(configuration: ["callkitEnabled": false]), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(outgoingReadyDuration: 0.01, backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: ownershipArgs)) { _ in }
    bridge.poll()
    let state = backendState(of: bridge)
    XCTAssertEqual(state["preparingAccount"] as? String, "")
    XCTAssertTrue((state["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    let elapsed = expectation(description: "Standalone connection remains local")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { elapsed.fulfill() }
    wait(for: [elapsed], timeout: 1)
    XCTAssertEqual(runtime.starts.count, 1); XCTAssertTrue(runtime.stopped.isEmpty)
  }

  func testCancellingReadyDialKeepsAccountAvailableButInitialCancellationReturnsIt() {
    let backend = OwnershipBackendSpy(), runtime = AccountRuntimeSpy()
    let bridge = VoiceBridge(backend: backend, audio: AudioSpy(), accountRuntime: runtime, applicationState: { .active })
    bridge.handle(FlutterMethodCall(methodName: "prepareLocalAccount", arguments: ownershipArgs)) { _ in }
    backend.completeAcquire(); bridge.poll()
    bridge.handle(FlutterMethodCall(methodName: "reserveOutgoingCall", arguments: ["e164": ownershipAccount])) { _ in }
    XCTAssertTrue((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64] ?? [:]).isEmpty)
    bridge.handle(FlutterMethodCall(methodName: "cancelPreparedCall", arguments: ["e164": ownershipAccount])) { _ in }
    XCTAssertNotNil((backendState(of: bridge)["outgoingReadyUntil"] as? [String: Int64])?[ownershipAccount])
    XCTAssertTrue(backend.releases.isEmpty); XCTAssertTrue(runtime.stopped.isEmpty)
  }

  func testAccountActivityRequiresServerLeaseCapability() {
    for supported in [false, true] {
      let body = supported ? "{\"ok\":true,\"state\":\"local\",\"lease_seconds\":180}" : "{\"ok\":true,\"state\":\"local\"}"
      let stub = stubSession(statuses: [200, 200], body: body)
      let client = JochenClient(configuration: ["url": "https://test.invalid", "deviceId": "fixture"], session: stub.session)
      let identifier = UUID().uuidString
      let acquired = expectation(description: "Account ownership acknowledged")
      client.acquireAccount(ownershipAccount, sessionID: identifier) { _ in acquired.fulfill() }
      wait(for: [acquired], timeout: 1)
      let updated = expectation(description: "Call activity processed")
      client.reportAccountActivity(ownershipAccount, sessionID: identifier, active: true) { _ in updated.fulfill() }
      wait(for: [updated], timeout: 1)
      XCTAssertEqual(stub.fixture.requestCount, supported ? 2 : 1)
      stub.session.invalidateAndCancel()
    }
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

private final class MediaBackendSpy: JochenClient {
  var sent: [[String: Any]] = []
  var onSend: (([String: Any]) -> Void)?
  var delayCompletions = false
  var completions: [((Error?) -> Void)?] = []
  init() { super.init(configuration: ["url": "https://test.invalid", "token": "fixture", "callkitEnabled": false]) }
  override func connect() {}
  override func send(_ event: [String: Any], completion: ((Error?) -> Void)? = nil) {
    sent.append(event); onSend?(event); completions.append(completion)
    if !delayCompletions { completion?(nil) }
  }
}

private final class OwnershipBackendSpy: JochenClient {
  var loginBlocks: [String: [String: String]] = [:]
  var invalidations: [(String, String, String)] = []
  var delayInvalidation = false
  var invalidationCompletions: [(Result<Void, Error>) -> Void] = []
  override var accountLoginBlocks: [String: [String: String]] { loginBlocks }
  override func saveAccountLoginBlocks(_ blocks: [String: [String: String]]) throws { loginBlocks = blocks }
  override func invalidateAccount(_ account: String, sessionID: String, reason: String, credentialRevision: String, completion: @escaping (Result<Void, Error>) -> Void) {
    invalidations.append((account, reason, credentialRevision))
    if delayInvalidation { invalidationCompletions.append(completion) } else { completion(.success(())) }
  }

  var reachable = true
  var saved: [String: [String: Any]] = [:]
  var acquisitions: [(String, String)] = []
  var activities: [(String, Bool)] = []
  var releases: [(String, String)] = []
  var explicitRestores: [Bool] = []
  var sent: [[String: Any]] = []
  var acquireCompletions: [(Result<Void, Error>) -> Void] = []
  var onAcquire: (() -> Void)?
  var onRelease: (() -> Void)?
  var failRelease = false
  var delayRelease = false
  var releaseCompletions: [(Result<Void, Error>) -> Void] = []
  var registrationRefreshes = 0
  var refreshEvents: [[String: Any]] = []
  var systemCalling = false
  override var callkitEnabled: Bool { systemCalling }
  override var connected: Bool { reachable }
  override var canTakeOverOffline: Bool { !reachable }
  override var accountSessions: [String: [String: Any]] { saved }
  init() { super.init(configuration: ["url": "https://test.invalid", "token": "fixture", "callkitEnabled": false]) }
  override func connect() {}
  override func refreshRegistration() { refreshRegistration(completion: {}) }
  override func refreshRegistration(completion: @escaping () -> Void) {
    registrationRefreshes += 1
    let events = refreshEvents; refreshEvents.removeAll()
    events.forEach { onEvent?($0) }; completion()
  }
  override func saveAccountSessions(_ sessions: [String: [String: Any]]) throws { saved = sessions }
  override func acquireAccount(_ account: String, sessionID: String, userInitiated: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
    acquisitions.append((account, sessionID)); acquireCompletions.append(completion); onAcquire?()
  }
  override func reportAccountActivity(_ account: String, sessionID: String, active: Bool, readyID: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
    activities.append((account, active)); completion(.success(()))
  }
  override func releaseAccount(_ account: String, sessionID: String, explicitRestore: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
    releases.append((account, sessionID)); explicitRestores.append(explicitRestore); onRelease?()
    if delayRelease { releaseCompletions.append(completion) }
    else { completion(failRelease ? .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)) : .success(())) }
  }
  override func send(_ event: [String: Any], completion: ((Error?) -> Void)? = nil) { sent.append(event); completion?(nil) }
  func completeRelease() { releaseCompletions.removeFirst()(.success(())) }
  func completeAcquire(error: Error? = nil) {
    let callback = acquireCompletions.removeFirst()
    callback(error.map { .failure($0) } ?? .success(()))
  }
}

private final class AccountRuntimeSpy: LocalAccountRuntime {
  var starts: [String] = []
  var commands: [[String: Any]] = []
  var stopped: [Int64] = []
  var events: [[String: Any]] = []
  override func start(_ json: String) -> Int64 {
    starts.append(json); events.append(["type": "ready"]); return Int64(starts.count)
  }
  override func send(_ handle: Int64, json: String) -> Int {
    if let data = json.data(using: .utf8), let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { commands.append(event) }
    return 1
  }
  override func poll(_ handle: Int64) -> [String: Any]? { events.isEmpty ? nil : events.removeFirst() }
  override func stop(_ handle: Int64) { stopped.append(handle) }
}

private final class DirectMediaSpy: DirectCallMedia {
  var starts: [[String: Any]] = []
  var commands: [[String: Any]] = []
  var stopped: [Int64] = []
  private var events: [Int64: [[String: Any]]] = [:]
  override func pinnedCAPath() throws -> String { "/fixture/router-ca.pem" }
  override func start(_ configuration: [String: Any]) -> Int64 {
    starts.append(configuration); return Int64(starts.count)
  }
  override func send(_ handle: Int64, event: [String: Any]) -> Bool { commands.append(event); return true }
  override func poll(_ handle: Int64) -> [String: Any]? {
    guard var queued = events[handle], !queued.isEmpty else { return nil }
    let event = queued.removeFirst(); events[handle] = queued; return event
  }
  override func stop(_ handle: Int64) { stopped.append(handle); events.removeValue(forKey: handle) }
  func enqueue(_ handle: Int64, call: VoiceCall, type: String, state: String = "", audio: Data? = nil, revision: Int? = nil) {
    var event: [String: Any] = ["type": type, "state": state, "account": call.account, "call_id": call.id, "media_revision": revision ?? call.mediaRevision]
    if let audio { event["audio"] = audio.base64EncodedString() }
    events[handle, default: []].append(event)
  }
}

private final class CallControllerSpy: CXCallController {
  var transactions: [CXTransaction] = []
  var error: Error?
  override func request(_ transaction: CXTransaction, completion: @escaping (Error?) -> Void) {
    transactions.append(transaction); completion(error)
  }
}

private final class AnswerActionSpy: CXAnswerCallAction {
  var fulfilled = false
  override func fulfill() { fulfilled = true }
}

private final class IncomingProviderSpy: CXProvider {
  struct Report {
    let uuid: UUID
    let update: CXCallUpdate
    let completion: (Error?) -> Void
  }
  var reports: [Report] = []
  init() { super.init(configuration: CXProviderConfiguration(localizedName: "Test")) }
  override func reportNewIncomingCall(with UUID: UUID, update: CXCallUpdate, completion: ((Error?) -> Void)? = nil) {
    reports.append(Report(uuid: UUID, update: update, completion: completion ?? { _ in }))
  }
}

private final class DTMFActionSpy: CXPlayDTMFCallAction {
  var fulfilled = false
  override func fulfill() { fulfilled = true }
}

private final class AudioSpy: VoiceAudio {
  var speakerOutput = false
  var receiverOutput = true
  var speakerError: Error?
  var speakerRequests: [Bool] = []
  var starts: [Bool] = []
  var recoveries: [UInt64] = []
  var preparations = 0
  var tones: [(String, Bool)] = []
  var received: [Data] = []
  override func receive(_ data: Data) { received.append(data) }
  override var isSpeaker: Bool { speakerOutput }
  override var usesReceiver: Bool { receiverOutput }
  override func prepareSession() throws { preparations += 1 }
  override func start(activate: Bool, callID: UUID? = nil) { starts.append(activate) }
  override func recoverConfiguration(_ generation: UInt64) { recoveries.append(generation) }
  override func stop(deactivate: Bool) {}
  override func setSpeaker(_ value: Bool, completion: @escaping (Result<Bool, Error>) -> Void) {
    speakerRequests.append(value)
    if let error = speakerError { speakerError = nil; completion(.failure(error)) }
    else { completion(.success(speakerOutput)) }
  }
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
    if reply.status < 0 {
      client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: reply.status)); return
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

private final class RecordingCallbackAudio: VoiceAudio {
  var metadata: [String: Any] = [:]
  var startCompletion: ((Result<RecordingSegment, Error>) -> Void)?
  var stopCompletion: ((String?) -> Void)?
  override func startRecording(metadata: [String: Any] = [:], completion: @escaping (Result<RecordingSegment, Error>) -> Void) { self.metadata = metadata; startCompletion = completion }
  override func stopRecording(id: String? = nil, completion: @escaping (String?) -> Void) { stopCompletion = completion }
  override func stop(deactivate: Bool) {}
}

extension RunnerTests {
  private func drainAudio(_ audio: VoiceAudio) {
    let done = expectation(description: "Audio queue drained")
    audio.diagnosticSnapshot(for: "queue-barrier") { _ in done.fulfill() }
    wait(for: [done], timeout: 2)
  }

  func testStoppedAudioGraphRecoversSameInstanceWithoutDiagnostics() throws {
    let graph = RecoveryAudioGraph()
    var factories = 0
    let audio = VoiceAudio(recoveryDelay: 0, graphFactory: { factories += 1; return graph })
    let callID = UUID()
    var recovery: [UInt64] = [], captured: [Data] = [], owners: [UUID?] = []
    audio.onConfigurationChange = { recovery.append($0) }
    audio.onPCM = { captured.append($0); owners.append($1) }
    audio.start(activate: false, callID: callID); drainAudio(audio)
    let oldTap = try XCTUnwrap(graph.taps.first)
    XCTAssertEqual(factories, 1); XCTAssertEqual(graph.starts, 1)
    for _ in 0..<25 { audio.receive(Data([1, 0])) }
    drainAudio(audio)
    XCTAssertEqual(graph.scheduled.count, 25)
    let oldPlayback = graph.scheduled
    graph.running = false
    graph.onConfigurationChange?(); graph.onConfigurationChange?()
    drainAudio(audio)
    XCTAssertEqual(recovery.count, 1, "Duplicate notifications should coalesce while awaiting authorization")
    audio.receive(Data([2, 0])); drainAudio(audio)
    XCTAssertEqual(graph.scheduled.count, 25, "Do not add playback to a stopped engine")
    audio.recoverConfiguration(try XCTUnwrap(recovery.first)); drainAudio(audio)
    XCTAssertTrue(graph.isRunning); XCTAssertEqual(factories, 1); XCTAssertEqual(graph.starts, 2)
    XCTAssertNil(audioDiagnosticSnapshot(audio, callID: callID.uuidString), "Recovery does not require diagnostic collection")
    oldTap(Data([9, 0])); graph.taps.last?(Data([7, 0])); drainAudio(audio)
    XCTAssertEqual(captured, [Data([7, 0])]); XCTAssertEqual(owners, [callID])
    for _ in 0..<25 { audio.receive(Data([3, 0])) }
    drainAudio(audio)
    XCTAssertEqual(graph.scheduled.count, 50)
    oldPlayback.forEach { $0() }; drainAudio(audio)
    audio.receive(Data([4, 0])); drainAudio(audio)
    XCTAssertEqual(graph.scheduled.count, 50, "Old completions must not reduce the new queue count")
    graph.scheduled.last?(); drainAudio(audio)
    audio.receive(Data([5, 0])); drainAudio(audio)
    XCTAssertEqual(graph.scheduled.count, 51, "Playback resumes after a current completion")
    graph.onConfigurationChange?(); drainAudio(audio)
    XCTAssertEqual(recovery.count, 1, "A late notification cannot restart a healthy graph")
    audio.stop(deactivate: false); drainAudio(audio)
  }

  func testConfigurationChangeDuringFirstStartAndStopInvalidatesRecovery() throws {
    let first = RecoveryAudioGraph(), second = RecoveryAudioGraph()
    first.stopDuringNextStart = true
    var graphs = [first, second], requests: [UInt64] = []
    let audio = VoiceAudio(recoveryDelay: 0, graphFactory: { graphs.removeFirst() })
    audio.onConfigurationChange = { requests.append($0) }
    audio.start(activate: false); drainAudio(audio); drainAudio(audio)
    XCTAssertFalse(first.isRunning); XCTAssertEqual(requests.count, 1)
    let oldRequest = try XCTUnwrap(requests.first)
    audio.recoverConfiguration(oldRequest); drainAudio(audio)
    XCTAssertTrue(first.isRunning); XCTAssertEqual(first.starts, 2)
    let oldNotification = first.onConfigurationChange
    audio.stop(deactivate: false); drainAudio(audio)
    audio.recoverConfiguration(oldRequest); drainAudio(audio)
    XCTAssertEqual(first.starts, 2)
    audio.start(activate: false); drainAudio(audio)
    oldNotification?(); audio.recoverConfiguration(oldRequest); drainAudio(audio)
    XCTAssertEqual(second.starts, 1); XCTAssertEqual(requests.count, 1)
    // The connected callback also repairs a stopped engine if a notification
    // was missed, rather than treating a non-nil object as healthy.
    second.running = false
    audio.start(activate: false); drainAudio(audio)
    XCTAssertEqual(second.starts, 2)
    audio.start(activate: false); drainAudio(audio)
    XCTAssertEqual(second.starts, 2)
    audio.stop(deactivate: false); drainAudio(audio)
  }

  func testAudioRecoveryKeepsRecordingSegmentAndMuteAndReportsStartFailure() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = RecoveryAudioGraph()
    let audio = VoiceAudio(recordingsDirectory: directory, recoveryDelay: 0, graphFactory: { graph })
    let callID = UUID()
    var requests: [UInt64] = [], captured: [Data] = [], finished: [String] = [], errors: [UUID?] = []
    audio.onConfigurationChange = { requests.append($0) }
    audio.onPCM = { data, _ in captured.append(data) }
    audio.onError = { _, owner in errors.append(owner) }
    audio.onRecordingFinished = { if let id = $0["id"] as? String { finished.append(id) } }
    audio.start(activate: false, callID: callID); drainAudio(audio)
    let started = expectation(description: "Recording segment started")
    var segment: RecordingSegment?
    audio.startRecording { segment = try? $0.get(); started.fulfill() }
    wait(for: [started], timeout: 1)
    let id = try XCTUnwrap(segment?.id)
    audio.setMuted(true); drainAudio(audio)
    graph.taps.last?(Data([7, 0])); audio.receive(Data([8, 0])); drainAudio(audio)
    graph.running = false; graph.onConfigurationChange?(); drainAudio(audio)
    graph.failedStartsRemaining = 1
    audio.recoverConfiguration(try XCTUnwrap(requests.last)); drainAudio(audio)
    XCTAssertEqual(graph.starts, 3); XCTAssertTrue(graph.isRunning); XCTAssertTrue(errors.isEmpty)
    graph.taps.last?(Data([9, 0])); audio.receive(Data([10, 0])); drainAudio(audio)
    XCTAssertEqual(captured, [Data([0, 0]), Data([0, 0])]); XCTAssertTrue(finished.isEmpty)
    let duplicate = expectation(description: "Original recording preserved")
    audio.startRecording { result in XCTAssertEqual(try? result.get().id, id); duplicate.fulfill() }
    wait(for: [duplicate], timeout: 1)
    graph.running = false; graph.onConfigurationChange?(); drainAudio(audio)
    graph.failedStartsRemaining = 3
    audio.recoverConfiguration(try XCTUnwrap(requests.last)); drainAudio(audio)
    XCTAssertEqual(errors, [callID]); XCTAssertFalse(graph.isRunning)
    XCTAssertEqual(graph.starts, 6, "Report a terminal failure only after all three recovery attempts fail")
    audio.stop(deactivate: false); drainAudio(audio)
    XCTAssertEqual(finished, [id])
    XCTAssertGreaterThan(try Data(contentsOf: directory.appendingPathComponent(id)).count, 44)
  }

  func testTransientRouteRecoveryFailureKeepsCallConnectedAndRecordingOpen() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = RecoveryAudioGraph(), backend = MediaBackendSpy()
    let audio = VoiceAudio(recordingsDirectory: directory, recoveryDelay: 0, graphFactory: { graph })
    let bridge = VoiceBridge(proximityMonitoring: { _ in }, backend: backend, audio: audio)
    let call = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    call.id = "recoverable-route"; call.state = "connected"; call.systemReported = true; bridge.current = call
    let provider = IncomingProviderSpy()
    defer { provider.invalidate() }
    bridge.provider(provider, didActivate: AVAudioSession.sharedInstance()); drainAudio(audio)
    var recordingID: String?
    let started = expectation(description: "Route test recording started")
    audio.startRecording { recordingID = try? $0.get().id; started.fulfill() }
    wait(for: [started], timeout: 1)
    let expectedID = try XCTUnwrap(recordingID)
    graph.running = false; graph.failedStartsRemaining = 1; graph.onConfigurationChange?()
    drainAudio(audio); drainMainQueue(); drainAudio(audio); drainMainQueue()
    XCTAssertEqual(graph.starts, 3); XCTAssertTrue(graph.isRunning)
    XCTAssertTrue(bridge.current === call); XCTAssertEqual(call.state, "connected")
    XCTAssertTrue(backend.sent.isEmpty, "A temporary format transition must not send hangup")
    let preserved = expectation(description: "Route recovery kept recording")
    audio.startRecording { result in XCTAssertEqual(try? result.get().id, expectedID); preserved.fulfill() }
    wait(for: [preserved], timeout: 1)
    audio.stop(deactivate: false); drainAudio(audio); drainMainQueue()
  }

  func testStopInvalidatesAlreadyScheduledDelayedAudioRecovery() throws {
    let graph = RecoveryAudioGraph()
    let audio = VoiceAudio(recoveryDelay: 0.05, graphFactory: { graph })
    var requests: [UInt64] = []
    audio.onConfigurationChange = { requests.append($0) }
    audio.start(activate: false, callID: UUID()); drainAudio(audio)
    graph.running = false; graph.onConfigurationChange?(); drainAudio(audio)
    audio.recoverConfiguration(try XCTUnwrap(requests.last)); drainAudio(audio)
    XCTAssertEqual(graph.starts, 1, "Recovery should wait for the route to settle")
    audio.stop(deactivate: false); drainAudio(audio)
    let elapsed = expectation(description: "Past the cancelled recovery deadline")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { elapsed.fulfill() }
    wait(for: [elapsed], timeout: 1); drainAudio(audio)
    XCTAssertEqual(graph.starts, 1); XCTAssertFalse(graph.isRunning)
  }

  func testAudioInterruptionBlocksConnectedAndConfigurationCallbacksUntilResume() {
    let audio = AudioSpy()
    let subject = VoiceBridge(audio: audio)
    let call = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    call.id = "interrupted"; call.state = "ringing"; call.systemReported = true; subject.current = call
    let provider = IncomingProviderSpy()
    defer { provider.invalidate() }
    subject.provider(provider, didActivate: AVAudioSession.sharedInstance())
    XCTAssertEqual(audio.starts, [false])
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
    subject.event(["type": "call", "account": call.account, "call_id": call.id, "state": "connected"])
    audio.onConfigurationChange?(4); drainMainQueue()
    XCTAssertEqual(audio.starts, [false]); XCTAssertTrue(audio.recoveries.isEmpty)
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
    audio.onConfigurationChange?(5); drainMainQueue()
    XCTAssertTrue(audio.recoveries.isEmpty)
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue, AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
    XCTAssertEqual(audio.starts, [false, false])
    audio.onConfigurationChange?(6); drainMainQueue()
    XCTAssertEqual(audio.recoveries, [6])
  }

  func testOldAudioErrorAndPCMCannotAffectReplacementCallOnMainQueue() {
    let audio = AudioSpy(), backend = MediaBackendSpy()
    let bridge = VoiceBridge(backend: backend, audio: audio)
    let first = VoiceCall(account: "fixture", number: "+85212345678", incoming: true)
    first.id = "first"; first.state = "connected"; bridge.current = first
    audio.onPCM?(Data([1, 0]), first.uuid)
    audio.onError?(NSError(domain: "AudioFixture", code: -1), first.uuid)
    let second = VoiceCall(account: first.account, number: first.number, incoming: true)
    second.id = "second"; second.state = "connected"; bridge.current = second
    drainMainQueue()
    XCTAssertTrue(bridge.current === second); XCTAssertTrue(backend.sent.isEmpty)
    audio.onPCM?(Data([2, 0]), second.uuid); drainMainQueue()
    XCTAssertEqual(backend.sent.last?["type"] as? String, "call_audio")
    audio.onError?(NSError(domain: "AudioFixture", code: -1), second.uuid); drainMainQueue()
    XCTAssertNil(bridge.current); XCTAssertEqual(backend.sent.last?["type"] as? String, "hangup_call")
  }
}

private final class RecoveryAudioGraph: VoiceAudioGraph {
  var running = false
  var starts = 0
  var stopDuringNextStart = false
  var failedStartsRemaining = 0
  var taps: [(Data) -> Void] = []
  var scheduled: [() -> Void] = []
  override var isRunning: Bool { running }
  override func start(onPCM: @escaping (Data) -> Void) throws {
    starts += 1
    if failedStartsRemaining > 0 { failedStartsRemaining -= 1; throw NSError(domain: "AudioFixture", code: -1) }
    taps.append(onPCM); running = true
    if stopDuringNextStart { stopDuringNextStart = false; running = false; onConfigurationChange?() }
  }
  override func play(_ data: Data, completion: @escaping () -> Void) -> Bool {
    scheduled.append(completion); return true
  }
  override func playTone(_ samples: [Int16]) {}
  override func stop() { running = false }
}
