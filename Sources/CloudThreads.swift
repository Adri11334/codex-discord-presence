#if os(macOS)
  import Foundation

  /// Runs on the cloud worker. The only inter-poll state is a bounded child index per active turn.
  struct CloudThreads {
    typealias Call = (CloudTransport.Method, Data) throws -> Data
    struct Visit {
      var candidates = Set<UUID>()
      var newest: Int?
      var complete = false
      var continuation: Data?
      var retired = Set<UUID>()
    }

    private let call: Call
    private let now: Int
    private var remaining = 64
    private var bytes = 24 * 1024 * 1024
    private var seen = Set<UUID>()
    private var result = CloudActivity(turns: [])
    private let previous: [UUID: Visit]
    private(set) var visits = [UUID: Visit]()

    init(now: Int, previous: [UUID: Visit] = [:], call: @escaping Call) {
      self.now = now
      self.previous = previous
      self.call = call
    }

    private mutating func read(_ method: CloudTransport.Method, _ data: Data) throws -> Data {
      guard remaining > 0, bytes > 0 else { throw CloudWire.Failure.budget }
      remaining -= 1
      let reply = try call(method, data)
      bytes -= reply.count
      guard bytes >= 0 else { throw CloudWire.Failure.budget }
      return reply
    }

    private mutating func roots() throws -> [CloudWire.Thread] {
      var cursor: Data?
      var cursors = Set<Data>()
      var threads: [CloudWire.Thread] = []
      var ids = Set<UUID>()
      repeat {
        let page = try CloudWire.Page(read(.listThreads, CloudWire.list(cursor)))
        for row in page.rows {
          let thread = try CloudWire.Thread(row)
          if ids.insert(thread.id).inserted { threads.append(thread) }
        }
        cursor = page.next
        if let cursor, cursors.count >= 7 || !cursors.insert(cursor).inserted {
          result.incomplete += 1
          result.issue = "root-limit"
          break
        }
      } while cursor != nil
      return threads
    }

    private mutating func children(of id: UUID, turn: UUID) throws -> Set<UUID> {
      let prior = previous[turn]
      var visit = prior ?? Visit()
      var encountered = Set<UUID>()
      var cursors = Set<Data>()
      var cursor: Data?
      var backfilling = false
      repeat {
        let request = CloudWire.items(id, turn, cursor: cursor, incremental: prior?.newest != nil)
        let page = try CloudWire.Page(read(.listItems, request))
        var crossed = false
        for row in page.rows {
          let event = try CloudWire.Event(row, turn: turn)
          if let time = event.time {
            if !backfilling, let high = prior?.newest, time < high {
              crossed = true
              continue
            }
            visit.newest = max(visit.newest ?? 0, time)
          }
          // Pages are newest first. A completed or interrupted child supersedes its older start.
          for child in event.children where encountered.insert(child).inserted {
            if backfilling && (visit.retired.contains(child) || visit.candidates.contains(child)) {
              continue
            }
            if event.terminal {
              visit.candidates.remove(child)
              visit.retired.insert(child)
            } else {
              visit.retired.remove(child)
              visit.candidates.insert(child)
            }
          }
        }
        if crossed || (!backfilling && page.rows.isEmpty && page.next == nil) {
          cursor = prior?.continuation
          backfilling = true
        } else {
          cursor = page.next
        }
        guard let next = cursor else { break }
        guard cursors.insert(next).inserted else { throw CloudWire.Failure.malformed }
        if cursors.count >= 6 {
          result.incomplete += 1
          result.issue = "history-limit"
          break
        }
      } while true
      guard visit.candidates.count + visit.retired.count <= 512 else {
        throw CloudWire.Failure.budget
      }
      // An empty head page cannot end a child. Revalidate each known child below.
      visit.complete = cursor == nil
      visit.continuation = cursor
      if visit.complete { visit.retired.removeAll() }
      visits[turn] = visit
      return visit.candidates
    }

    private mutating func inspect(_ thread: CloudWire.Thread, parent: UUID?) throws
      -> UUID?
    {
      if let parent, thread.parent != parent { throw CloudWire.Failure.malformed }
      guard seen.insert(thread.id).inserted else { return nil }
      switch thread.phase {
      case .inactive:
        result.inactive += 1
        return nil
      case .idle:
        result.ready += 1
        return nil
      case .error:
        result.errors += 1
        return nil
      case .unknown:
        result.unknown += 1
        return nil
      case .waiting: result.waiting += 1
      case .working: break
      }
      let reply = try read(.listTurns, CloudWire.latest(thread.id))
      // Completion between listing and reading the newest turn wins.
      guard let turn = try CloudWire.Turn(reply, now: now) else { return nil }
      if thread.phase == .working {
        result.turns?.append(
          .init(
            start: turn.start, updated: thread.updated, child: thread.parent != nil,
            model: thread.model, effort: thread.effort))
      }
      return turn.id
    }

    private mutating func note(_ error: Error, stage: String) {
      result.incomplete += 1
      if result.issue == nil { result.issue = stage + "-" + CloudSession.category(error) }
    }

    mutating func sample() throws -> CloudActivity {
      let list = try roots()
      var queue = [(thread: UUID, turn: UUID)]()
      for thread in list {
        do {
          if let turn = try inspect(thread, parent: nil) { queue.append((thread.id, turn)) }
        } catch {
          // A single racing or unavailable thread must not invalidate other confirmed turns.
          note(error, stage: "turn")
        }
      }
      var index = 0
      while index < queue.count && remaining > 0 {
        let current = queue[index]
        index += 1
        let candidates: Set<UUID>
        do {
          candidates = try children(of: current.thread, turn: current.turn)
        } catch {
          // Retain known references only for this turn and recheck all their live statuses.
          note(error, stage: "items")
          guard let known = previous[current.turn] else { continue }
          visits[current.turn] = known
          candidates = known.candidates
        }
        for child in candidates.sorted(by: { $0.uuidString < $1.uuidString })
        where !seen.contains(child) {
          do {
            let raw = try read(.readThread, CloudWire.id(1, child) + Data([16, 0]))
            let envelope = try CloudWire.Fields(raw)
            if envelope.has(3), try envelope.number(3) == 1 { continue }
            let record = try CloudWire.Thread(envelope.data(1))
            guard record.id == child else { throw CloudWire.Failure.malformed }
            if let turn = try inspect(record, parent: current.thread) {
              queue.append((child, turn))
            }
          } catch {
            // Missing or unrelated descendants can never establish work.
            note(error, stage: "child")
          }
        }
      }
      if index < queue.count { note(CloudWire.Failure.budget, stage: "queue") }
      result.requests = 64 - remaining
      result.downloadKB = (24 * 1024 * 1024 - bytes) / 1024
      if result.partial && result.count == 0 { throw CloudWire.Failure.unavailable }
      return result
    }
  }
#endif
