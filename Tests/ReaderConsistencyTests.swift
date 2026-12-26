#if os(macOS)
  import Foundation
  import XCTest
  @testable import CodexPresence

  extension ReaderRecoveryTests {
    private func addSecondThread() {
      seed(state, "INSERT INTO threads VALUES ('\(other)','gpt-5.5','high',985,'cli',0,500,'')")
      seed(history, "INSERT INTO thread_turns VALUES ('\(other)','\(other)',980,'inProgress',10)")
    }

    private func addGoal() {
      seed(
        goals,
        "CREATE TABLE thread_goals(thread_id,status); INSERT INTO thread_goals VALUES ('\(id)','active')"
      )
    }

    func testOutsizeMetadataIsLocalToOneField() throws {
      addSecondThread()
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 2)
      for field in ["model", "reasoning_effort", "rollout_path", "created_at"] {
        seed(state, "UPDATE threads SET \(field)=printf('%05000d',1) WHERE id='\(id)'")
        let agents = try read(db)
        XCTAssertEqual(agents.map(\.label).sorted(), ["Codex", "GPT-5.5 · High"])
        XCTAssertFalse(db.partial)
      }
      seed(history, "UPDATE thread_turns SET turn_id=printf('%05000d',1) WHERE thread_id='\(id)'")
      XCTAssertEqual(try read(db).map(\.action), ["Thinking", "Thinking"])
      let raw = try DB(root.appendingPathComponent(state))
      XCTAssertThrowsError(try raw.query("SELECT printf('%05000d',1)"))
    }

    func testMixedUnitsShareOneTimeWindowAndRanking() throws {
      let db = try CodexReader(root: root)
      let now = 1_700_000_000
      func current() throws -> [Agent] {
        try db.sessions(now: now, settings: Settings(staleSeconds: 300))
      }
      for time in [now - 900, now - 301, now + 1, now + 900, 0, -1] {
        for scale in [1, 1000] {
          seed(state, "UPDATE threads SET updated_at=\(time * scale)")
          XCTAssertTrue(try current().isEmpty)
        }
      }
      addSecondThread()
      seed(
        state,
        """
        CREATE INDEX by_date ON threads(archived,updated_at DESC,id);
        UPDATE threads SET updated_at=\((now - 300) * 1000 + 800),created_at=\((now - 360) * 1000);
        UPDATE threads SET updated_at=\(now - 1) WHERE id='\(other)';
        """)
      seed(history, "UPDATE thread_turns SET started_at=\((now - 350) * 1000 + 500)")
      seed(history, "UPDATE thread_turns SET started_at=\(now - 10) WHERE thread_id='\(other)'")
      let agents = try current()
      XCTAssertEqual(agents.map(\.updated), [now - 1, now - 300])
      XCTAssertEqual(agents.map(\.start), [now - 10, now - 350])
      seed(state, "UPDATE threads SET updated_at=\(now * 1000 + 999)")
      XCTAssertEqual(try current().map(\.updated), [now, now])
    }

    func testOptionalCommitBetweenSelectionAndPresentation() throws {
      addGoal()
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        if count == 1 { self.seed(self.goals, "UPDATE thread_goals SET status='done'") }
      }
      XCTAssertEqual(try read(db).first?.goal, false)
      XCTAssertEqual(count, 2)
      XCTAssertFalse(db.partial)
    }

    func testContinuousGoalChangesDropOnlyTheUnconfirmedLabel() throws {
      addGoal()
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        self.seed(self.goals, "INSERT INTO thread_goals VALUES ('\(self.other)','done')")
      }
      XCTAssertEqual(try read(db).first?.goal, false)
      XCTAssertEqual(count, 2)
      XCTAssertTrue(db.unavailable.contains(goals))
      XCTAssertFalse(db.partial)
      db.afterSelection = nil
      XCTAssertEqual(try read(db).first?.goal, true)
    }

    func testOptionalReplacementAndLateCreation() throws {
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        if count == 1 { self.addGoal() }
      }
      XCTAssertEqual(try read(db).first?.goal, true)
      XCTAssertEqual(count, 2)
      seed("next.sqlite", "CREATE TABLE thread_goals(thread_id,status)")
      db.afterSelection = {
        count += 1
        if count == 3 {
          try Data(contentsOf: self.root.appendingPathComponent("next.sqlite")).write(
            to: self.root.appendingPathComponent(self.goals), options: .atomic)
        }
      }
      XCTAssertEqual(try read(db).first?.goal, false)
      XCTAssertEqual(count, 4)
    }

    func testLongSilentTurnRequiresCurrentDesktopGeneration() throws {
      seed(state, "UPDATE threads SET updated_at=50,created_at=25")
      seed(
        roster,
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        INSERT INTO active_chat_turns VALUES ('\(id)',900000);
        """)
      let db = try CodexReader(root: root)
      func desktop(_ launch: Int) throws -> [Agent] {
        try db.sessions(now: 7200, settings: Settings(), desktopLaunch: launch)
      }
      XCTAssertEqual(try desktop(900).map(\.start), [980])
      XCTAssertTrue(try desktop(901).isEmpty)
      seed(roster, "UPDATE active_chat_turns SET observed_at_ms=7201000")
      XCTAssertTrue(try desktop(901).isEmpty)
      seed(roster, "UPDATE active_chat_turns SET observed_at_ms=7100000")
      XCTAssertEqual(try desktop(901).map(\.start), [980])
      seed(history, "UPDATE thread_turns SET status='completed'")
      XCTAssertTrue(try desktop(901).isEmpty)
    }

    func testRosterRemovalDuringSelection() throws {
      seed(state, "UPDATE threads SET updated_at=10")
      seed(
        roster,
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        INSERT INTO active_chat_turns VALUES ('\(id)',990000);
        """)
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        if count == 1 { self.seed(self.roster, "DELETE FROM active_chat_turns") }
      }
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertEqual(count, 2)
    }

    func testContinuousMandatoryChangesYieldOnlyPartial() throws {
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        self.seed(self.state, "UPDATE threads SET updated_at=updated_at+1")
      }
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertTrue(db.partial)
      XCTAssertEqual(count, 2)
    }

    func testOptionalBackoffStopsAtAMinuteAndRepairsWakeImmediately() throws {
      seed(goals, "CREATE TABLE previous(x)")
      var tick: TimeInterval = 0
      let policy = OptionalSources(time: { tick })
      func sample() -> OptionalSources.Sample {
        policy.select(
          root.appendingPathComponent(goals), sql: "SELECT thread_id FROM thread_goals",
          values: [], deadline: .infinity)
      }
      for delay: TimeInterval in [10, 20, 40, 60, 60] {
        let failed = sample()
        XCTAssertTrue(failed.failed)
        XCTAssertFalse(failed.deferred)
        tick += delay - 1
        XCTAssertTrue(sample().deferred)
        tick += 1
      }
      XCTAssertFalse(sample().deferred)
      addGoal()
      let recovered = sample()
      XCTAssertFalse(recovered.failed)
      XCTAssertFalse(recovered.deferred)
      XCTAssertEqual(recovered.rows, [[id]])
    }

    func testRosterLimitSuppressesCountEvenDuringBackoff() throws {
      seed(
        roster,
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1025)
        INSERT INTO active_chat_turns SELECT printf('00000000-0000-4000-8000-%012d',i),990000 FROM n;
        """)
      let db = try CodexReader(root: root)
      for _ in 0..<2 {
        XCTAssertTrue(try read(db).isEmpty)
        XCTAssertTrue(db.partial)
        XCTAssertTrue(db.unavailable.contains(roster))
      }
      seed(roster, "DELETE FROM active_chat_turns")
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
      XCTAssertFalse(db.unavailable.contains(roster))
    }

    func testUnstableRosterRetainsOnlyIndependentlyActiveThreads() throws {
      addSecondThread()
      seed(state, "UPDATE threads SET updated_at=10 WHERE id='\(other)'")
      seed(
        roster,
        """
        CREATE TABLE active_chat_turns(thread_id,observed_at_ms);
        INSERT INTO active_chat_turns VALUES ('\(other)',990000);
        """)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 2)
      db.afterSelection = {
        self.seed(self.roster, "UPDATE active_chat_turns SET observed_at_ms=observed_at_ms+1")
      }
      XCTAssertEqual(try read(db).map(\.label), ["Codex"])
      XCTAssertTrue(db.unavailable.contains(roster))
      XCTAssertFalse(db.partial)
    }

    func testReplacedMandatoryFileWithinCycleRestartsSelection() throws {
      seed(
        "replacement.sqlite",
        """
        CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal);
        INSERT INTO thread_turns VALUES ('\(id)','\(id)',980,'completed',15);
        """)
      let db = try CodexReader(root: root)
      var count = 0
      db.afterSelection = {
        count += 1
        if count == 1 {
          try Data(contentsOf: self.root.appendingPathComponent("replacement.sqlite")).write(
            to: self.root.appendingPathComponent(self.history), options: .atomic)
        }
      }
      XCTAssertTrue(try read(db).isEmpty)
      XCTAssertFalse(db.partial)
      XCTAssertEqual(count, 2)
    }

    func testInvalidIdentifiersAndMissingDatesCannotHideOtherRows() throws {
      seed(
        state,
        """
        INSERT INTO threads VALUES ('\(other)'||char(0),'','',991,'cli',0,1,'');
        INSERT INTO threads VALUES (printf('%05000d',1),'','',991,'cli',0,1,'');
        INSERT INTO threads VALUES ('\(other)','','',NULL,'cli',0,1,'');
        """)
      let db = try CodexReader(root: root)
      XCTAssertEqual(try read(db).count, 1)
      XCTAssertFalse(db.partial)
      XCTAssertThrowsError(try db.sessions(now: .max, settings: Settings()))
      XCTAssertThrowsError(try db.sessions(now: .min, settings: Settings()))
    }

    func testBatchedSelectionMatchesIndexedOrderAndPairing() throws {
      let ids = (0..<140).map { _ in UUID().uuidString }
      seed(
        state,
        "INSERT INTO threads VALUES "
          + ids.map { "('\($0)','','',998,'cli',0,1,'')" }.joined(separator: ","))
      seed(
        history,
        ids.map {
          """
          INSERT INTO thread_turns VALUES ('\($0)','\(other)',989,'completed',9),
            ('\($0)','\($0)',979,'inProgress',10);
          INSERT INTO thread_items VALUES ('\($0)','\(other)',30,'fileChange',NULL),
            ('\($0)','\($0)',8,'webSearch',NULL),
            ('\($0)','\($0)',9,'commandExecution','{"command":"swift test"}');
          """
        }.joined(separator: "\n"))
      let db = try CodexReader(root: root)
      let first = try read(db)
      XCTAssertEqual(first.filter { $0.action == "Running tests" }.count, 140)
      XCTAssertEqual(first.count, 141)
      XCTAssertLessThan(db.statements, 30)
      seed(
        history,
        """
        CREATE INDEX by_turn ON thread_turns(thread_id,rollout_ordinal DESC);
        CREATE INDEX by_item ON thread_items(thread_id,turn_id,rollout_ordinal DESC);
        """)
      XCTAssertEqual(try read(db).map(\.action), first.map(\.action))
    }
  }
#endif
