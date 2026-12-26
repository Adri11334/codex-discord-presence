#if os(macOS)
  import Foundation
  import SQLite3
  import XCTest
  @testable import CodexPresence

  final class ReaderRecoveryTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let id = UUID().uuidString
    let other = UUID().uuidString
    let state = "state_5.sqlite"
    let history = "thread_history_1.sqlite"
    let goals = "goals_1.sqlite"
    let roster = "sqlite/codex.db"
    var journal: URL { root.appendingPathComponent("rollout-\(id).jsonl") }

    override func setUpWithError() throws {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent("sqlite"), withIntermediateDirectories: true)
      seed(
        state,
        """
        CREATE TABLE threads(id TEXT PRIMARY KEY,model,reasoning_effort,updated_at,source,archived,created_at,rollout_path);
        CREATE TABLE thread_spawn_edges(child_thread_id);
        INSERT INTO threads VALUES ('\(id)','','',990,'cli',0,0,'\(journal.path)');
        """)
      seed(
        history,
        """
        CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal);
        CREATE TABLE thread_items(thread_id,turn_id,rollout_ordinal,item_type,item_json);
        INSERT INTO thread_turns VALUES ('\(id)','\(id)',980,'inProgress',10);
        """)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func seed(_ path: String, _ sql: String) {
      var db: OpaquePointer?
      XCTAssertEqual(sqlite3_open(root.appendingPathComponent(path).path, &db), SQLITE_OK)
      defer { sqlite3_close(db) }
      XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    func read(_ db: CodexReader, now: Int = 1000) throws -> [Agent] {
      try db.sessions(now: now, settings: Settings(), desktopLaunch: 900)
    }

    func event(_ type: String, _ n: Int, _ token: String) -> Data {
      Data(
        ("{\"payload\": {\"turn_id\":\"\(token)\", \"type\": \"\(type)\"}, \"ordinal\": \(n), \"type\": \"event_msg\"}\r\n")
          .utf8)
    }

    func testInvalidItemDoesNotHideHealthyThreads() throws {
      seed(state, "INSERT INTO threads VALUES ('\(other)','','',985,'cli',0,500,'')")
      seed(
        history,
        """
        INSERT INTO thread_turns VALUES ('\(other)','\(other)',980,'inProgress',10);
        INSERT INTO thread_items VALUES ('\(other)','\(other)',8,'fileChange',NULL);
        INSERT INTO thread_items VALUES ('\(id)','\(id)',7,'commandExecution','{');
        """)
      let db = try CodexReader(root: root)
      for value in ["'{'", "NULL", "'{}'", "'{\"command\":\"a test mention\"}'"] {
        seed(history, "UPDATE thread_items SET item_json=\(value) WHERE thread_id='\(id)'")
        XCTAssertEqual(try read(db).map(\.action).sorted(), ["Running commands", "Writing code"])
      }
      let handle = try DB(root.appendingPathComponent(history))
      XCTAssertEqual(try handle.query("SELECT ? AS x", [.text("A")]), [["A"]])
      XCTAssertEqual(try handle.query("SELECT ? AS x", [.text("B")]), [["B"]])
      XCTAssertThrowsError(try handle.query("SELECT ? AS x", []))
    }

    func testOptionalRepairAndReplacedDatabase() throws {
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).first?.goal, false)
      seed(goals, "CREATE TABLE previous(x)")
      XCTAssertEqual(try read(db).first?.goal, false)
      XCTAssertTrue(db.unavailable.contains(goals))
      seed(
        goals,
        "CREATE TABLE thread_goals(thread_id,status); INSERT INTO thread_goals VALUES ('\(id)','active')"
      )
      XCTAssertEqual(try read(db).first?.goal, true)
      XCTAssertTrue(db.unavailable.isEmpty)
      seed(
        "next.sqlite",
        "CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal)")
      try Data(contentsOf: root.appendingPathComponent("next.sqlite")).write(
        to: root.appendingPathComponent(history), options: .atomic)
      XCTAssertTrue(try read(db).isEmpty)
    }

    func testRotationPartialAppendAndBudget() throws {
      let db = try CodexReader(root: root)
      var start = event("task_started", 11, id)
      start.insert(32, at: 0)
      let end = event("task_complete", 12, id)
      XCTAssertEqual(start.count, end.count)
      try start.write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      try end.write(to: journal, options: .atomic)
      XCTAssertTrue(try read(db).isEmpty)
      try Data(repeating: 32, count: 8192).write(to: journal, options: .atomic)
      db.byteBudget = 4096
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
      db.byteBudget = 16384
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
      XCTAssertEqual(db.readBytes, 8192)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertEqual(db.readBytes, 0)
      let output = try FileHandle(forWritingTo: journal)
      defer { output.closeFile() }
      try output.seekToEnd()
      try output.write(contentsOf: Data([10]) + end)
      XCTAssertTrue(try read(db).isEmpty)
      try start.write(to: journal)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertNil(Journal.latest(in: Data(end.dropLast())))
      XCTAssertNil(Journal.latest(in: Data("{\"type\":\"event_msg\"}\n".utf8)))
    }

    func testRosterDoesNotReviveAndNewStartUsesOwnData() throws {
      seed(state, "UPDATE threads SET created_at=100")
      seed(history, "UPDATE thread_turns SET status='completed'")
      seed(
        roster,
        "CREATE TABLE active_chat_turns(thread_id,observed_at_ms); INSERT INTO active_chat_turns VALUES ('\(id)',990000)"
      )
      let db = try CodexReader(root: root)
      XCTAssertTrue(try read(db).isEmpty)
      try event("task_started", 11, other).write(to: journal)
      XCTAssertEqual(try read(db).first?.start, 1000)
      XCTAssertEqual(try read(db, now: 1001).first?.start, 1000)
      seed(history, "INSERT INTO thread_turns VALUES ('\(id)','\(other)',999,'inProgress',12)")
      XCTAssertEqual(try read(db, now: 1002).first?.start, 999)
    }

    func testIndexedStartTracksCurrentTurnOnAnOlderThread() throws {
      seed(state, "UPDATE threads SET created_at=100")
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).first?.start, 980)
      seed(history, "INSERT INTO thread_turns VALUES ('\(id)','\(other)',1002,'inProgress',11)")
      XCTAssertEqual(try read(db, now: 1003).first?.start, 1002)
      seed(state, "UPDATE threads SET updated_at=1004")
      XCTAssertEqual(try read(db, now: 1004).first?.start, 1002)
    }

    func testUnidentifiedJournalStartUsesIndependentFallbackForEachOrdinal() throws {
      seed(state, "UPDATE threads SET created_at=100")
      let first = event("task_started", 11, "unidentified")
      try first.write(to: journal)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).first?.start, 1000)
      XCTAssertEqual(try read(db, now: 1002).first?.start, 1000)
      try (first + event("task_started", 12, "unidentified")).write(to: journal, options: .atomic)
      XCTAssertEqual(try read(db, now: 1003).first?.start, 1003)
    }

    func testJournalUsesValidTurnTimestampsBeforeIndexing() throws {
      seed(state, "UPDATE threads SET created_at=100")
      func start(_ n: Int, payloadTime: String, recordedAt: String) throws {
        let line = """
          {"type":"event_msg","ordinal":\(n),"timestamp":\(recordedAt),"payload":{"type":"task_started","started_at":\(payloadTime),"turn_id":"\(other)"}}
          """
        try Data((line + "\n").utf8).write(to: journal, options: .atomic)
      }
      let db = try CodexReader(root: root)
      try start(11, payloadTime: "992", recordedAt: #""1970-01-01T00:16:35.987Z""#)
      XCTAssertEqual(try read(db).first?.start, 992)
      try start(12, payloadTime: #""invalid""#, recordedAt: #""1970-01-01T00:16:35.987Z""#)
      XCTAssertEqual(try read(db).first?.start, 995)
      try start(13, payloadTime: "2000", recordedAt: #""1970-01-01T00:16:36Z""#)
      XCTAssertEqual(try read(db).first?.start, 996)
      try event("task_complete", 14, other).write(to: journal, options: .atomic)
      XCTAssertTrue(try read(db).isEmpty)
      try start(15, payloadTime: "{}", recordedAt: "false")
      XCTAssertEqual(try read(db, now: 1001).first?.start, 1001)
    }

    func testRosterFallbackRetainsStartUntilActivityEnds() throws {
      seed(history, "DELETE FROM thread_turns")
      seed(
        roster,
        "CREATE TABLE active_chat_turns(thread_id,observed_at_ms); INSERT INTO active_chat_turns VALUES ('\(id)',990000)"
      )
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).first?.start, 990)
      seed(roster, "UPDATE active_chat_turns SET observed_at_ms=1001000")
      XCTAssertEqual(try read(db, now: 1002).first?.start, 990)
      seed(roster, "DELETE FROM active_chat_turns")
      XCTAssertTrue(try read(db, now: 1003).isEmpty)
      seed(roster, "INSERT INTO active_chat_turns VALUES ('\(id)',910000)")
      XCTAssertEqual(try read(db, now: 1004).first?.start, 1004)
    }

    func testSnapshotRetriesWhenWriterAdvances() throws {
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        if count == 1 { self.seed(self.history, "UPDATE thread_turns SET status='completed'") }
      }
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertEqual(count, 2)
      db.cycleBudget = 0
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
    }

    func testReadOnlyLockReleaseAndBadRoster() throws {
      let db = try CodexReader(root: root)
      seed(roster, "CREATE TABLE previous(x)")
      var writer: OpaquePointer?
      XCTAssertEqual(sqlite3_open(root.appendingPathComponent(history).path, &writer), SQLITE_OK)
      defer { sqlite3_close(writer) }
      XCTAssertEqual(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
      let start = Deadline.time
      XCTAssertThrowsError(try read(db))
      XCTAssertLessThan(Deadline.time - start, 2)
      XCTAssertEqual(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertTrue(db.unavailable.contains(roster))
      seed(roster, "CREATE TABLE active_chat_turns(thread_id,observed_at_ms)")
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertTrue(db.unavailable.isEmpty)
    }

    func testLateDeepReadAndMillisecondStart() throws {
      let db = try CodexReader(root: root)
      let ms = 1_700_000_000_000
      seed(state, "UPDATE threads SET updated_at=1700000010")
      seed(history, "UPDATE thread_turns SET started_at=\(ms)")
      try (event("task_started", 11, other) + Data(repeating: 32, count: 270000) + Data([10]))
        .write(to: journal)
      let first = try db.sessions(now: 1_700_000_020, settings: Settings())
      XCTAssertEqual(first.first?.start, 1_700_000_000)
      seed(history, "UPDATE thread_turns SET status='completed'")
      let next = try db.sessions(now: 1_700_000_021, settings: Settings())
      XCTAssertEqual(next.first?.start, 1_700_000_021)
      XCTAssertGreaterThan(db.readBytes, 256 * 1024)
    }

    func testPaginationAndLargeRoster() throws {
      seed(roster, "CREATE TABLE active_chat_turns(thread_id,observed_at_ms)")
      let ids = (0..<260).map { _ in UUID().uuidString }
      seed(
        state,
        "INSERT INTO threads VALUES "
          + ids.map { "('\($0)','','',1,'cli',0,1,'')" }.joined(separator: ","))
      seed(
        roster,
        "INSERT INTO active_chat_turns VALUES "
          + ids.map { "('\($0)',990000)" }.joined(separator: ","))
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 261)
      XCTAssertFalse(db.partial)
      seed(state, "UPDATE threads SET updated_at=999")
      seed(history, "CREATE INDEX by_thread ON thread_turns(thread_id,rollout_ordinal)")
      XCTAssertEqual(try read(db).count, 261)
      XCTAssertLessThan(db.statements, 550)
    }

    func testSymlinkRefusedEvenIfTargetIsReadable() throws {
      let source = root.appendingPathComponent("different-\(id).jsonl")
      try event("task_complete", 11, id).write(to: source)
      try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: source)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertEqual(db.readBytes, 0)
    }
  }
#endif
