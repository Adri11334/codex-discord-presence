import Foundation
import XCTest

@testable import CodexPresence

final class CloudContinuityTests: XCTestCase {
  func testOutageDoesNotResetTimerOrExtendConfirmedAbsence() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: path) }
    var cache = try CloudStarts(path: path)
    _ = try cache.resolve(["a", "b"], now: 100, save: true)
    _ = try cache.resolve(["a"], now: 110, save: true)
    _ = try cache.resolve(nil, now: 7200, save: true)
    var restored = try CloudStarts(path: path)
    XCTAssertEqual(try restored.resolve(["a", "b"], now: 7300, save: false), [100, 7300])
    XCTAssertEqual(try restored.resolve(["a"], now: 90000, save: false), [90000])
  }
}

#if os(macOS)
  extension ReaderRecoveryTests {
    func testLiveReaderRecoversAfterRepeatedCommitsAndBoundsRetries() throws {
      let db = try CodexReader(root: root)
      var attempts = 0
      db.afterSelection = {
        attempts += 1
        if attempts != 5 { self.seed(self.state, "UPDATE threads SET updated_at=updated_at-1") }
      }
      XCTAssertEqual(try db.sessions(now: 1000, settings: Settings(), livePolling: true).count, 1)
      XCTAssertFalse(db.partial)
      XCTAssertEqual(attempts, 5)
      XCTAssertTrue(try db.sessions(now: 1000, settings: Settings(), livePolling: true).isEmpty)
      XCTAssertTrue(db.partial)
      XCTAssertEqual(attempts, 11)
    }

    func testRetryUsesTheTimeOfTheNewSnapshot() throws {
      let db = try CodexReader(root: root)
      var tick = 1000
      db.afterSelection = {
        if tick == 1000 {
          self.seed(self.state, "UPDATE threads SET updated_at=1001")
          tick = 1001
        }
      }
      let result = try db.sessions(now: 1000, settings: Settings(), refreshTime: { tick })
      XCTAssertEqual(result.map(\.updated), [1001])
      XCTAssertFalse(db.partial)
    }

    @MainActor
    func testExpiredCountFallsBackToNeutralCardWithinIdleWindow() throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let runtime = try Runtime(root: root, folder: root, settings: Settings(idleSeconds: 30))
      XCTAssertTrue(try runtime.read(elapsed: 0, preview: false).working)
      runtime.db.cycleBudget = 0
      let neutral = try runtime.read(elapsed: 20, preview: false)
      XCTAssertFalse(neutral.working)
      XCTAssertEqual(neutral.card?.details, "Activity unavailable")
      XCTAssertEqual(neutral.card?.tokens, 0)
      XCTAssertNil(try runtime.read(elapsed: 31, preview: false).card)
    }

    @MainActor
    func testHeldLocalWorkNeverDuplicatesCloudOrSurvivesInterrupt() throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: true),
        cloud: CloudReader { _, _ in CloudActivity(working: ["one", "two"]) },
        daemonRead: { _ in nil })
      let deadline = Deadline(seconds: 3)
      var first = try runtime.read(elapsed: 0, preview: false)
      while !first.summary.contains("cloud=2 ") && !deadline.expired {
        Thread.sleep(forTimeInterval: 0.01)
        first = try runtime.read(elapsed: 1, preview: false)
      }
      XCTAssertEqual(first.card?.details, "Orchestrating 3 agents")
      runtime.db.cycleBudget = 0
      let held = try runtime.read(elapsed: 5, preview: false)
      XCTAssertTrue(held.partial)
      XCTAssertTrue(held.summary.contains("local=1 roots=1 children=0 cloud=2"))
      XCTAssertEqual(held.card?.details, "Orchestrating 3 agents")
      runtime.interrupt()
      let remote = try runtime.read(elapsed: 10, preview: false)
      XCTAssertEqual(remote.card?.details, "Orchestrating 2 agents")
      XCTAssertTrue(remote.summary.contains("local=unavailable"))
    }

    @MainActor
    func testBusySnapshotExpiresAndCannotOverrideCompletion() throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let runtime = try Runtime(root: root, folder: root, settings: Settings(idleSeconds: 0))
      let first = try runtime.read(elapsed: 0, preview: false)
      XCTAssertTrue(first.working)
      runtime.db.afterSelection = {
        self.seed(self.state, "UPDATE threads SET updated_at=updated_at-1")
      }
      for time in [5, 10, 15] {
        let held = try runtime.read(elapsed: time, preview: false)
        XCTAssertTrue(held.partial)
        XCTAssertTrue(held.summary.contains("localHeldSeconds=\(time)"))
        XCTAssertEqual(held.card?.start, first.card?.start)
        XCTAssertEqual(held.card?.tokens, 0)
      }
      XCTAssertNil(try runtime.read(elapsed: 16, preview: false).card)
      runtime.db.afterSelection = nil
      XCTAssertTrue(try runtime.read(elapsed: 20, preview: false).working)
      runtime.db.cycleBudget = 0
      XCTAssertNil(try runtime.read(elapsed: 21, preview: true).card)
      runtime.db.cycleBudget = 2
      seed(history, "UPDATE thread_turns SET status='completed'")
      XCTAssertNil(try runtime.read(elapsed: 22, preview: false).card)
      runtime.db.cycleBudget = 0
      XCTAssertNil(try runtime.read(elapsed: 23, preview: false).card)
    }
  }
#endif
