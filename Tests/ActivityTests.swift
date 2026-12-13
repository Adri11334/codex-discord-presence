import Foundation
import XCTest

@testable import CodexPresence

final class ActivityTests: XCTestCase {
  func testCloudRepaintAndIncompleteFrames() {
    let a = "\u{1B}[3;5H☁️\u{1B}[3;9HA\u{1B}[4;3HWorking"
    let b = "\u{1B}[6;5H☁️\u{1B}[6;9HB\u{1B}[7;3H"
    XCTAssertNil(CloudRows.visible(a + b))
    let screen = a + b + "Working"
    XCTAssertEqual(CloudRows.visible(screen), ["A", "B"])
    XCTAssertEqual(CloudRows.visible(screen + "\u{1B}[4;3HReady"), ["B"])
    XCTAssertEqual(CloudRows.visible(screen + "\u{1B}[2J" + a), ["A"])
  }

  func testOutageExpiresButConfirmedZeroIsImmediate() {
    var snapshot = CloudSnapshot()
    snapshot.record(["a", "b"], now: 100)
    snapshot.record(nil, now: 160)
    XCTAssertEqual(snapshot.current(now: 220), ["a", "b"])
    XCTAssertNil(snapshot.current(now: 251))
    snapshot.record(["a"], now: 260)
    snapshot.record([], now: 320)
    XCTAssertEqual(snapshot.current(now: 320), [])
  }
}

#if os(macOS)
  import SQLite3
  final class LocalActivityTests: XCTestCase {
    func testDiscordEcho() throws {
      let details = "Orchestrating 6 agents"
      XCTAssertTrue(try DiscordIPC.verifyDetails(details, echoed: details))
      XCTAssertFalse(try DiscordIPC.verifyDetails(details, echoed: nil))
      XCTAssertThrowsError(try DiscordIPC.verifyDetails(details, echoed: "Orchestrating 3 agents"))
    }

    func testRosterAndIncrementalLifecycle() throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent("sqlite"), withIntermediateDirectories: true)
      defer { try! FileManager.default.removeItem(at: root) }
      func seed(_ path: String, _ sql: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent(path).path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
      }
      let id = UUID().uuidString
      let child = UUID().uuidString
      let file = root.appendingPathComponent("rollout-\(child).jsonl")
      seed(
        "state_5.sqlite",
        """
        CREATE TABLE threads(id,model,reasoning_effort,updated_at,source,archived,created_at,rollout_path);
        CREATE TABLE thread_spawn_edges(child_thread_id);
        INSERT INTO threads VALUES ('\(id)','','',1,'cli',0,1,''),('\(child)','','',990,'subagent',0,980,'\(file.path)');
        """)
      seed(
        "sqlite/codex.db",
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        INSERT INTO active_chat_turns VALUES ('\(id)',990000),('\(id)',990000),('\(child)',990000);
        """)
      seed(
        "thread_history_1.sqlite",
        """
        CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal);
        CREATE TABLE thread_items(thread_id,turn_id,rollout_ordinal,item_type,item_json);
        INSERT INTO thread_turns VALUES ('\(child)','\(child)',980,'interrupted',5);
        """)
      func event(_ n: Int, _ type: String) -> Data {
        Data(
          #"{"ordinal":\#(n),"type":"event_msg","payload":{"type":"\#(type)","turn_id":"\#(child)"}}"#
            .utf8)
      }
      try (event(6, "task_started") + Data([10])).write(to: file)
      let reader = try CodexReader(root: root)
      func agents(_ launch: Int) throws -> [Agent] {
        try reader.sessions(now: 1000, settings: Settings(), desktopLaunch: launch)
      }
      XCTAssertEqual(try agents(900).count, 2)
      XCTAssertEqual(try agents(991).map(\.child), [true])
      let output = try FileHandle(forWritingTo: file)
      defer { output.closeFile() }
      try output.seekToEnd()
      try output.write(contentsOf: event(7, "task_complete"))
      XCTAssertEqual(try agents(900).count, 2)
      try output.write(contentsOf: Data([10]))
      XCTAssertEqual(try agents(900).map(\.child), [false])
      seed(
        "thread_history_1.sqlite",
        "INSERT INTO thread_turns VALUES ('\(child)','\(child)',995,'inProgress',8)")
      XCTAssertEqual(try agents(900).count, 2)
      try output.write(contentsOf: event(9, "turn_aborted") + Data([10]))
      XCTAssertEqual(try agents(900).map(\.child), [false])
    }
  }
#endif
