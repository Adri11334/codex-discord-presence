#if os(macOS)
  import Foundation
  import XCTest

  @testable import CodexPresence

  extension ReaderRecoveryTests {
    private func graph() {
      seed(
        state,
        """
        ALTER TABLE thread_spawn_edges ADD COLUMN parent_thread_id;
        ALTER TABLE thread_spawn_edges ADD COLUMN status;
        CREATE INDEX children ON thread_spawn_edges(parent_thread_id,status);
        """)
      seed(history, "ALTER TABLE thread_items ADD COLUMN created_at_ms")
    }

    private func child(
      _ thread: String, of parent: String, updated: Int = 990, began: Int? = 982,
      source: String = "cli", edge: String = "open"
    ) {
      seed(
        state,
        """
        INSERT INTO threads VALUES ('\(thread)','gpt-5.5','',\(updated),'\(source)',0,100,'');
        INSERT INTO thread_spawn_edges VALUES ('\(thread)','\(parent)','\(edge)');
        """)
      if let began {
        seed(
          history,
          "INSERT INTO thread_turns VALUES ('\(thread)','\(thread)',\(began),'inProgress',10)")
      }
    }

    private func report(
      _ kind: String, at time: Int, for agent: String, from parent: String, turn: String? = nil
    ) {
      let payload = #"{"agentThreadId":"\#(agent)","kind":"\#(kind)"}"#
      seed(
        history,
        """
        INSERT INTO thread_items VALUES
          ('\(parent)','\(turn ?? parent)',\(time),'subAgentActivity','\(payload)',\(time * 1000));
        """)
    }

    func testQuietNestedChildrenNeedALiveAncestorAndTheirOwnCurrentTurn() throws {
      graph()
      let grandchild = UUID().uuidString
      seed(history, "UPDATE thread_turns SET started_at=50")
      child(other, of: id, updated: 100, began: 90)
      child(grandchild, of: other, updated: 190, began: 150)
      child(UUID().uuidString, of: id, updated: 90, began: 40)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).map(\.child), [false, true, true])
      seed(history, "UPDATE thread_turns SET status='completed' WHERE thread_id='\(other)'")
      XCTAssertEqual(try read(db).map(\.child), [false, true])
      seed(history, "UPDATE thread_turns SET status='completed' WHERE thread_id='\(id)'")
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertFalse(db.partial)
    }

    func testQuietDescendantsUseDesktopLaunchAndDoNotResurrectAnOlderTurn() throws {
      graph()
      seed(state, "UPDATE threads SET updated_at=100")
      seed(history, "UPDATE thread_turns SET started_at=100")
      seed(
        roster,
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        INSERT INTO active_chat_turns VALUES ('\(id)',900000),('\(id)',900000);
        """)
      child(other, of: id, updated: 250, began: 200)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 2)
      XCTAssertTrue(try db.sessions(now: 1000, settings: Settings(), desktopLaunch: 901).isEmpty)
      seed(history, "UPDATE thread_turns SET started_at=901 WHERE thread_id='\(id)'")
      XCTAssertEqual(try read(db).map(\.child), [false])
    }

    func testOpenClosedAndArchivedEdgesAreNotProofOfWork() throws {
      graph()
      child(other, of: id)
      child(UUID().uuidString, of: id, began: nil)
      child(UUID().uuidString, of: id, edge: "closed")
      let archived = UUID().uuidString
      child(archived, of: other)
      seed(state, "UPDATE threads SET archived=1 WHERE id='\(archived)'")
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).filter(\.child).count, 1)
      for status in ["completed", "interrupted", "failed"] {
        seed(history, "UPDATE thread_turns SET status='\(status)' WHERE thread_id='\(other)'")
        XCTAssertEqual(try read(db).map(\.child), [false])
      }
    }

    func testInternalSourcesAndUnrelatedTextDoNotCreateChildren() throws {
      let db = try CodexReader(root: root)
      for source in [#"{"subagent":{"other":"guardian"}}"#, #"{"subagent":"compact"}"#] {
        seed(state, "UPDATE threads SET source='\(source)'")
        XCTAssertTrue(try read(db).isEmpty)
      }
      for source in ["subagent", #"{"subagent":{"thread_spawn":{"depth":2}}}"#] {
        seed(state, "UPDATE threads SET source='\(source)'")
        XCTAssertEqual(try read(db).map(\.child), [true])
      }
      for source in ["not-a-subagent", #"{"tag":"subagent"}"#, "{"] {
        seed(state, "UPDATE threads SET source='\(source)'")
        XCTAssertEqual(try read(db).map(\.child), [false])
      }
    }

    func testDuplicatedSignalsAndInteractionsNeverMultiplyOrReviveAnAgent() throws {
      graph()
      child(other, of: id, began: nil)
      report("interacted", at: 982, for: other, from: id)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 1)
      report("started", at: 983, for: other, from: id)
      report("started", at: 984, for: other, from: id)
      report("interacted", at: 985, for: other, from: id)
      XCTAssertEqual(try read(db).count, 2)
      report("completed", at: 986, for: other, from: id)
      report("interacted", at: 987, for: other, from: id)
      XCTAssertEqual(try read(db).count, 1)
      report("started", at: 990, for: other, from: id, turn: UUID().uuidString)
      report("started", at: 2001, for: other, from: id)
      XCTAssertEqual(try read(db).count, 1)
    }

    func testTerminalReportIsScopedToEdgeAndDoesNotMaskANewStart() throws {
      graph()
      child(other, of: id)
      let unrelated = UUID().uuidString
      child(unrelated, of: id)
      let db = try CodexReader(root: root)
      report("completed", at: 990, for: other, from: unrelated)
      XCTAssertEqual(try read(db).count, 3)
      report("interrupted", at: 989, for: other, from: id)
      XCTAssertEqual(try read(db).count, 2)
      seed(
        history,
        "INSERT INTO thread_turns VALUES ('\(other)','\(UUID().uuidString)',995,'inProgress',12)")
      XCTAssertEqual(try read(db).count, 3)
    }

    func testTerminalEvidenceOutlivesParentTurnEvenAfterRestart() throws {
      graph()
      child(other, of: id)
      report("completed", at: 990, for: other, from: id)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 1)
      seed(
        history,
        "INSERT INTO thread_turns VALUES ('\(id)','\(UUID().uuidString)',995,'inProgress',40)")
      XCTAssertEqual(try read(db).count, 1)
      seed(state, "UPDATE threads SET updated_at=50 WHERE id='\(id)'")
      XCTAssertTrue(try read(CodexReader(root: root)).isEmpty)
    }

    func testCrossingTheQuietWindowDoesNotChangeTheAncestorStartConstraint() throws {
      graph()
      seed(history, "UPDATE thread_turns SET started_at=50")
      child(other, of: id, updated: 705, began: 500)
      child(UUID().uuidString, of: other, updated: 410, began: 400)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 2)
      XCTAssertEqual(try db.sessions(now: 1006, settings: Settings()).count, 2)
    }

    func testOlderCollabStatesAreScopedToTheSender() throws {
      graph()
      child(other, of: id)
      let db = try CodexReader(root: root)
      func collab(_ sender: String, _ status: String, _ ordinal: Int) {
        let payload = """
          {"senderThreadId":"\(sender)", "agentsStates":{"\(other)":{"status":"\(status)"}}}
          """
        seed(
          history,
          """
          INSERT INTO thread_items VALUES
            ('\(id)','\(id)',\(ordinal),'collabAgentToolCall','\(payload)',990000);
          """)
      }
      collab(other, "completed", 11)
      collab(id, "running", 12)
      XCTAssertEqual(try read(db).count, 2)
      collab(id, "shutdown", 13)
      XCTAssertEqual(try read(db).map(\.action), ["Coordinating agents"])
      collab(id, "notFound", 14)
      XCTAssertEqual(try read(db).count, 1)
      collab(id, "pendingInit", 15)
      XCTAssertEqual(try read(db).count, 1)
      seed(
        history,
        """
        INSERT INTO thread_items VALUES ('\(id)','\(id)',16,'subAgentActivity','{',991000);
        INSERT INTO thread_items VALUES ('\(id)','\(id)',17,'collabAgentToolCall','{}',991000);
        """)
      XCTAssertEqual(try read(db).count, 1)
    }

    func testCycleAndDuplicateEdgesAreBounded() throws {
      graph()
      child(other, of: id)
      seed(
        state,
        """
        INSERT INTO thread_spawn_edges VALUES ('\(other)','\(id)','open'),('\(id)','\(other)','open');
        """)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 2)
      XCTAssertFalse(db.partial)
    }

    func testRetiredOrClosedBranchesCannotExhaustTheLiveCandidateBudget() throws {
      graph()
      let edges = (0..<1024).map { _ in "('\(UUID().uuidString)','\(id)','closed')" }
      seed(state, "INSERT INTO thread_spawn_edges VALUES " + edges.joined(separator: ","))
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
      seed(history, "UPDATE thread_turns SET status='completed'")
      seed(state, "UPDATE thread_spawn_edges SET status='open'")
      seed(state, "INSERT INTO threads VALUES ('\(other)','','',998,'cli',0,1,'')")
      seed(history, "INSERT INTO thread_turns VALUES ('\(other)','\(other)',996,'inProgress',10)")
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
    }

    func testCollabResultDateAndUpdateOrderRetainMilliseconds() throws {
      graph()
      let epoch = 1_700_000_000
      child(other, of: id, began: epoch * 1000 + 500)
      seed(state, "UPDATE threads SET updated_at=\(epoch)")
      let terminal = """
        {"senderThreadId":"\(id)","agentsStates":{"\(other)":{"status":"completed"}}}
        """
      let start = #"{"agentThreadId":"\#(other)","kind":"started"}"#
      seed(
        history,
        """
        ALTER TABLE thread_items ADD COLUMN completed_at_ms;
        ALTER TABLE thread_items ADD COLUMN updated_at_ordinal;
        INSERT INTO thread_items VALUES
          ('\(id)','\(id)',13,'subAgentActivity','\(start)',\(epoch * 1000 + 500),NULL,13),
          ('\(id)','\(id)',11,'collabAgentToolCall','\(terminal)',\(epoch * 1000 - 20),
           \(epoch * 1000 + 520),14);
        """)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try db.sessions(now: epoch + 1, settings: Settings()).count, 1)
      seed(
        history,
        "UPDATE thread_turns SET started_at=\(epoch * 1000 + 530) WHERE thread_id='\(other)'")
      XCTAssertEqual(try db.sessions(now: epoch + 1, settings: Settings()).count, 2)
    }

    func testTooManyDescendantsSuppressIncompleteCount() throws {
      graph()
      let edges = (0..<1024).map { _ in "('\(UUID().uuidString)','\(id)','open')" }
      seed(state, "INSERT INTO thread_spawn_edges VALUES " + edges.joined(separator: ","))
      let db = try CodexReader(root: root)
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
    }
  }
#endif
