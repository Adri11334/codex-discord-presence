import Foundation

#if os(macOS)
  final class SessionActivity {
    struct Active {
      let turn: String?
      let start: Int
      let rosterOnly: Bool
    }
    private var fallback: [String: (id: String?, start: Int)] = [:]
    let journal: Journal
    private(set) var incomplete = false
    init(root: URL) { journal = Journal(root: root) }

    // Keep the ranges on the raw column so each unit can use the same time index.
    static let recent = " updated_at BETWEEN ? AND ? ORDER BY updated_at DESC,id LIMIT 1025"

    func candidates(state: DB, since: Int, now: Int, live: [String: Int]) throws -> [[String]] {
      let hasPath = try state.query("PRAGMA table_info(threads)").contains {
        $0[1] == "rollout_path"
      }
      let projection =
        hasPath ? "CASE WHEN length(CAST(rollout_path AS BLOB))<=4096 THEN rollout_path END" : "''"
      let select = """
        SELECT id,
        CASE WHEN length(CAST(model AS BLOB))<=96 THEN model END,
        CASE WHEN length(CAST(reasoning_effort AS BLOB))<=32 THEN reasoning_effort END,
        CASE WHEN updated_at>=100000000000 THEN CAST(updated_at AS INTEGER)/1000
             ELSE CAST(updated_at AS INTEGER) END,
        CASE WHEN length(CAST(created_at AS BLOB))<=24 THEN created_at END,
        EXISTS(SELECT 1 FROM thread_spawn_edges e WHERE e.child_thread_id=t.id)
          OR CASE WHEN length(CAST(source AS BLOB))<=4096 THEN source LIKE '%subagent%' END,
        \(projection)
        FROM threads t WHERE archived=0 AND length(CAST(id AS BLOB))=36
          AND typeof(updated_at) IN ('integer','real') AND
        """
      var rows = [[String]]()
      let liveIDs = live.keys.sorted()
      for start in stride(from: 0, to: liveIDs.count, by: 128) {
        let chunk = liveIDs[start...].prefix(128)
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        let current = try state.query(select + " id IN (\(placeholders))", chunk.map(DB.Value.text))
        rows += current.filter { (0...now).contains(Int($0[3]) ?? -1) }
      }
      var seen = Set(rows.map { $0[0] })
      incomplete = false
      let ranges = [(max(1, since), now), (max(100_000_000_000, since * 1000), now * 1000 + 999)]
      for (lower, upper) in ranges where lower <= upper {
        let page = try state.query(
          select + Self.recent, [.number(lower), .number(upper)], maxRows: 1025)
        for row in page where seen.insert(row[0]).inserted {
          guard rows.count < 1024 else {
            incomplete = true
            break
          }
          rows.append(row)
        }
        if incomplete { break }
      }
      fallback = fallback.filter { seen.contains($0.key) }
      journal.prune(seen)
      return rows.sorted {
        let a = Int($0[3]) ?? 0
        let b = Int($1[3]) ?? 0
        return a == b ? $0[0] < $1[0] : a > b
      }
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
      var rosterOnly = false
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
        rosterOnly = true
      }
      let validID = activeID.flatMap {
        $0.utf8.count == 36 && UUID(uuidString: $0) != nil ? $0 : nil
      }
      let created = seconds(row[4], now: now)
      let matching = indexed && validID != nil && turn?[0] == validID
      let indexedStart = matching ? turn.flatMap { seconds($0[1], now: now) } : nil
      let previous = fallback[id].flatMap { $0.id == validID ? $0.start : nil }
      let start = created ?? previous ?? indexedStart ?? now
      fallback[id] = (validID, start)
      return Active(turn: validID, start: start, rosterOnly: rosterOnly)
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
