import Foundation

#if os(macOS)
  final class SessionActivity {
    struct Active {
      let turn: String?
      let start: Int
      let rosterOnly: Bool
      let turnStart: Int?
      var exactStartMS: Int? = nil
      let journalStart: Bool
    }
    private var fallback: [String: (id: String?, start: Int)] = [:]
    let journal: Journal
    private(set) var incomplete = false
    init(root: URL) { journal = Journal(root: root) }

    // Keep the ranges on the raw column so each unit can use the same time index.
    static let recent = " updated_at BETWEEN ? AND ? ORDER BY updated_at DESC,id LIMIT 1025"

    func candidates(source: LocalActivity, since: Int, now: Int, live: Set<String>) throws
      -> [[String]]
    {
      guard live.count <= 1024 else { throw DatabaseError.budget }
      var rows = try source.rows(for: live.sorted(), now: now)
      var seen = Set(rows.map { $0[0] })
      incomplete = false
      let ranges = [(max(1, since), now), (max(100_000_000_000, since * 1000), now * 1000 + 999)]
      for (lower, upper) in ranges where lower <= upper {
        let page = try source.state.query(
          source.selection + Self.recent, [.number(lower), .number(upper)], maxRows: 1025)
        for row in page where seen.insert(row[0]).inserted {
          guard rows.count < 1024 else {
            incomplete = true
            break
          }
          rows.append(row)
        }
        if incomplete { break }
      }
      return rows
    }

    func prune(_ seen: Set<String>) {
      fallback = fallback.filter { seen.contains($0.key) }
      journal.prune(seen)
    }

    static func seconds(_ value: String, now: Int) -> Int? {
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
          guard let updated = Self.seconds(row[3], now: now),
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
      let created = Self.seconds(row[4], now: now)
      let matching = indexed && validID != nil && turn?[0] == validID
      let indexedStart = matching ? turn.flatMap { Self.seconds($0[1], now: now) } : nil
      let raw = indexedStart == nil ? nil : turn.flatMap { Int($0[1]) }
      let previous = fallback[id].flatMap { $0.id == validID ? $0.start : nil }
      let start = created ?? previous ?? indexedStart ?? now
      fallback[id] = (validID, start)
      return Active(
        turn: validID, start: start, rosterOnly: rosterOnly, turnStart: indexedStart ?? observed,
        exactStartMS: raw.flatMap { $0 >= 100_000_000_000 ? $0 : nil },
        journalStart: !matching && (event?.ordinal ?? -1) > ordinal)
    }
  }
#endif
