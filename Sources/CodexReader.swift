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
    private let root:URL
    private let activity:SessionActivity
    private(set) var partial = false
    private(set) var unavailable = Set<String>()
    private(set) var statements = 0
    var readBytes: Int { activity.journal.bytesRead }
    var cycleBudget = 2.0
    var byteBudget = 32 * 1024 * 1024
    var afterSelection: (() throws -> Void)?

    init(root:URL) throws {
      self.root = root
      activity = SessionActivity(root:root)
    }

    private func optionalRows(_ name:String, sql:String, values:[DB.Value], deadline:TimeInterval) -> [[String]] {
      let url = root.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath:url.path) else { return [] }
      do {
        let db = try DB(url,deadline:min(deadline,ProcessInfo.processInfo.systemUptime + 0.15))
        return try db.query(sql,values)
      } catch {
        // Retry with fresh schema/handle on the next poll. No untrusted error text escapes.
        unavailable.insert(name)
        return []
      }
    }

    func sessions(now:Int,settings:Settings,desktopLaunch:Int? = nil) throws -> [Agent] {
      let deadline = ProcessInfo.processInfo.systemUptime + cycleBudget
      unavailable.removeAll()
      activity.journal.begin()
      activity.journal.limit = byteBudget
      partial = false
      statements = 0
      for attempt in 0...1 {
        do {
          return try read(now:now,settings:settings,launch:desktopLaunch,deadline:deadline)
        } catch DatabaseError.changed where attempt == 0 {
          continue
        } catch DatabaseError.budget {
          partial = true
          return []
        }
      }
      throw DatabaseError.changed
    }

    private func read(now:Int,settings:Settings,launch:Int?,deadline:TimeInterval) throws -> [Agent] {
      let state = try DB(root.appendingPathComponent("state_5.sqlite"),deadline:deadline)
      let history = try DB(root.appendingPathComponent("thread_history_1.sqlite"),deadline:deadline)
      defer { statements += history.statementCount + state.statementCount }
      let stateVersion = try state.version()
      let historyVersion = try history.version()
      let goals = optionalRows("goals_1.sqlite",
        sql:"SELECT thread_id FROM thread_goals WHERE status=? LIMIT 1025",
        values:[.text("active")],deadline:deadline)
      let activeGoals = Set(goals.map { $0[0] })
      var live = [String:Int]()
      if let launch, launch >= 0, launch <= Int.max / 1000 {
        let records = optionalRows("sqlite/codex.db",
          sql:"SELECT thread_id, MAX(observed_at_ms) FROM active_chat_turns WHERE observed_at_ms>=? GROUP BY thread_id LIMIT 1025",
          values:[.number(launch * 1000)],deadline:deadline)
        for row in records {
          if UUID(uuidString:row[0]) != nil, let ms = Int(row[1]) { live[row[0]] = ms/1000 }
        }
      }
      let since = now - min(86400,max(30,settings.staleSeconds ?? 300))
      let rows = try activity.candidates(state:state,since:since,live:live)
      partial = activity.incomplete
      try afterSelection?()
      var agents = [Agent]()
      for row in rows {
        let id = row[0]
        guard UUID(uuidString:id) != nil else { continue }
        let turn = try history.turn(id)
        guard let active = try activity.resolve(row,turn:turn,observed:live[id],now:now) else { continue }
        let category = try history.action(id,turn:active.turn)
        agents.append(Agent(model:row[1],effort:row[2],action:category,
          start:active.start,updated:Int(row[3]) ?? now,
          child:row[5]=="1",goal:activeGoals.contains(id)))
      }
      guard try history.version() == historyVersion, try state.version() == stateVersion
      else { throw DatabaseError.changed }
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
    private var snapshot = CloudSnapshot()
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
      let current = snapshot.current(now: now)
      let interval = CloudPolicy.interval(localActive: localActive, remote: current?.count)
      if !busy && now - last >= interval {
        busy = true
        last = now
        DispatchQueue.global(qos: .utility).async { [self] in
          let result = sample()
          lock.lock()
          sampled = true
          snapshot.record(result, now: now)
          busy = false
          lock.unlock()
        }
      }
      return current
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
      guard (try? proc.run()) != nil else { return nil }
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
