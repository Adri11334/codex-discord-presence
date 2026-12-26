#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest
  @testable import CodexPresence

  final class CloudThreadsTests: XCTestCase {
    let root = UUID()
    let child = UUID()
    let nested = UUID()
    let other = UUID()
    let turn = UUID()
    let childTurn = UUID()
    let nestedTurn = UUID()
    typealias Wire = CloudWire

    private func page(_ rows: [Data], next: Data? = nil) -> Data {
      let list = rows.reduce(into: Data()) { $0.append(Wire.field(1, $1)) }
      return Wire.field(1, list) + (next.map { Wire.field(2, $0) } ?? Data())
    }

    private func thread(_ id: UUID, parent: UUID? = nil, waiting: Bool = false) -> Data {
      let flags = waiting ? Data([8, 1]) : Data()
      var data = Wire.id(14, id) + Wire.field(15, Data("gpt-6.3-astra".utf8))
      if let parent { data.append(Data([154, 1, 36]) + Data(parent.uuidString.utf8)) }
      let status = Wire.field(4, Wire.field(1, flags))
      data.append(Data([234, 1, UInt8(status.count)]) + status)
      data.append(Data([128, 2, 98]))
      return data
    }

    private func latest(_ id: UUID, at time: UInt8, status: UInt8 = 4) -> Data {
      page([Wire.id(4, id) + Data([56, time, 64, status])])
    }

    private func signal(_ child: UUID, in turn: UUID, kind: UInt8 = 1, at time: UInt8 = 95) -> Data
    {
      let item = Wire.field(12, Wire.id(2, child) + Data([32, kind]))
      return Wire.id(1, turn) + Wire.field(2, item) + Data([24, time])
    }

    func testChildrenRequireLiveStatusCorrectAncestryAndRunningTurn() throws {
      let cursor = Data("next".utf8)
      var reads = 0
      var reader = CloudThreads(now: 100) { [self] method, data in
        let request = try Wire.Fields(data)
        switch method {
        case .listThreads:
          return data == Wire.list(nil)
            ? page([thread(root)], next: cursor) : page([thread(root), thread(other)])
        case .listTurns:
          let id = try request.id(1)
          if id == other { return latest(UUID(), at: 5, status: 1) }
          if id == child { return latest(childTurn, at: 81) }
          if id == nested { return latest(nestedTurn, at: 82) }
          return latest(turn, at: 80)
        case .listItems:
          let id = try request.id(1)
          if id == child { return page([signal(nested, in: childTurn)]) }
          if id == nested { return page([signal(root, in: nestedTurn)]) }
          return page([signal(child, in: turn), signal(child, in: turn)])
        case .readThread:
          reads += 1
          let id = try request.id(1)
          XCTAssertEqual(try request.number(2), 0)
          return Wire.field(1, thread(id, parent: id == child ? root : child))
        }
      }
      let sample = try reader.sample()
      XCTAssertFalse(sample.partial)
      XCTAssertEqual(sample.count, 3)
      XCTAssertEqual(sample.turns?.map(\.start), [80, 81, 82])
      XCTAssertEqual(sample.turns?.filter(\.child).count, 2)
      XCTAssertEqual(reads, 2)
      XCTAssertTrue(sample.working.isEmpty)
    }

    func testTerminalChildAndWrongParentNeverInflateTheCount() throws {
      var reads = 0
      var reader = CloudThreads(now: 100) { [self] method, _ in
        switch method {
        case .listThreads: return page([thread(root)])
        case .listTurns: return latest(turn, at: 80)
        case .listItems:
          return page([
            signal(child, in: turn, kind: 4), signal(child, in: turn),
            signal(nested, in: turn),
          ])
        case .readThread:
          reads += 1
          return Wire.field(1, thread(nested, parent: other))
        }
      }
      let sample = try reader.sample()
      XCTAssertEqual(reads, 1)
      XCTAssertEqual(sample.count, 1)
      XCTAssertTrue(sample.partial)
      XCTAssertEqual(sample.issue, "child-schema")
    }

    func testWaitingParentAndCompletedChildDoNotEstablishWork() throws {
      var reader = CloudThreads(now: 100) { [self] method, data in
        switch method {
        case .listThreads: return page([thread(root, waiting: true)])
        case .listTurns:
          return try Wire.Fields(data).id(1) == root
            ? latest(turn, at: 80) : latest(childTurn, at: 81, status: 1)
        case .listItems: return page([signal(child, in: turn)])
        case .readThread: return Wire.field(1, thread(child, parent: root))
        }
      }
      let result = try reader.sample()
      XCTAssertEqual(result.waiting, 1)
      XCTAssertEqual(result.count, 0)
      XCTAssertFalse(result.partial)
    }

    func testEmptyHeadRechecksKnownChildUntilItsTurnEnds() throws {
      let prior = CloudThreads.Visit(candidates: [child], newest: 92, complete: true)
      var running = true
      var reads = 0
      let call: CloudThreads.Call = { [self] method, data in
        switch method {
        case .listThreads: return page([thread(root)])
        case .listTurns:
          if try Wire.Fields(data).id(1) == root { return latest(turn, at: 80) }
          return latest(childTurn, at: 81, status: running ? 4 : 1)
        case .listItems: return page([])
        case .readThread:
          reads += 1
          return Wire.field(1, thread(child, parent: root))
        }
      }
      var live = CloudThreads(now: 100, previous: [turn: prior], call: call)
      XCTAssertEqual(try live.sample().count, 2)
      running = false
      var done = CloudThreads(now: 110, previous: live.visits, call: call)
      XCTAssertEqual(try done.sample().count, 1)
      XCTAssertEqual(reads, 2)
    }

    func testOldTurnReferencesNeverCrossIntoAnotherTurn() throws {
      let prior = CloudThreads.Visit(candidates: [child], newest: 92, complete: true)
      var reader = CloudThreads(now: 100, previous: [UUID(): prior]) { [self] method, _ in
        switch method {
        case .listThreads: return page([thread(root)])
        case .listTurns: return latest(turn, at: 80)
        case .listItems: return page([])
        case .readThread:
          XCTFail("Looked up an old child")
          throw Wire.Failure.malformed
        }
      }
      XCTAssertEqual(try reader.sample().count, 1)
      XCTAssertEqual(Set(reader.visits.keys), [turn])
    }

    func testLongTurnContinuesWithoutReopeningFinishedChildren() throws {
      var first = true
      var olderReads = 0
      var childReads = 0
      let call: CloudThreads.Call = { [self] method, data in
        let fields = try Wire.Fields(data)
        switch method {
        case .listThreads: return page([thread(root)])
        case .listTurns:
          return try fields.id(1) == root ? latest(turn, at: 80) : latest(childTurn, at: 85)
        case .listItems:
          if try fields.id(1) == child { return page([]) }
          if !fields.has(3) {
            return page(
              [signal(other, in: turn, kind: 4), signal(other, in: turn, at: 94)],
              next: Data([1]))
          }
          let n = try XCTUnwrap(fields.data(3).first)
          if n < 6 {
            XCTAssertTrue(first)
            return page([signal(other, in: turn, at: 90)], next: Data([n + 1]))
          }
          olderReads += 1
          return page([signal(child, in: turn, at: 89), signal(other, in: turn, at: 88)])
        case .readThread:
          XCTAssertEqual(try fields.id(1), child)
          childReads += 1
          return Wire.field(1, thread(child, parent: root))
        }
      }
      var cold = CloudThreads(now: 100, call: call)
      let partial = try cold.sample()
      XCTAssertEqual(partial.issue, "history-limit")
      XCTAssertEqual(partial.count, 1)
      first = false
      var warm = CloudThreads(now: 110, previous: cold.visits, call: call)
      let complete = try warm.sample()
      XCTAssertFalse(complete.partial)
      XCTAssertEqual(complete.count, 2)
      var next = CloudThreads(now: 120, previous: warm.visits, call: call)
      XCTAssertEqual(try next.sample().count, 2)
      XCTAssertEqual(olderReads, 1)
      XCTAssertEqual(childReads, 2)
    }

    func testDirectReaderOptInAndFallbackClock() throws {
      let config = try Settings.validated(Data(#"{"cloud":true}"#.utf8))
      XCTAssertNotEqual(config.cloudDetails, true)
      let enabled = try Settings.validated(Data(#"{"cloud":true,"cloudDetails":true}"#.utf8))
      XCTAssertTrue(enabled.cloudDetails == true)
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      var cache = try CloudStarts(path: url)
      defer { try! FileManager.default.removeItem(at: url) }
      XCTAssertEqual(try cache.resolve(["label"], now: 100, save: true), [100])
      XCTAssertEqual(try cache.resolve([], now: 110, save: true), [])
      XCTAssertEqual(try cache.resolve(["label"], now: 120, save: true), [120])
    }
  }

  extension ReaderRecoveryTests {
    @MainActor
    func testMissingCoverageMarksConfirmedWorkAsALowerBound() throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let now = Int(Date().timeIntervalSince1970)
      let sample = CloudActivity(turns: [
        .init(start: now - 80, updated: now, child: false, model: "gpt-5.5", effort: ""),
        .init(start: now - 60, updated: now, child: true, model: "gpt-5.5", effort: ""),
      ])
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: true),
        cloud: CloudReader { _, _ in sample })
      runtime.db.cycleBudget = 0
      let result = try runtime.read(elapsed: 0, preview: true)
      XCTAssertTrue(result.partial)
      XCTAssertEqual(result.card?.details, "Orchestrating 2+ agents")
      XCTAssertEqual(result.card?.payload["state"] as? String, "GPT-5.5")
      XCTAssertEqual(result.card?.start, now - 80)
    }

    @MainActor
    func testDirectCloudPayloadSelectsLongestLiveTurnAndNeverNamesTheOrigin() throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch(),model='gpt-5.5'")
      let now = Int(Date().timeIntervalSince1970)
      seed(history, "UPDATE thread_turns SET started_at=\(now - 50)")
      let sample = CloudActivity(turns: [
        .init(start: now - 80, updated: now, child: false, model: "gpt-6.3-astra", effort: "high"),
        .init(start: now - 60, updated: now, child: true, model: "gpt-6.2-sol", effort: "medium"),
      ])
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: true),
        cloud: CloudReader { _, _ in sample })
      let preview = try runtime.read(elapsed: 0, preview: true)
      XCTAssertEqual(preview.card?.details, "Orchestrating 3 agents")
      XCTAssertEqual(preview.card?.payload["state"] as? String, "GPT-5.5")
      XCTAssertEqual(preview.card?.start, now - 80)
      XCTAssertTrue(preview.summary.contains("cloudChildren=1"))
      XCTAssertFalse(
        try String(decoding: preview.packet, as: UTF8.self).lowercased().contains("cloud"))
      seed(history, "UPDATE thread_turns SET started_at=\(now - 100)")
      XCTAssertEqual(try runtime.read(elapsed: 5, preview: true).card?.start, now - 100)
      seed(history, "UPDATE thread_turns SET status='completed'")
      let remote = try runtime.read(elapsed: 10, preview: true)
      XCTAssertEqual(remote.card?.start, now - 80)
      XCTAssertEqual(remote.card?.details, "Orchestrating 2 agents")
      XCTAssertEqual(remote.card?.payload["state"] as? String, "GPT-6.3 Astra · High")
      XCTAssertFalse(
        try String(decoding: remote.packet, as: UTF8.self).lowercased().contains("cloud"))
    }
  }
#endif
