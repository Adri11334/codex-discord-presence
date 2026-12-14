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

    private func optionalRows(
      _ name: String, sql: String, values: [DB.Value], deadline: TimeInterval
    ) -> [[String]] {
      let url = root.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: url.path) else { return [] }
      var rows = [[String]]()
      do {
        let db = try DB(url, deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 0.15))
        rows = try db.query(sql, values)
      } catch DatabaseError.budget {
        // Never publish a complete count when the desktop roster was truncated.
        if name == "sqlite/codex.db" { partial = true }
        unavailable.insert(name)
      } catch {
        // Drop just this optional generation. A fresh schema is checked on every poll.
        unavailable.insert(name)
      }
      return rows
    }

    func sessions(now: Int, settings: Settings, desktopLaunch: Int? = nil) throws -> [Agent] {
      let deadline = ProcessInfo.processInfo.systemUptime + cycleBudget
      unavailable.removeAll()
      activity.journal.begin()
      activity.journal.limit = byteBudget
      partial = false
      statements = 0
      var result = [Agent]()
      for attempt in 0...1 {
        do {
          result = try read(now: now, settings: settings, launch: desktopLaunch, deadline: deadline)
          break
        } catch DatabaseError.changed where attempt == 0 {
          continue
        } catch DatabaseError.budget {
          partial = true
          break
        }
      }
      return result
    }

    private func read(now: Int, settings: Settings, launch: Int?, deadline: TimeInterval) throws
      -> [Agent]
    {
      let state = try DB(root.appendingPathComponent("state_5.sqlite"), deadline: deadline)
      let history = try DB(
        root.appendingPathComponent("thread_history_1.sqlite"), deadline: deadline)
      defer { statements += history.statementCount + state.statementCount }
      let stateVersion = try state.version()
      let historyVersion = try history.version()
      let goals = optionalRows(
        "goals_1.sqlite",
        sql: "SELECT thread_id FROM thread_goals WHERE status=? LIMIT 1025",
        values: [.text("active")], deadline: deadline)
      let activeGoals = Set(goals.map { $0[0] })
      var live = [String: Int]()
      if let launch, launch >= 0, launch <= Int.max / 1000 {
        let records = optionalRows(
          "sqlite/codex.db",
          sql:
            "SELECT thread_id, MAX(observed_at_ms) FROM active_chat_turns WHERE observed_at_ms>=? GROUP BY thread_id LIMIT 1025",
          values: [.number(launch * 1000)], deadline: deadline)
        for row in records {
          if UUID(uuidString: row[0]) != nil, let ms = Int(row[1]) { live[row[0]] = ms / 1000 }
        }
      }
      let since = now - min(86400, max(30, settings.staleSeconds ?? 300))
      let rows = try activity.candidates(state: state, since: since, live: live)
      partial = partial || activity.incomplete
      try afterSelection?()
      var agents = [Agent]()
      for row in rows {
        let id = row[0]
        guard UUID(uuidString: id) != nil else { continue }
        let turn = try history.turn(id)
        guard let active = try activity.resolve(row, turn: turn, observed: live[id], now: now)
        else { continue }
        let category = try history.action(id, turn: active.turn)
        agents.append(
          Agent(
            model: row[1], effort: row[2], action: category,
            start: active.start, updated: Int(row[3]) ?? now,
            child: row[5] == "1", goal: activeGoals.contains(id)))
      }
      guard try history.version() == historyVersion, try state.version() == stateVersion
      else { throw DatabaseError.changed }
      return agents
    }
  }
#endif
