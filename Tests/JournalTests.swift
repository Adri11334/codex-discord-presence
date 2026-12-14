#if os(macOS)
  import Foundation
  import XCTest
  @testable import CodexPresence

  extension ReaderRecoveryTests {
    private func inode(_ url: URL) throws -> UInt64 {
      let fields = try FileManager.default.attributesOfItem(atPath: url.path)
      return try XCTUnwrap(fields[.systemFileNumber] as? UInt64)
    }

    private func append(_ bytes: Data) throws {
      let file = try FileHandle(forWritingTo: journal)
      defer { file.closeFile() }
      try file.seekToEnd()
      try file.write(contentsOf: bytes)
    }

    func testJournalRewriteOnSameInodeMatchesNewReader() throws {
      let db = try CodexReader(root: root)
      let start = event("task_started", 11, id)
      let stop = event("task_complete", 12, id)
      let padding = Data(repeating: 32, count: 8000) + Data([10])
      try (start + padding).write(to: journal)
      let original = try inode(journal)
      XCTAssertEqual(try read(db).count, 1)
      for content in [stop + padding, start, stop, start + padding, stop + padding] {
        try content.write(to: journal)
        XCTAssertEqual(try inode(journal), original)
        let fresh = try CodexReader(root: root)
        XCTAssertEqual(try read(db).count, try read(fresh).count)
        XCTAssertFalse(db.partial)
      }
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertEqual(db.readBytes, 0)
    }

    func testGrowingIncompleteLineReadsOnlyNewBytesAndBoundedWitness() throws {
      let db = try CodexReader(root: root)
      try Data(repeating: 32, count: 65536).write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertEqual(db.readBytes, 65536)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertEqual(db.readBytes, 0)
      let end = event("task_complete", 12, id)
      for _ in 0..<32 {
        try append(Data([32]))
        XCTAssertEqual(try read(db).count, 1)
        XCTAssertLessThanOrEqual(db.readBytes, 513)
      }
      try append(end.dropLast())
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertLessThanOrEqual(db.readBytes, 512 + end.count)
      try append(Data([10]))
      db.byteBudget = 4096
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
      db.byteBudget = 70000
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertFalse(db.partial)
      XCTAssertGreaterThan(db.readBytes, 65536)
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertEqual(db.readBytes, 0)
    }

    func testTruncatedWindowCannotInventAnEvent() throws {
      let db = try CodexReader(root: root)
      let stop = event("task_complete", 12, id)
      let fill = Data(repeating: 32, count: 256 * 1024 - stop.count)
      // The first apparent object starts inside an invalid line.
      try (Data("invalid".utf8) + stop + fill).write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      try append(Data([10]) + stop)
      XCTAssertTrue(try read(db).isEmpty)
      try (Data([10]) + stop + fill).write(to: journal)
      XCTAssertTrue(try read(db).isEmpty)
    }

    func testOverlongTailResynchronizesAndRotates() throws {
      let db = try CodexReader(root: root)
      try Data(repeating: 32, count: 300000).write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      try append(Data([32]))
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertLessThanOrEqual(db.readBytes, 513)
      try append(Data([10]) + event("task_failed", 12, id))
      XCTAssertTrue(try read(db).isEmpty)
      let replacement = root.appendingPathComponent("rotated-\(id).jsonl")
      try (event("task_started", 13, other) + Data(repeating: 32, count: 4096))
        .write(to: replacement)
      seed(state, "UPDATE threads SET rollout_path='\(replacement.lastPathComponent)'")
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertEqual(try read(db).count, try read(CodexReader(root: root)).count)
    }

    func testEnvelopeAcceptsEscapesAndRetainsNoUnvalidatedTurnID() throws {
      let line =
        #"{"payload":{"type":"task_complete","turn_id":"free form"},"ordinal":12,"type":"event\u005fmsg"}"#
      let bytes = Data((line + "\r\n").utf8)
      let stop = try XCTUnwrap(Journal.latest(in: bytes))
      XCTAssertFalse(stop.running)
      XCTAssertNil(stop.payload.turnID)
      let raw = event("task_started", 13, String(repeating: "a", count: 250000))
      let start = try XCTUnwrap(Journal.latest(in: raw))
      XCTAssertTrue(start.running)
      XCTAssertNil(start.payload.turnID)
    }

    func testTinyBudgetAlsoAccountsForContinuityChecks() throws {
      let db = try CodexReader(root: root)
      try event("task_started", 11, id).write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      try append(Data([32]))
      db.byteBudget = 1
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
      XCTAssertLessThanOrEqual(db.readBytes, 1)
      db.byteBudget = 512
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
    }

    func testSplitLinesAndGrowingRewritesMatchFreshReaders() throws {
      let db = try CodexReader(root: root)
      try Data().write(to: journal)
      for i in 0..<24 {
        let line = event(i.isMultiple(of: 2) ? "task_complete" : "task_started", 11 + i, id)
        let offset = i * 17 % line.count
        if i.isMultiple(of: 5) {
          try Data(repeating: 32, count: i * 300).write(to: journal)
        }
        try append(line.prefix(offset))
        XCTAssertEqual(try read(db).count, try read(CodexReader(root: root)).count)
        try append(line.dropFirst(offset))
        XCTAssertEqual(try read(db).count, try read(CodexReader(root: root)).count)
        XCTAssertEqual(try read(db).count, i % 2)
        XCTAssertEqual(db.readBytes, 0)
      }
    }

    func testJournalTimeLimitDoesNotConsumePendingBytes() throws {
      let source = Journal(root: root)
      try event("task_complete", 12, id).write(to: journal)
      source.deadline = 0
      XCTAssertThrowsError(try source.read(id: id, path: journal.path, deep: true))
      XCTAssertEqual(source.bytesRead, 0)
      source.deadline = .infinity
      XCTAssertEqual(try source.read(id: id, path: journal.path, deep: true)?.running, false)
    }
  }
#endif
