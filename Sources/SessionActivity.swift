import Foundation

#if os(macOS)
  final class SessionActivity {
    struct Active {
      let turn: String?
      let start: Int
    }
    private var fallback: [String: (id: String?, start: Int)] = [:]
    let journal: Journal
    private(set) var incomplete = false
    init(root: URL) { journal = Journal(root: root) }

    func candidates(state: DB, since: Int, live: [String: Int]) throws -> [[String]] {
      let hasPath = try state.query("PRAGMA table_info(threads)").contains {
        $0[1] == "rollout_path"
      }
      let projection = hasPath ? "rollout_path" : "''"
      let select = """
        SELECT id,model,reasoning_effort,updated_at,created_at,EXISTS(
        SELECT 1 FROM thread_spawn_edges e WHERE e.child_thread_id=t.id) OR source LIKE '%subagent%',\(projection)
        FROM threads t WHERE archived=0 AND
        """
      var rows = [[String]]()
      let liveIDs = live.keys.sorted()
      for start in stride(from: 0, to: liveIDs.count, by: 128) {
        let chunk = liveIDs[start...].prefix(128)
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        rows += try state.query(select + " id IN (\(placeholders))", chunk.map(DB.Value.text))
      }
      var seen = Set(rows.map { $0[0] })
      var offset = 0
      incomplete = false
      while true {
        let page = try state.query(
          select + " updated_at>=? ORDER BY updated_at DESC,id LIMIT 128 OFFSET ?",
          [.number(since), .number(offset)])
        for row in page where seen.insert(row[0]).inserted {
          guard rows.count < 1024 else {
            incomplete = true
            break
          }
          rows.append(row)
        }
        if incomplete || page.count < 128 { break }
        offset += page.count
      }
      fallback = fallback.filter { seen.contains($0.key) }
      journal.prune(seen)
      return rows
    }

    private func seconds(_ value: String, now: Int) -> Int? {
      guard var date = Int(value), date > 0 else { return nil }
      if date >= 100_000_000_000 { date /= 1_000 }
      return date <= now ? date : nil
    }

    func resolve(_ row: [String], turn: [String]?, observed: Int?, now: Int) throws -> Active? {
      let id = row[0]
      let indexed = turn?[2] == "inProgress"
      let event = try journal.read(id: id, path: row[6], deep: !indexed)
      let ordinal = turn.flatMap { Int($0[3]) } ?? -1
      let activeID: String?
      if let event, event.ordinal > ordinal {
        guard event.running else {
          fallback[id] = nil
          return nil
        }
        activeID = event.payload.turnID
      } else if indexed {
        activeID = turn?[0]
      } else {
        guard let observed, event?.running != false else {
          fallback[id] = nil
          return nil
        }
        // An older roster entry cannot overturn a terminal record.
        if turn != nil {
          guard let updated = seconds(row[3], now: now),
            observed > updated, observed <= now + 1, now - observed <= 30
          else {
            fallback[id] = nil
            return nil
          }
        }
        activeID = nil
      }
      let validID = activeID.flatMap { UUID(uuidString: $0) == nil ? nil : $0 }
      let created = seconds(row[4], now: now)
      let matching = indexed && validID != nil && turn?[0] == validID
      let indexedStart = matching ? turn.flatMap { seconds($0[1], now: now) } : nil
      let previous = fallback[id].flatMap { $0.id == validID ? $0.start : nil }
      let start = created ?? previous ?? indexedStart ?? now
      fallback[id] = (validID, start)
      return Active(turn: validID, start: start)
    }
  }
#endif

/// Keep a recent successful snapshot across a single failed or truncated probe.
struct CloudSnapshot {
  private(set) var keys: [String]?
  private var checkedAt = 0
  mutating func record(_ sample: [String]?, now: Int) {
    if let sample {
      keys = sample
      checkedAt = now
    }
  }
  func current(now: Int) -> [String]? {
    guard let keys, now >= checkedAt else { return nil }
    return now - checkedAt <= (keys.isEmpty ? 210 : 150) ? keys : nil
  }
}
