import Foundation
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testDevicePairingSurvivesRestartAndDoesNotChangeActiveServer() throws {
    let original: [String: Any] = ["url": "https://old.example", "token": "old-token", "deviceId": "phone"]
    var saved: [String: Any] = [:]
    let client = JochenClient(configuration: original, settingsWriter: { saved = $0 })
    let first = try client.preparePairing("https://new.example")
    let key = try XCTUnwrap(first["token"] as? String)
    XCTAssertNotNil(key.range(of: "^rindt_[A-Za-z0-9_-]{43}$", options: .regularExpression))
    XCTAssertEqual(client.configuration["url"] as? String, "https://old.example")
    XCTAssertEqual(client.configuration["token"] as? String, "old-token")
    XCTAssertNil(client.state()["devicePairings"])
    let restored = JochenClient(configuration: saved, settingsWriter: { saved = $0 })
    XCTAssertEqual(try restored.preparePairing("https://new.example")["token"] as? String, key)
    XCTAssertNotEqual(try restored.preparePairing("https://different.example")["token"] as? String, key)
    XCTAssertThrowsError(try restored.preparePairing("http://untrusted.example"))
    XCTAssertThrowsError(try restored.preparePairing("https://new.example/path"))
  }

  func testLogoutPersistsFailedUnregistrationAndRetriesAfterRestart() {
    let urlConfig = URLSessionConfiguration.ephemeral
    urlConfig.protocolClasses = [UnregistrationProtocol.self]
    let session = URLSession(configuration: urlConfig)
    defer { session.invalidateAndCancel(); UnregistrationProtocol.respond = nil }
    let first = expectation(description: "old server unavailable")
    UnregistrationProtocol.respond = { request in
      XCTAssertEqual(request.httpMethod, "DELETE")
      XCTAssertEqual(request.url?.host, "old.example")
      first.fulfill()
      return 503
    }
    var saved: [String: Any] = [:]
    let original: [String: Any] = ["url": "https://old.example", "token": "old-token", "deviceId": "phone"]
    var client: JochenClient? = JochenClient(configuration: original, session: session, settingsWriter: { saved = $0 })
    client!.configure(["url": ""]) { result in
      if case .failure(let error) = result { XCTFail("Logout failed: \(error)") }
    }
    wait(for: [first], timeout: 2)
    XCTAssertFalse(client!.configured)
    XCTAssertNil(client!.state()["pendingUnregistrations"])
    XCTAssertEqual((saved["pendingUnregistrations"] as? [[String: String]])?.count, 1)
    client = nil

    let removed = expectation(description: "persisted deletion acknowledged")
    UnregistrationProtocol.respond = { request in
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer old-token")
      return 200
    }
    let restarted = JochenClient(configuration: saved, session: session, settingsWriter: {
      saved = $0
      if ($0["pendingUnregistrations"] as? [[String: String]])?.isEmpty == true { removed.fulfill() }
    })
    restarted.connect()
    wait(for: [removed], timeout: 2)
    XCTAssertFalse(restarted.configured)
    XCTAssertTrue((saved["pendingUnregistrations"] as? [[String: String]])?.isEmpty == true)
  }

  func testFailedSettingsWriteKeepsActiveConfiguration() {
    let original: [String: Any] = ["url": "https://old.example", "token": "old-token", "deviceId": "phone"]
    let client = JochenClient(configuration: original, settingsWriter: { _ in
      throw NSError(domain: "test", code: 1)
    })
    client.configure(["url": ""]) { result in
      if case .success = result { XCTFail("Expected storage error") }
    }
    XCTAssertEqual(client.configuration["url"] as? String, "https://old.example")
    XCTAssertNil(client.configuration["pendingUnregistrations"])
  }
}

private final class UnregistrationProtocol: URLProtocol {
  static var respond: ((URLRequest) -> Int)?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let status = Self.respond!(request)
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
