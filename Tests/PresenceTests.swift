import Foundation
import XCTest

@testable import CodexPresence

final class PresenceTests: XCTestCase {
  let a = Agent(
    model: "gpt-6.3-astra", effort: "medium", action: "Thinking", start: 20, updated: 25)
  let b = Agent(
    model: "gpt-6.2-sol", effort: "max", action: "Running tests", start: 15, updated: 30,
    child: true)
  let c = Agent(
    model: "gpt-6.3-astra", effort: "xhigh", action: "Writing code", start: 20, updated: 31,
    child: true)

  func testRanksWholeAgentPairs() {
    var t = AgentTracker()
    let card = t.update([a, b, c], settings: Settings(), now: 35, total: 0)
    XCTAssertEqual(card?.details, "Orchestrating 3 agents")
    XCTAssertEqual(card?.model, "GPT-6.3 Astra · Extra High")
    XCTAssertEqual(card?.start, 15)
    XCTAssertEqual(
      t.update([a, b], settings: Settings(priority: [b.model]), now: 40, total: 0)?.model,
      "GPT-6.2 Sol · Max")
  }
  func testTimerAndIdle() {
    var t = AgentTracker()
    let settings = Settings(idleSeconds: 60)
    XCTAssertNil(t.update([], settings: settings, now: 21, total: 0))
    XCTAssertEqual(t.update([a], settings: settings, now: 22, total: 0)?.start, 20)
    XCTAssertEqual(t.update([b], settings: settings, now: 28, total: 0)?.start, 15)
    XCTAssertEqual(t.update([], settings: settings, now: 29, total: 0)?.details, "Awaiting input")
    XCTAssertNil(t.update([], settings: settings, now: 89, total: 0))
  }
  func testLateCloudArrivalAndCompletion() {
    var tracker = AgentTracker()
    let settings = Settings(activityType: .playing)
    let cloud = Agent(
      model: "", effort: "", action: "Working in the cloud", start: 1_700_000_000,
      updated: 1_700_144_000)
    let local = Agent(
      model: a.model, effort: a.effort, action: a.action, start: 1_700_140_000,
      updated: 1_700_144_000)
    let now = 1_700_144_100
    XCTAssertEqual(
      tracker.update([local], settings: settings, now: now, total: 0)?.start, local.start)
    let card = tracker.update([local, cloud], settings: settings, now: now + 5, total: 0)
    XCTAssertEqual(card?.start, cloud.start)
    XCTAssertEqual(card?.type.code, 0)
    XCTAssertEqual(
      tracker.update([], settings: settings, now: now + 10, total: 0)?.start, cloud.start)
    XCTAssertEqual(
      tracker.update([local], settings: settings, now: now + 15, total: 0)?.start, local.start)
  }
  func testCloudRestartAndAmbiguity() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var first = try CloudStarts(path: url)
    XCTAssertEqual(try first.resolve(["abc"], now: 100, save: true), [100])
    defer { try! FileManager.default.removeItem(at: url) }
    var restored = try CloudStarts(path: url)
    XCTAssertEqual(try restored.resolve(["abc"], now: 200, save: false), [100])
    XCTAssertEqual(try restored.resolve(["abc", "abc"], now: 200, save: false), [200, 200])
    XCTAssertEqual(try restored.resolve(["abc"], now: 300, save: false), [100])
  }
  func testGoals() {
    var t = AgentTracker()
    var g = a
    g.goal = true
    XCTAssertEqual(
      t.update([g], settings: Settings(), now: 42, total: 0)?.details, "Working autonomously")
  }
  func testBounds() {
    XCTAssertNil(TokenCounter.badge(9_999_999_999))
    XCTAssertEqual(TokenCounter.badge(10_000_000_000), "silver")
    XCTAssertEqual(TokenCounter.badge(100_000_000_000), "black")
    XCTAssertEqual(TokenCounter.badge(1_000_000_000_000), "blue")
    XCTAssertEqual(TokenCounter.tooltip(99_999_999_999), "99.99B tokens processed · Lifetime")
  }
  func testNoDoubleCounting() throws {
    let response = Data(
      #"{"id":2,"result":{"summary":{"lifetimeTokens":28769123456},"dailyUsageBuckets":[{"tokens":28769123456}]}}"#
        .utf8)
    let total = try TokenCounter.lifetime(response)
    XCTAssertEqual(total, 28_769_123_456)
    XCTAssertEqual(TokenCounter.tooltip(total), "28.77B tokens processed · Lifetime")
    for value in ["null", "-1", "true", "1.5"] {
      let invalid = Data(#"{"id":2,"result":{"summary":{"lifetimeTokens":\#(value)}}}"#.utf8)
      XCTAssertThrowsError(try TokenCounter.lifetime(invalid))
    }
    XCTAssertThrowsError(try TokenCounter.lifetime(Data(#"{"id":2,"error":{"code":-1}}"#.utf8)))
  }

  func testAccountCacheAndSixHourSchedule() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var counter = TokenCounter(cache: url)
    try counter.refresh(now: 100) { 21_000_000_000 }
    defer { try! FileManager.default.removeItem(at: url) }
    try counter.refresh(now: 21699) {
      XCTFail("early read")
      return 0
    }
    XCTAssertEqual(counter.source, "account")
    try counter.refresh(now: 21700) { throw TokenCounter.Failure.timeout }
    XCTAssertEqual(counter.source, "cached")
    XCTAssertEqual(counter.snapshot?.total, 21_000_000_000)
    try counter.refresh(now: 21701) {
      XCTFail("retry loop")
      return 0
    }
    var restarted = TokenCounter(cache: url)
    try restarted.load()
    try restarted.refresh(now: 21710) { throw TokenCounter.Failure.unavailable }
    XCTAssertEqual(restarted.snapshot, counter.snapshot)
    try restarted.refresh(now: 43310) { 23_000_000_000 }
    XCTAssertEqual(restarted.snapshot?.total, 23_000_000_000)
    XCTAssertEqual(restarted.source, "account")
  }

  func testFirstOfflineLaunch() throws {
    var counter = TokenCounter()
    try counter.refresh(now: 100) { throw TokenCounter.Failure.unavailable }
    XCTAssertNil(counter.snapshot)
    XCTAssertEqual(counter.source, "unavailable")
  }
  func testPayloadPrivacy() throws {
    var t = AgentTracker()
    let unknown = Agent(
      model: "/private/repo", effort: "private", action: "Thinking", start: 20, updated: 25)
    let card = try XCTUnwrap(
      t.update([unknown], settings: Settings(showTokens: false), now: 40, total: 20_000_000_000))
    let encoded = String(
      decoding: try JSONSerialization.data(withJSONObject: card.payload), as: UTF8.self)
    XCTAssertFalse(encoded.contains("private"))
    XCTAssertFalse(encoded.contains("small_"))
    XCTAssertEqual(card.type.code, 3)
    XCTAssertEqual(card.model, "Codex")
    XCTAssertTrue(encoded.contains("codex_square"))
  }
  func testOpenDesktopRetainsSessionUntilQuit() {
    var tracker = AgentTracker()
    let open = Settings().forDesktop(running: true, hasWork: false)
    XCTAssertNil(tracker.update([], settings: open, now: 10, total: 0))
    let card = tracker.update([a], settings: open, now: 25, total: 0)
    let paused = tracker.update([], settings: open, now: 7200, total: 0)
    XCTAssertEqual(paused?.details, "Awaiting input")
    XCTAssertEqual(paused?.start, card?.start)
    let closed = Settings().forDesktop(running: false, hasWork: false)
    XCTAssertNil(tracker.update([], settings: closed, now: 7205, total: 0))
    XCTAssertNotNil(tracker.update([a], settings: closed, now: 7210, total: 0))
    XCTAssertEqual(
      Settings(idleSeconds: 30).forDesktop(running: true, hasWork: false).idleSeconds, 30)
  }

  func testHeartbeat() {
    XCTAssertEqual(Settings(refreshSeconds: 1).refreshInterval(active: true), 10)
    XCTAssertEqual(Settings(refreshSeconds: 10).refreshInterval(active: false), 45)
  }
  func testConfig() throws {
    let config = try JSONDecoder().decode(
      Settings.self, from: Data(#"{"activityType":"listening"}"#.utf8))
    XCTAssertEqual(config.activityType?.code, 2)
    XCTAssertThrowsError(
      try JSONDecoder().decode(Settings.self, from: Data(#"{"activityType":"custom"}"#.utf8)))
  }
}

#if os(macOS)
  import SQLite3
  final class LocalReaderTests: XCTestCase {
    func testThreadsWithChildrenAndStaleOrCompletedTurns() throws {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
      defer { try! FileManager.default.removeItem(at: path) }
      func seed(_ file: String, _ sql: String) {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.appendingPathComponent(file).path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
      }
      let ids = (0..<5).map { _ in UUID().uuidString }
      let rows = ids.enumerated().map { n, id in
        "('\(id)','gpt-6.3-astra','high',\(n == 2 ? 40 : 490),'cli',\(n == 4 ? 1 : 0),100)"
      }
      seed(
        "state_5.sqlite",
        """
        CREATE TABLE threads(id,model,reasoning_effort,updated_at,source,archived,created_at);
        CREATE TABLE thread_spawn_edges(parent_thread_id,child_thread_id);
        INSERT INTO threads VALUES \(rows.joined(separator:","));
        INSERT INTO thread_spawn_edges VALUES ('\(ids[0])','\(ids[1])');
        """)
      let turns = ids.map { "('\($0)','\($0)',410,'inProgress',1)" }
      seed(
        "thread_history_1.sqlite",
        """
        CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal);
        CREATE TABLE thread_items(thread_id,turn_id,rollout_ordinal,item_type,item_json);
        INSERT INTO thread_turns VALUES \(turns.joined(separator:","));
        INSERT INTO thread_turns VALUES ('\(ids[3])','\(UUID().uuidString)',420,'completed',2);
        INSERT INTO thread_items VALUES ('\(ids[1])','\(ids[1])',1,'commandExecution','{"command":"swift test privateProject"}');
        """)
      seed(
        "goals_1.sqlite",
        """
        CREATE TABLE thread_goals(thread_id,status);
        INSERT INTO thread_goals VALUES ('\(ids[0])','active');
        """)
      let db = try CodexReader(root: path)
      let active = try db.sessions(now: 500, settings: Settings())
      XCTAssertEqual(active.count, 2)
      XCTAssertEqual(active.map(\.start), [410, 410])
      XCTAssertEqual(active.filter(\.child).map(\.action), ["Running tests"])
      XCTAssertEqual(active.filter(\.goal).count, 1)
      seed(
        "thread_history_1.sqlite",
        """
        DELETE FROM thread_turns WHERE thread_id='\(ids[1])';
        ALTER TABLE thread_items ADD COLUMN created_at_ms;
        INSERT INTO thread_items VALUES ('\(ids[0])','\(ids[0])',2,'subAgentActivity',
          '{"agentThreadId":"\(ids[1])","kind":"started"}',453002);
        """)
      let provisional = try db.sessions(now: 501, settings: Settings())
      XCTAssertEqual(provisional.filter(\.child).map(\.start), [453])
    }
  }
#endif

final class CloudTests: XCTestCase {
  func testIdleSampling() {
    XCTAssertEqual(CloudPolicy.interval(localActive: false, remote: 0), 180)
    XCTAssertEqual(CloudPolicy.interval(localActive: false, remote: 1), 60)
    XCTAssertEqual(CloudPolicy.interval(localActive: true, remote: 0), 60)
    XCTAssertNil(CloudPolicy.parse(Data("Loading Working".utf8)))
  }

  func testCloudOnly() {
    let screen =
      "\u{1B}[6;5H○\u{1B}[6;7H☁️\u{1B}[6;9HWorking\u{1B}[7;3H\u{1B}[2m    Ready  "
      + "\u{1B}[10;5H●\u{1B}[10;7H☁️\u{1B}[10;9HPrivate\u{1B}[11;3H    Working  "
      + "\u{1B}[12;5H● Local\u{1B}[13;3H    Working  "
    XCTAssertEqual(CloudRows.count(screen), 1)
    XCTAssertEqual(CloudRows.visible(screen), ["Private"])
    XCTAssertEqual(
      CloudPolicy.parse(Data((String(repeating: "loading", count: 10000) + screen).utf8)), 1)
    XCTAssertEqual(CloudRows.count(screen + screen), 1)
    XCTAssertNil(CloudRows.count("Working"))
    XCTAssertEqual(
      CloudRows.count(screen.replacingOccurrences(of: "    Working", with: "    Ready")), 0)
  }
}
