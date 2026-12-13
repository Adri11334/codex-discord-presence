import Foundation

#if os(macOS)
  /// The desktop's live roster and the history projection advance independently.
  final class SessionActivity {
    struct Event: Decodable {
      let type: String
      let ordinal: Int
      let payload: Payload
      struct Payload: Decodable {
        let type: String
        let turnID: String?
        enum CodingKeys: String, CodingKey {
          case type
          case turnID = "turn_id"
        }
      }
      var running: Bool { payload.type == "task_started" }
    }
    private struct Cursor {
      var offset: UInt64
      var latest: Event?
    }
    private var offsets = [String: Cursor]()
    private let root: URL
    private let desktop: DB?
    private let hasJournal: Bool

    init(root: URL, state: DB) throws {
      self.root = root.resolvingSymlinksInPath()
      hasJournal = try state.query("PRAGMA table_info(threads)").contains {
        $0[1] == "rollout_path"
      }
      let url = root.appendingPathComponent("sqlite/codex.db")
      if FileManager.default.fileExists(atPath: url.path) {
        let db = try DB(url)
        let columns = try db.query("PRAGMA table_info(active_chat_turns)").map { $0[1] }
        desktop = columns.contains("thread_id") && columns.contains("observed_at_ms") ? db : nil
      } else {
        desktop = nil
      }
    }

    func candidates(state: DB, since: Int, desktopLaunch: Int?) throws -> (
      rows: [[String]], live: Set<String>
    ) {
      var live = Set<String>()
      if let desktop, let launch = desktopLaunch {
        let ids = try desktop.query(
          "SELECT DISTINCT thread_id FROM active_chat_turns WHERE observed_at_ms >= \(launch * 1000)"
        )
        for id in ids where UUID(uuidString: id[0]) != nil { live.insert(id[0]) }
      }
      let extra =
        live.isEmpty ? "" : " OR id IN (" + live.map { "'\($0)'" }.joined(separator: ",") + ")"
      let path = hasJournal ? "rollout_path" : "''"
      let rows = try state.query(
        """
        SELECT id,model,reasoning_effort,updated_at,created_at,EXISTS(
          SELECT 1 FROM thread_spawn_edges e WHERE e.child_thread_id=t.id) OR source LIKE '%subagent%',\(path)
        FROM threads t WHERE archived=0 AND (updated_at>=\(since)\(extra))
        """)
      let ids = Set(rows.map { $0[0] })
      offsets = offsets.filter { ids.contains($0.key) }
      return (rows, live)
    }

    // Read only complete lifecycle records. A long turn can have megabytes of tool output.
    static func latest(in bytes: Data) -> Event? {
      let marker = Data(#""type":"event_msg","payload":{"type":"#.utf8)
      var end = bytes.endIndex
      while let hit = bytes.range(of: marker, options: .backwards, in: bytes.startIndex..<end) {
        end = hit.lowerBound
        let prefix = bytes[hit.upperBound...].prefix(20)
        guard
          ["task_started", "task_complete", "turn_aborted", "task_failed"].contains(where: {
            prefix.starts(with: Data("\"\($0)\"".utf8))
          })
        else { continue }
        let start = bytes[..<hit.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? bytes.startIndex
        guard let stop = bytes[hit.upperBound...].firstIndex(of: 10),
          let event = try? JSONDecoder().decode(Event.self, from: bytes[start..<stop]),
          event.type == "event_msg"
        else { continue }
        return event
      }
      return nil
    }

    private func journal(id: String, path: String, deep: Bool) throws -> Event? {
      guard !path.isEmpty, path.hasSuffix(".jsonl") else { return nil }
      let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      guard url.path.hasPrefix(root.path + "/"), url.lastPathComponent.contains(id),
        let file = FileHandle(forReadingAtPath: url.path)
      else { return nil }
      defer { file.closeFile() }
      let size = try file.seekToEnd()
      let old = offsets[id]
      if let old, old.offset == size { return old.latest }
      let limit: UInt64 = deep ? 16 * 1024 * 1024 : 256 * 1024
      let floor = size > limit ? size - limit : 0
      var position = max(floor, (old?.offset ?? 0) <= size ? old?.offset ?? 0 : 0)
      var event = old.flatMap { $0.offset <= size && $0.offset >= floor ? $0.latest : nil }
      if position < size {
        try file.seek(toOffset: position)
        if let data = try file.read(upToCount: Int(size - position)),
          let line = data.lastIndex(of: 10)
        {
          event = Self.latest(in: Data(data[...line])) ?? event
          position += UInt64(line + 1)
        }
      }
      offsets[id] = Cursor(offset: position, latest: event)
      return event
    }

    func activeTurn(row: [String], turn: [String]?, live: Bool) throws -> String? {
      let indexed = turn?[2] == "inProgress"
      let event = try journal(id: row[0], path: row[6], deep: !indexed)
      if let event, event.ordinal > (turn.flatMap { Int($0[3]) } ?? -1) {
        guard event.running else { return nil }
        return event.payload.turnID ?? row[0]
      }
      if indexed { return turn?[0] }
      // A verified desktop row can predate the first indexed turn. Never revive a
      // completed turn if its terminal event is present and the roster lags.
      guard live, event?.running != false else { return nil }
      return row[0]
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
