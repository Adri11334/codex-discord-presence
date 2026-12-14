import Foundation
import XCTest

@testable import CodexPresence

final class PrivacyTests: XCTestCase {
  func testSettingsFailClosed() throws {
    XCTAssertEqual(try Settings.validated(Data("{}".utf8)).showTokens, false)
    XCTAssertEqual(try Settings.validated(Data("{}".utf8), legacy: true).showTokens, true)
    XCTAssertEqual(
      try Settings.validated(Data(#"{"showTokens":false}"#.utf8), legacy: true).showTokens, false)
    XCTAssertEqual(try Settings.validated(Data(#"{"showTokens":true}"#.utf8)).showTokens, true)
    for value in [
      #"{"showToken":false}"#, #"{"showTokens":null}"#, #"{"staleSeconds":86401}"#,
      #"{"idleSeconds":-1}"#, #"{"priority":[""]}"#, #"{"applicationID":"invalid"}"#,
      #"{"version":2}"#, #"{"refreshSeconds":-1}"#,
    ] {
      XCTAssertThrowsError(try Settings.validated(Data(value.utf8), legacy: true))
    }
    let custom = try Settings.validated(
      Data(
        #"{"version":1,"staleSeconds":0,"idleSeconds":86400,"applicationID":"42","priority":["custom"]}"#
          .utf8))
    XCTAssertEqual(custom.appID, "42")
    XCTAssertEqual(custom.order, ["custom"])
  }

  func testAccountBoundFreshnessAndRetry() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: path) }
    var a = TokenCounter(cache: path)
    try a.refresh(now: 100, scope: "A") { 45_000_000_000 }
    var restored = TokenCounter(cache: path)
    try restored.load()
    XCTAssertNil(restored.verifiedTotal(for: nil, now: 110))
    XCTAssertNil(restored.verifiedTotal(for: "B", now: 110))
    XCTAssertNil(restored.verifiedTotal(for: "A", now: 99))
    XCTAssertNil(restored.verifiedTotal(for: "A", now: 21700))
    XCTAssertEqual(restored.verifiedTotal(for: "A", now: 110), 45_000_000_000)
    try restored.refresh(now: 111, scope: "B") { throw TokenCounter.Failure.timeout }
    XCTAssertNil(restored.verifiedTotal(for: "B", now: 111))
    XCTAssertNil(restored.verifiedTotal(for: "A", now: 111))
    try restored.refresh(now: 170, scope: "B") {
      XCTFail("early retry")
      return 0
    }
    try restored.refresh(now: 171, scope: "B") { 12_000_000_000 }
    XCTAssertEqual(restored.verifiedTotal(for: "B", now: 171), 12_000_000_000)
    try restored.refresh(now: 200, scope: "B") {
      XCTFail("repeated read")
      return 0
    }
    try restored.refresh(now: 201, scope: "A") { 30_000_000_000 }
    XCTAssertEqual(restored.verifiedTotal(for: "A", now: 201), 30_000_000_000)
  }

  func testUnsupportedUsageStopsRetriesUntilScopeChanges() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: path) }
    var counter = TokenCounter(cache: path)
    try counter.refresh(now: 10, scope: "A") { 11_000_000_000 }
    try counter.refresh(now: 21610, scope: "A") { throw TokenCounter.Failure.unsupported }
    XCTAssertNil(counter.verifiedTotal(for: "A", now: 21611))
    XCTAssertEqual(counter.source, "unsupported")
    try counter.refresh(now: 100000, scope: "A") {
      XCTFail("Repeated an unsupported request")
      return 0
    }
    try counter.refresh(now: 100001, scope: "B") { 100_000_000_000 }
    XCTAssertEqual(counter.verifiedTotal(for: "B", now: 100002), 100_000_000_000)
  }

  func testPrivateFilesAndBoundedCloud() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try PrivateFiles.prepare(folder)
    defer { try! FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("cloud")
    func mode(_ url: URL) throws -> Int {
      let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
      return try XCTUnwrap(attrs[.posixPermissions] as? Int)
    }
    XCTAssertEqual(try mode(folder), 0o700)
    try Data("{".utf8).write(to: path)
    var starts = try CloudStarts(path: path)
    _ = try starts.resolve((1...5000).map { String($0) }, now: 1, save: true)
    XCTAssertEqual(try mode(path), 0o600)
    let stored = try JSONDecoder().decode(
      [String: CloudStarts.Entry].self, from: Data(contentsOf: path))
    XCTAssertEqual(stored.count, CloudStarts.limit)
    let first = try XCTUnwrap(stored.keys.first)
    _ = try starts.resolve(nil, now: 95, save: true)
    XCTAssertEqual(try starts.resolve([first], now: 99, save: true), [1])
    _ = try starts.resolve([], now: 500, save: true)
    var restarted = try CloudStarts(path: path)
    XCTAssertEqual(try restarted.resolve([first], now: 501, save: false), [501])
    XCTAssertEqual(try mode(path), 0o600)
    XCTAssertThrowsError(try PrivateFiles.read(path, maxBytes: 1))
  }

  func testMixedAliasAndClock() {
    var tracker = AgentTracker()
    let alias = Agent(
      model: "gpt-999.999-sol", effort: "", action: "Thinking", start: 10, updated: 20)
    let cloud = Agent(model: "", effort: "", action: "Working in the cloud", start: 15, updated: 30)
    for list in [[alias, cloud], [cloud, alias]] {
      let card = tracker.update(
        list, settings: Settings(priority: [alias.model]), now: 30, total: 0)
      XCTAssertEqual(card?.model, "Codex")
      XCTAssertEqual(card?.start, 10)
    }
    XCTAssertNil(tracker.update([], settings: Settings(idleSeconds: 0), now: 5, total: 0))
  }

  func testCloudRepaintRetiresPartialState() {
    let a = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking"
    XCTAssertEqual(CloudRows.visible(a), ["A"])
    XCTAssertNil(CloudRows.visible(a + "\u{1B}[4;3HWork"))
    XCTAssertNil(CloudRows.visible(a + "\u{1B}[4;3HUnknown"))
    XCTAssertEqual(CloudRows.visible(a + "\u{1B}[4;3HReady"), [])
    XCTAssertEqual(CloudPolicy.labels(Data((a + "\u{1B}[2JNo cloud sessions").utf8)), [])
    XCTAssertNil(CloudPolicy.labels(Data((a + "\u{1B}[2J").utf8)))
  }
}
