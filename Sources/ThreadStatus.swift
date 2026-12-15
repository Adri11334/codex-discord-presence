#if os(macOS)
  import Foundation

  /// A separately launched app server cannot observe another process's active flags.
  /// Query only IDs the existing daemon reports as loaded, without asking for turns.
  enum DaemonStatus {
    typealias Activity = [String: LocalPhase]
    private struct Page<Item: Decodable>: Decodable {
      struct List: Decodable {
        let data: [Item]
        let nextCursor: String?
      }
      let result: List
    }

    private struct Thread: Decodable {
      struct Status: Decodable {
        let type: String
        let activeFlags: [String]?
      }
      let id: String
      let status: Status
    }

    static func loaded(_ data: Data) throws -> [String] {
      let page = try JSONDecoder().decode(Page<String>.self, from: data).result
      guard page.nextCursor == nil, page.data.count <= 100,
        page.data.allSatisfy({ $0.utf8.count == 36 && UUID(uuidString: $0) != nil }),
        Set(page.data).count == page.data.count
      else { throw TokenCounter.Failure.invalidReply }
      return page.data
    }

    static func phases(_ data: Data, loaded: Set<String>) throws -> Activity {
      let page = try JSONDecoder().decode(Page<Thread>.self, from: data).result
      guard page.nextCursor == nil, page.data.count <= loaded.count else {
        throw TokenCounter.Failure.invalidReply
      }
      var seen = Set<String>()
      var result = Activity()
      for thread in page.data {
        guard loaded.contains(thread.id), seen.insert(thread.id).inserted else {
          throw TokenCounter.Failure.invalidReply
        }
        // An idle or unloaded entry here cannot disprove work in a different process.
        guard thread.status.type == "active", let flags = thread.status.activeFlags else {
          continue
        }
        if flags.contains("waitingOnApproval") {
          result[thread.id] = .approval
        } else if flags.contains("waitingOnUserInput") {
          result[thread.id] = .input
        } else if flags.isEmpty {
          result[thread.id] = .working
        }
      }
      return result
    }

    static func read(root: URL) throws -> Activity? {
      guard let path = try LocalStatusSocket.endpoint(root: root) else { return nil }
      var socket = LocalStatusSocket(path: path, deadline: Deadline(seconds: 0.6))
      defer { socket.cancel() }
      try socket.start()
      let info = ["name": "codex_presence", "title": "Codex Presence", "version": "0.2.0"]
      _ = try socket.request(1, "initialize", ["clientInfo": info])
      try socket.send(["method": "initialized"])
      let ids = try loaded(socket.request(2, "thread/loaded/list", ["limit": 100]))
      guard !ids.isEmpty else { return [:] }
      let kinds = ["cli", "vscode", "exec", "appServer", "subAgentThreadSpawn", "subAgentReview"]
      let page = try socket.request(
        3, "thread/list",
        [
          "limit": 100, "currentAccountOnly": true, "useStateDbOnly": true,
          "includedThreadIds": ids, "sourceKinds": kinds, "modelProviders": [String](),
        ])
      return try phases(page, loaded: Set(ids))
    }
  }

  struct ChildSignal {
    struct Edge {
      let parent: String
      let child: String
      let since: Int
    }

    let parent: String
    let kind: String
    let ms: Int
    let turn: String
    var time: Int { ms / 1000 }

    var started: Bool { kind == "started" || kind == "running" }
    var terminal: Bool {
      ["completed", "interrupted", "errored", "shutdown"].contains(kind)
    }

    func stopped(_ active: SessionActivity.Active) -> Bool {
      // A newer start from an unindexed journal has no comparable wall-clock timestamp.
      guard terminal, !active.journalStart, let start = active.turnStart else { return false }
      if let exact = active.exactStartMS { return ms > exact }
      return time > start
    }
  }

  /// Resolve each thread once before testing ancestry. SQL row order cannot affect the result.
  struct ThreadStatus {
    typealias Selection = (row: [String], active: SessionActivity.Active)
    let now: Int
    let since: Int
    let live: [String: Int]
    let daemon: DaemonStatus.Activity
    private var turns = [String: [String]]()
    private var parents = [String: String]()
    private var active = [String: SessionActivity.Active]()
    private var silent = Set<String>()

    init(now: Int, since: Int, live: [String: Int], daemon: DaemonStatus.Activity) {
      self.now = now
      self.since = since
      self.live = live
      self.daemon = daemon
    }

    private mutating func resolve(_ rows: [[String]], activity: SessionActivity, history: DB) throws
    {
      let latest = try history.turns(rows.map { $0[0] })
      turns.merge(latest) { _, value in value }
      for row in rows {
        let id = row[0]
        guard row[5] != "closed", row[5] != "internal" else { continue }
        if UUID(uuidString: row[7]) != nil, row[7] != id { parents[id] = row[7] }
        let quiet = (Int(row[3]) ?? 0) < since && live[id] == nil && daemon[id] == nil
        if quiet {
          silent.insert(id)
          // Do not open large, long-finished journals from an ancestor's previous turns.
          guard turns[id]?[2] == "inProgress" else { continue }
        }
        active[id] = try activity.resolve(row, turn: turns[id], observed: live[id], now: now)
      }
    }

    mutating func select(
      _ candidates: [[String]], source: LocalActivity, activity: SessionActivity, history: DB
    ) throws -> [Selection] {
      var rows = candidates
      var seen = Set(rows.map { $0[0] })
      defer { activity.prune(seen) }
      try resolve(rows, activity: activity, history: history)
      let extra = try source.descendants(of: active.keys.sorted(), excluding: seen)
      if !extra.isEmpty {
        let children = try source.rows(for: extra, now: now)
        seen.formUnion(children.map { $0[0] })
        try resolve(children, activity: activity, history: history)
        rows += children
      }
      rows.sort {
        let a = Int($0[3]) ?? 0
        let b = Int($1[3]) ?? 0
        return a == b ? $0[0] < $1[0] : a > b
      }

      // Terminal evidence survives a new parent turn. A fallback start is restricted below
      // to the current parent turn and a recent, unindexed child.
      let edges = parents.compactMap { child, parent -> ChildSignal.Edge? in
        let current = active[child]
        guard current != nil || (turns[child] == nil && !silent.contains(child)) else { return nil }
        let lower = current?.exactStartMS ?? max(1, current?.turnStart ?? since) * 1000
        return ChildSignal.Edge(parent: parent, child: child, since: lower)
      }
      let signals = try history.childSignals(edges, now: now)
      for (id, signal) in signals {
        if let current = active[id], signal.stopped(current) { active[id] = nil }
      }
      return try rows.compactMap { row -> Selection? in
        let id = row[0]
        if let current = active[id] {
          guard !silent.contains(id) || hasActiveAncestor(id, started: current.turnStart)
          else { return nil }
          return (row, current)
        }
        // A short projection gap can precede the child's first turn. Never override an
        // indexed terminal turn, a closed edge, a terminal journal record or a stale start.
        guard row[5] == "child", turns[id] == nil, !silent.contains(id),
          let signal = signals[id], signal.started, signal.time >= since,
          let parent = active[signal.parent], parent.turn == signal.turn,
          let parentStart = parent.turnStart,
          signal.time >= parentStart, !silent.contains(signal.parent),
          try activity.journal.read(id: id, path: row[6], deep: true) == nil
        else { return nil }
        let start = SessionActivity.seconds(row[4], now: now) ?? signal.time
        return (
          row,
          SessionActivity.Active(
            turn: nil, start: start, rosterOnly: parent.rosterOnly, turnStart: signal.time,
            journalStart: false)
        )
      }
    }

    private func hasActiveAncestor(_ child: String, started: Int?) -> Bool {
      guard let started else { return false }
      var seen: Set<String> = [child]
      var node = child
      while let parent = parents[node], seen.insert(parent).inserted {
        if let anchor = active[parent]?.turnStart {
          guard started >= anchor else { return false }
          if !silent.contains(parent) { return true }
        }
        node = parent
      }
      return false
    }
  }
#endif
