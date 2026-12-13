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

enum CloudPolicy {
  static func interval(localActive: Bool, remote: Int?) -> Int {
    localActive || (remote ?? 0) > 0 ? 60 : 180
  }

  static func parse(_ data: Data) -> Int? {
    labels(data)?.count
  }

  static func labels(_ data: Data) -> [String]? {
    // The CLI paints many loading frames. Only the overview can contain cloud rows.
    guard let marker = data.range(of: Data("☁".utf8)) else { return nil }
    let start = max(data.startIndex, marker.lowerBound - 256)
    return CloudRows.visible(String(decoding: data[start...], as: UTF8.self))
  }
}

#if os(macOS)
  import SQLite3

  struct DatabaseError: Error { let message: String }
  final class DB {
    private var db: OpaquePointer?
    init(_ url: URL) throws {
      guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        sqlite3_close(db)
        db = nil
        throw DatabaseError(message: "Codex database unavailable: " + url.lastPathComponent)
      }
      sqlite3_busy_timeout(db, 2000)
    }
    deinit { sqlite3_close(db) }
    func query(_ sql: String) throws -> [[String]] {
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        throw DatabaseError(message: String(cString: sqlite3_errmsg(db)))
      }
      var rows = [[String]]()
      while true {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
          rows.append(
            (0..<sqlite3_column_count(stmt)).map { i in
              sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            })
        case SQLITE_DONE: return rows
        default: throw DatabaseError(message: String(cString: sqlite3_errmsg(db)))
        }
      }
    }
  }

  struct CodexReader {
    let root: URL
    let state: DB
    let history: DB
    let goals: DB?
    init(root: URL) throws {
      self.root = root
      state = try DB(root.appendingPathComponent("state_5.sqlite"))
      history = try DB(root.appendingPathComponent("thread_history_1.sqlite"))
      let path = root.appendingPathComponent("goals_1.sqlite")
      goals = FileManager.default.fileExists(atPath: path.path) ? try DB(path) : nil
    }
    func sessions(now: Int, settings: Settings) throws -> [Agent] {
      let since = now - max(30, settings.staleSeconds ?? 300)
      let activeGoals = Set(
        try goals?.query("SELECT thread_id FROM thread_goals WHERE status='active'").map { $0[0] }
          ?? [])
      let threads = try state.query(
        """
        SELECT id,model,reasoning_effort,updated_at,created_at,EXISTS(
          SELECT 1 FROM thread_spawn_edges e WHERE e.child_thread_id=t.id) OR source LIKE '%subagent%'
        FROM threads t WHERE archived=0 AND updated_at>=\(since)
        """)
      var agents = [Agent]()
      for row in threads {
        guard UUID(uuidString: row[0]) != nil else { continue }
        let turn = try history.query(
          """
          SELECT turn_id,started_at,status FROM thread_turns WHERE thread_id='\(row[0])'
          ORDER BY started_at DESC,rollout_ordinal DESC LIMIT 1
          """)
        guard let t = turn.first, t[2] == "inProgress", UUID(uuidString: t[0]) != nil else {
          continue
        }
        // Only return a fixed category. Never retrieve command text or tool arguments.
        let items = try history.query(
          """
          SELECT CASE
            WHEN item_type='fileChange' THEN 'Writing code'
            WHEN item_type='webSearch' THEN 'Researching'
            WHEN item_type='commandExecution' AND (
              lower(json_extract(item_json,'$.command')) LIKE '% test%' OR
              lower(json_extract(item_json,'$.command')) LIKE '%pytest%') THEN 'Running tests'
            WHEN item_type='commandExecution' THEN 'Running commands'
            WHEN item_type='mcpToolCall' THEN 'Using tools'
            WHEN item_type='imageGeneration' THEN 'Generating images'
            ELSE 'Thinking' END
          FROM thread_items WHERE thread_id='\(row[0])' AND turn_id='\(t[0])'
          ORDER BY rollout_ordinal DESC LIMIT 1
          """)
        agents.append(
          Agent(
            model: row[1], effort: row[2], action: items.first?[0] ?? "Thinking",
            start: (Int(row[4]) ?? 0) > 0 ? Int(row[4])! : (Int(t[1]) ?? now),
            updated: Int(row[3]) ?? now,
            child: row[5] == "1", goal: activeGoals.contains(row[0])))
      }
      return agents
    }
  }
#endif

#if os(macOS)
  import Darwin
  import CryptoKit

  /// The bundled CLI supplies the signed-in Cloud overview. No credentials or transcripts are read.
  final class CloudReader {
    private let lock = NSLock()
    private var last = 0
    private var busy = false
    private var current: [String]?
    private var sampled = false
    var pending: Bool {
      lock.lock()
      defer { lock.unlock() }
      return !sampled
    }
    private let cli =
      "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"

    func identifiers(now: Int, wait: Bool, localActive: Bool) -> [String]? {
      if wait { return sample() }
      lock.lock()
      defer { lock.unlock() }
      let interval = CloudPolicy.interval(localActive: localActive, remote: current?.count)
      if !busy && now - last >= interval {
        busy = true
        last = now
        DispatchQueue.global(qos: .utility).async { [self] in
          let result = sample()
          lock.lock()
          sampled = true
          current = result
          busy = false
          lock.unlock()
        }
      }
      return now - last > interval + 30 ? nil : current
    }

    private func sample() -> [String]? {
      guard FileManager.default.isExecutableFile(atPath: cli) else { return nil }
      var master: Int32 = -1
      var slave: Int32 = -1
      var size = winsize(ws_row: 120, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
      guard openpty(&master, &slave, nil, nil, &size) == 0 else { return nil }
      defer {
        close(master)
        close(slave)
      }
      let tty = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: cli)
      proc.arguments = ["agents", "--cloud"]
      proc.currentDirectoryURL = Settings.home
      var env = ProcessInfo.processInfo.environment
      env["TERM"] = "xterm-256color"
      proc.environment = env
      proc.standardInput = tty
      proc.standardOutput = tty
      proc.standardError = tty
      do { try proc.run() } catch {
        // Disable the failed probe for this cycle. Local status stays independent.
        lock.lock()
        current = nil
        lock.unlock()
        return nil
      }
      defer {
        if proc.isRunning { proc.terminate() }
        proc.waitUntilExit()
      }
      var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
      let deadline = ProcessInfo.processInfo.systemUptime + 20
      var screen = Data()
      var parsedBytes = 0
      var bytes = [UInt8](repeating: 0, count: 32768)
      while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline
        && screen.count < 2_000_000
      {
        let n = poll(&descriptor, 1, 350)
        if n < 0 { break }
        if n == 0 {
          guard parsedBytes != screen.count else { continue }
          parsedBytes = screen.count
          if let labels = CloudPolicy.labels(screen) {
            return labels.map { label in
              guard !label.isEmpty else { return "" }
              return SHA256.hash(data: Data(label.utf8)).map { String(format: "%02x", $0) }.joined()
            }
          }
          continue
        }
        let length = Darwin.read(master, &bytes, bytes.count)
        guard length > 0 else { break }
        let chunk = Data(bytes.prefix(length))
        screen.append(chunk)
        if chunk.range(of: Data("\u{1b}[6n".utf8)) != nil {
          let reply = Array("\u{1b}[1;1R".utf8)
          _ = Darwin.write(master, reply, reply.count)
        }
      }
      return nil
    }
  }
#endif
