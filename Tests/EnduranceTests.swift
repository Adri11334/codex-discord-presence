#if os(macOS)
  import Foundation
  import XCTest

  @testable import CodexPresence

  extension ReaderRecoveryTests {
    /// Set PRESENCE_ENDURANCE=1 for the longer CI run. The same assertions run in both modes.
    func testReaderEndurance() throws {
      let count = ProcessInfo.processInfo.environment["PRESENCE_ENDURANCE"] == "1" ? 10000 : 200
      let db = try CodexReader(root: root)
      var tracker = AgentTracker()
      let settings = Settings(showTokens: false, cloud: false, idleSeconds: 0)
      seed(
        goals,
        "CREATE TABLE thread_goals(thread_id,status); INSERT INTO thread_goals VALUES ('\(id)','active')"
      )
      seed(
        history, "INSERT INTO thread_items VALUES ('\(id)','\(id)',8,'fileChange',NULL)")
      func descriptors() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
      }
      var base = 0
      var peak = 0
      var changes = 0
      var running = true
      for i in 1...count {
        if i == 1 || i.isMultiple(of: 50) {
          running = i == 1 || i.isMultiple(of: 100)
          let record = event(running ? "task_started" : "task_complete", i + 10, id)
          try record.write(to: journal, options: .atomic)
          changes += 1
        }
        try autoreleasepool {
          let agents = try db.sessions(now: 1000, settings: settings)
          XCTAssertEqual(agents.count, running ? 1 : 0)
          XCTAssertFalse(db.partial)
          if i > 1 && !i.isMultiple(of: 50) { XCTAssertEqual(db.readBytes, 0) }
          let card = tracker.update(agents, settings: settings, now: 1000, total: 0, elapsed: i)
          if running {
            XCTAssertEqual(card?.details, "Working autonomously")
            let bytes = try JSONSerialization.data(withJSONObject: XCTUnwrap(card).payload)
            XCTAssertLessThan(bytes.count, 1024)
          } else {
            XCTAssertNil(card)
          }
        }
        if i == 20 { base = try descriptors() }
        if i.isMultiple(of: 100) {
          peak = max(peak, try descriptors())
          XCTAssertLessThanOrEqual(peak, base + 2)
        }
      }
      XCTAssertEqual(changes, 1 + count / 50)
      print("Endurance cycles=\(count) journalUpdates=\(changes) descriptors=\(base)...\(peak)")
    }
  }
#endif
