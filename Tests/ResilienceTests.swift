import Foundation
import XCTest

@testable import CodexPresence

final class ResilienceTests: XCTestCase {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

  override func setUpWithError() throws { try PrivateFiles.prepare(directory) }
  override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

  func testUnavailableStorageDoesNotCauseRepeatedAccountReads() throws {
    let absent = directory.appendingPathComponent("later")
    let url = absent.appendingPathComponent("usage")
    var counter = TokenCounter(cache: url)
    try counter.refresh(now: 100, scope: "A") { 11_000_000_000 }
    XCTAssertTrue(counter.pendingSave)
    XCTAssertEqual(counter.verifiedTotal(for: "A", now: 101), 11_000_000_000)
    try PrivateFiles.prepare(absent)
    try counter.refresh(now: 102, scope: "A") {
      XCTFail("No duplicate request")
      return 0
    }
    XCTAssertFalse(counter.pendingSave)
    var copy = TokenCounter(cache: url)
    try copy.load()
    XCTAssertEqual(counter.snapshot, copy.snapshot)
  }

  func testConfigAndPrivateFileLimits() throws {
    let file = directory.appendingPathComponent("config.json")
    try Data(repeating: 32, count: 16_385).write(to: file)
    XCTAssertThrowsError(try Settings.load(at: directory))
    try PrivateFiles.save(Data(#"{"cloud":false,"showTokens":false}"#.utf8), to: file)
    XCTAssertEqual(try Settings.load(at: directory).showTokens, false)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    XCTAssertThrowsError(try PrivateFiles.read(link))
    let aliases = Array(repeating: "x", count: 65)
    XCTAssertThrowsError(try Settings.validated(JSONEncoder().encode(["priority": aliases])))
  }

  func testOversizedCloudCacheAndLongOutage() throws {
    let file = directory.appendingPathComponent("starts")
    try Data(repeating: 0, count: 100_000).write(to: file)
    var cache = try CloudStarts(path: file)
    XCTAssertEqual(try cache.resolve(["item"], now: 100, save: true), [100])
    _ = try cache.resolve(nil, now: 90_000, save: true)
    XCTAssertEqual(try cache.resolve(["item"], now: 90_100, save: true), [90_100])
    XCTAssertLessThan(try Data(contentsOf: file).count, 200)
  }

  func testMonotonicRefresh() throws {
    let cache = directory.appendingPathComponent("usage")
    var counter = TokenCounter(cache: cache)
    try counter.refresh(now: 1000, elapsed: 1, scope: "A") { 20_000_000_000 }
    try counter.refresh(now: 80000, elapsed: 2, scope: "A") {
      XCTFail("Wall clock drove polling")
      return 0
    }
    XCTAssertNil(counter.verifiedTotal(for: "A", now: 999))
    try counter.refresh(now: 900, elapsed: 21601, scope: "A") { 21_000_000_000 }
    XCTAssertEqual(counter.verifiedTotal(for: "A", now: 901), 21_000_000_000)
    var tracker = AgentTracker()
    let item = Agent(model: "", effort: "", action: "Thinking", start: 99, updated: 100)
    _ = tracker.update([item], settings: Settings(), now: 110, total: 0, elapsed: 1)
    XCTAssertNil(
      tracker.update([], settings: Settings(idleSeconds: 10), now: 100, total: 0, elapsed: 12))
  }

  #if os(macOS)
    func testMissingRequiredDatabaseCanRecover() throws {
      let missing = directory.appendingPathComponent("missing.sqlite")
      XCTAssertThrowsError(try DB(missing))
      XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
      let db = try CodexReader(root: directory)
      XCTAssertThrowsError(try db.sessions(now: 1000, settings: Settings()))
    }

    func testStatusWriteRecoveryAndMode() throws {
      let folder = directory.appendingPathComponent("new")
      let status = StatusWriter(folder: folder)
      status.update("idle", elapsed: 1)
      try PrivateFiles.prepare(folder)
      status.update("idle", elapsed: 2)
      let file = folder.appendingPathComponent("status")
      let data = try XCTUnwrap(try PrivateFiles.read(file))
      XCTAssertTrue(String(decoding: data, as: UTF8.self).hasSuffix(" idle\n"))
      let mode =
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
      XCTAssertEqual(mode, 0o600)
    }

    func testBusyProbeCanRecoverFromFailure() throws {
      let probe = Probe<Int>()
      XCTAssertTrue(probe.start { throw TokenCounter.Failure.timeout })
      XCTAssertFalse(probe.start { 0 })
      func waitForResult() throws -> Result<Int, Error> {
        let until = Deadline(seconds: 2)
        while !until.expired {
          if let result = probe.take() { return result }
          Thread.sleep(forTimeInterval: 0.005)
        }
        throw TokenCounter.Failure.timeout
      }
      let first = try waitForResult()
      XCTAssertThrowsError(try first.get())
      XCTAssertTrue(probe.start { 42 })
      XCTAssertEqual(try waitForResult().get(), 42)
    }
  #endif
}
