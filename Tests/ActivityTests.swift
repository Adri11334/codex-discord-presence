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

  extension ActivityTests {
    func testLocalUpgradeRequiresTheExactWebSocketResponse() {
      // Public example from RFC 6455, section 1.3.
      let nonce = Data("the sample nonce".utf8).base64EncodedString()
      let headers =
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"
      XCTAssertTrue(LocalUpgrade.accepts(headers + "\r\n", nonce: nonce))
      XCTAssertFalse(LocalUpgrade.accepts(headers, nonce: "different"))
      XCTAssertFalse(LocalUpgrade.accepts(headers + "Upgrade: duplicate\r\n", nonce: nonce))
      XCTAssertFalse(
        LocalUpgrade.accepts(headers + "Sec-WebSocket-Extensions: x\r\n", nonce: nonce))
      XCTAssertFalse(LocalUpgrade.accepts("HTTP/1.1 200 OK\r\n", nonce: nonce))
    }

    func testLoadedAndActiveFlagsAreRestrictedToTheSameDaemon() throws {
      let ids = (0..<9).map { _ in UUID().uuidString }
      let loaded = try DaemonStatus.loaded(
        JSONSerialization.data(withJSONObject: ["result": ["data": ids]]))
      XCTAssertEqual(ids, loaded)
      let types = [
        "active", "active", "active", "active", "idle", "notLoaded", "systemError", "active",
        "other",
      ]
      let flags = [
        [], ["waitingOnUserInput"], ["waitingOnApproval"],
        ["waitingOnApproval", "waitingOnUserInput"], [], [], [], ["newFlag"], [],
      ]
      let rows = ids.indices.map { i -> [String: Any] in
        ["id": ids[i], "status": ["type": types[i], "activeFlags": flags[i]]]
      }
      let data = try JSONSerialization.data(withJSONObject: ["result": ["data": rows]])
      XCTAssertEqual(
        try DaemonStatus.phases(data, loaded: Set(loaded)),
        [ids[0]: .working, ids[1]: .input, ids[2]: .approval, ids[3]: .approval])
      XCTAssertThrowsError(try DaemonStatus.phases(data, loaded: [UUID().uuidString]))
      var wrong = Set(loaded)
      wrong.remove(ids[0])
      wrong.insert(UUID().uuidString)
      XCTAssertThrowsError(try DaemonStatus.phases(data, loaded: wrong))
      let duplicate = try JSONSerialization.data(withJSONObject: [
        "result": ["data": [rows[0], rows[0]]]
      ])
      XCTAssertThrowsError(try DaemonStatus.phases(duplicate, loaded: Set(ids)))
    }

    func testPartialOrMalformedRosterCannotInfluenceActivity() throws {
      let id = UUID().uuidString
      for ids in [["bad"], [id, id], (0...100).map { _ in UUID().uuidString }] {
        let data = try JSONSerialization.data(withJSONObject: ["result": ["data": ids]])
        XCTAssertThrowsError(try DaemonStatus.loaded(data))
      }
      let page = Data(#"{"result":{"data":[],"nextCursor":"more"}}"#.utf8)
      XCTAssertThrowsError(try DaemonStatus.loaded(page))
      XCTAssertThrowsError(try DaemonStatus.phases(page, loaded: []))
    }
  }

  extension ReaderRecoveryTests {
    func testOnlyPrivateLocalSocketCanBeConsulted() throws {
      XCTAssertNil(try LocalStatusSocket.endpoint(root: root))
      let folder = root.appendingPathComponent("app-server-control")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data().write(to: folder.appendingPathComponent("app-server-control.sock"))
      XCTAssertThrowsError(try LocalStatusSocket.endpoint(root: root))
    }

    @MainActor
    func testCurrentLocalFlagsAndCloudWorkHaveIndependentLifetimes() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch(),model='gpt-5.5'")
      let thread = id
      var phase: LocalPhase? = .working
      let runtime = try Runtime(
        root: root, folder: root,
        settings: Settings(showTokens: false, cloud: true, idleSeconds: 30),
        cloud: CloudReader { _, _ in CloudActivity(waiting: 1) },
        daemonRead: { _ in
          guard let phase else { throw RPCError.timeout }
          return [thread: phase]
        })
      XCTAssertEqual(try runtime.read(elapsed: 0, preview: true).card?.details, "Thinking")
      phase = .approval
      let approval = try runtime.read(elapsed: 5, preview: true)
      XCTAssertEqual(approval.card?.details, "Awaiting approval")
      XCTAssertEqual(approval.card?.model, "GPT-5.5")
      XCTAssertTrue(approval.summary.contains("localWaiting=1 localApprovals=1"))
      XCTAssertFalse(approval.working)
      phase = .input
      XCTAssertEqual(try runtime.read(elapsed: 10, preview: true).card?.details, "Awaiting input")
      phase = nil
      let lost = try runtime.read(elapsed: 15, preview: true)
      XCTAssertEqual(lost.card?.details, "Thinking")
      XCTAssertTrue(lost.summary.contains("degraded=local-status"))
      XCTAssertTrue(lost.summary.contains("localWaiting=unknown"))
      phase = .approval
      XCTAssertTrue(try runtime.read(elapsed: 20, preview: true).working)
      XCTAssertEqual(try runtime.read(elapsed: 75, preview: true).card?.details, nil)
    }

    @MainActor
    func testWaitingParentDoesNotHideWorkingChildrenOrCloudSessions() async throws {
      seed(
        state,
        """
        UPDATE threads SET updated_at=unixepoch(),model='gpt-5.5';
        INSERT INTO threads VALUES ('\(other)','gpt-6','',unixepoch(),'subagent',0,1,'');
        """)
      seed(history, "INSERT INTO thread_turns VALUES ('\(other)','\(other)',990,'inProgress',10)")
      let thread = id
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: true),
        cloud: CloudReader { _, _ in CloudActivity(working: ["synthetic-a", "synthetic-b"]) },
        daemonRead: { _ in [thread: .approval] })
      let preview = try runtime.read(elapsed: 0, preview: true)
      XCTAssertEqual(preview.card?.details, "Orchestrating 3 agents")
      XCTAssertTrue(preview.summary.contains("active=3 "))
      XCTAssertEqual(preview.card?.model, "GPT-6")
      XCTAssertTrue(preview.summary.contains("local=1 roots=0 children=1 cloud=2"))
      XCTAssertTrue(preview.summary.contains("localWaiting=1 localApprovals=1"))
    }
  }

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
