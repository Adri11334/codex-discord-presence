import Foundation

extension Settings {
  // A nil timeout follows the app lifecycle. Explicit timeouts remain available for CLI users.
  func forDesktop(running: Bool, hasWork: Bool) -> Settings {
    var resolved = self
    if idleSeconds == nil {
      resolved.idleSeconds = running ? Int.max : (hasWork ? 300 : 0)
    }
    return resolved
  }
}

#if os(macOS)
  final class CodexReader {
    private let root: URL
    private let activity: SessionActivity
    private let optional = OptionalSources()
    private(set) var partial = false
    private(set) var unavailable = Set<String>()
    private(set) var statements = 0
    var readBytes: Int { activity.journal.bytesRead }
    var cycleBudget = 2.0
    var byteBudget = 32 * 1024 * 1024
    var afterSelection: (() throws -> Void)?

    init(root: URL) throws {
      self.root = root
      activity = SessionActivity(root: root)
    }

    func sessions(
      now: Int, settings: Settings, desktopLaunch: Int? = nil, daemon: DaemonStatus.Activity = [:],
      livePolling: Bool = false, refreshTime: (() -> Int)? = nil
    ) throws -> [Agent] {
      guard (0..<100_000_000_000).contains(now) else { throw DatabaseError.invalidValue }
      let deadline = ProcessInfo.processInfo.systemUptime + cycleBudget
      activity.journal.begin()
      activity.journal.limit = byteBudget
      activity.journal.deadline = deadline
      partial = false
      statements = 0
      var result = [Agent]()
      // Reopen both stores on contention. All attempts share the time and journal budgets.
      let retries = livePolling ? 5 : 1
      for attempt in 0...retries {
        do {
          unavailable.removeAll()
          result = try read(
            now: now, settings: settings, launch: desktopLaunch, deadline: deadline,
            finalAttempt: attempt >= 1, daemon: daemon, refreshTime: refreshTime)
          break
        } catch DatabaseError.changed where attempt < retries {
          continue
        } catch DatabaseError.changed, DatabaseError.budget {
          partial = true
          break
        }
      }
      return result
    }

    private func read(
      now: Int, settings: Settings, launch: Int?, deadline: TimeInterval, finalAttempt: Bool,
      daemon: DaemonStatus.Activity, refreshTime: (() -> Int)?
    ) throws -> [Agent] {
      let state = try DB(root.appendingPathComponent("state_5.sqlite"), deadline: deadline)
      let history = try DB(
        root.appendingPathComponent("thread_history_1.sqlite"), deadline: deadline)
      defer { statements += history.statementCount + state.statementCount }
      let stateVersion = try state.version()
      let historyVersion = try history.version()
      // Validation and a failed first attempt may span a second boundary. A thread updated
      // before this snapshot must not be excluded by the previous attempt's clock.
      let now = refreshTime?() ?? now
      guard (0..<100_000_000_000).contains(now) else { throw DatabaseError.invalidValue }
      let goalFile = "goals_1.sqlite"
      let rosterFile = "sqlite/codex.db"
      var goals = optional.select(
        root.appendingPathComponent(goalFile),
        sql: """
          SELECT thread_id FROM thread_goals WHERE status=?
            AND length(CAST(thread_id AS BLOB))=36 LIMIT 1025
          """, values: [.text("active")], deadline: deadline)
      if goals.failed { unavailable.insert(goalFile) }
      let activeGoals = Set(goals.rows.map { $0[0] })
      var roster: OptionalSources.Sample?
      defer {
        statements += goals.connection?.statementCount ?? 0
        statements += roster?.connection?.statementCount ?? 0
      }
      var live = [String: Int]()
      if let launch, (0...now).contains(launch) {
        let records = optional.select(
          root.appendingPathComponent(rosterFile),
          sql: """
            SELECT thread_id, MAX(observed_at_ms) FROM active_chat_turns
            WHERE observed_at_ms BETWEEN ? AND ? AND length(CAST(thread_id AS BLOB))=36
            GROUP BY thread_id LIMIT 1025
            """, values: [.number(launch * 1000), .number(now * 1000 + 999)], deadline: deadline)
        roster = records
        if records.failed { unavailable.insert(rosterFile) }
        if records.truncated { throw DatabaseError.budget }
        for row in records.rows {
          if UUID(uuidString: row[0]) != nil, let ms = Int(row[1]) { live[row[0]] = ms / 1000 }
        }
      }
      let since = now - min(86400, max(30, settings.staleSeconds ?? 300))
      let source = try LocalActivity(state: state)
      let ids = Set(live.keys).union(daemon.keys)
      let rows = try activity.candidates(source: source, since: since, now: now, live: ids)
      if activity.incomplete { throw DatabaseError.budget }
      try afterSelection?()
      try state.checkGeneration()
      try history.checkGeneration()
      let candidates = rows.filter { UUID(uuidString: $0[0]) != nil }
      var status = ThreadStatus(now: now, since: since, live: live, daemon: daemon)
      let selected = try status.select(
        candidates, source: source, activity: activity, history: history)
      let categories = try history.actions(
        selected.compactMap { record in record.active.turn.map { (record.row[0], $0) } })
      let reliableGoals = goals.current()
      let reliableRoster = roster?.current() ?? true
      if !reliableGoals || !reliableRoster {
        guard finalAttempt else { throw DatabaseError.changed }
        if !reliableGoals { unavailable.insert(goalFile) }
        if !reliableRoster { unavailable.insert(rosterFile) }
      }
      guard try history.version() == historyVersion, try state.version() == stateVersion
      else { throw DatabaseError.changed }
      return selected.compactMap { row, active in
        let updated = Int(row[3]) ?? 0
        guard reliableRoster || (!active.rosterOnly && updated >= since) else { return nil }
        return Agent(
          model: row[1], effort: row[2], action: categories[row[0]] ?? "Thinking",
          start: active.start, updated: updated, child: row[5] == "child",
          goal: reliableGoals && activeGoals.contains(row[0]), phase: daemon[row[0]] ?? .unverified)
      }
    }
  }
#endif
