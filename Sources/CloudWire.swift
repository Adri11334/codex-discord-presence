#if os(macOS)
  import Foundation

  /// Only the read-side fields used by cloud-client's discovery, activation and history messages.
  /// Unknown length-delimited fields stay opaque, including names, previews and item bodies.
  enum CloudWire {
    enum Failure: Error { case malformed, budget, identity, unavailable }
    private static let invalid = Failure.malformed

    struct Fields {
      private var numbers: [Int: [Int]] = [:]
      private var blobs: [Int: [Data]] = [:]

      init(_ bytes: Data) throws {
        var index = bytes.startIndex
        func integer() throws -> Int {
          var result = 0
          for shift in stride(from: 0, through: 56, by: 7) {
            guard index < bytes.endIndex else { throw invalid }
            let byte = bytes[index]
            index += 1
            result |= Int(byte & 127) << shift
            if byte < 128 { return result }
          }
          throw invalid
        }
        var count = 0
        while index < bytes.endIndex {
          let key = try integer()
          let field = key >> 3
          count += 1
          guard (1...536_870_911).contains(field), count <= 4096 else { throw invalid }
          let size: Int
          switch key & 7 {
          case 0:
            numbers[field, default: []].append(try integer())
            continue
          case 1: size = 8
          case 2: size = try integer()
          case 5: size = 4
          default: throw invalid
          }
          guard size <= bytes.endIndex - index else { throw invalid }
          if key & 7 == 2 { blobs[field, default: []].append(bytes[index..<(index + size)]) }
          index += size
        }
      }

      func all(_ tag: Int) -> [Data] { blobs[tag] ?? [] }
      func has(_ tag: Int) -> Bool { blobs[tag] != nil || numbers[tag] != nil }
      func number(_ tag: Int) throws -> Int {
        guard let values = numbers[tag], values.count == 1, blobs[tag] == nil else { throw invalid }
        return values[0]
      }
      func flags() throws -> [Int] {
        guard numbers[1] == nil else {
          guard blobs[1] == nil else { throw invalid }
          return numbers[1] ?? []
        }
        var values = [Int]()
        for bytes in all(1) {
          var value = 0
          var shift = 0
          for byte in bytes {
            guard shift <= 28 else { throw invalid }
            value |= Int(byte & 127) << shift
            shift += 7
            if byte < 128 {
              values.append(value)
              value = 0
              shift = 0
            }
          }
          guard shift == 0 else { throw invalid }
        }
        return values
      }
      func data(_ tag: Int) throws -> Data {
        guard let values = blobs[tag], values.count == 1, numbers[tag] == nil else { throw invalid }
        return values[0]
      }
      func nested(_ tag: Int) throws -> Fields { try Fields(data(tag)) }
      func text(_ tag: Int, limit: Int = 96) throws -> String {
        let bytes = try data(tag)
        guard bytes.count <= limit, let value = String(data: bytes, encoding: .utf8) else {
          throw invalid
        }
        return value
      }
      func id(_ tag: Int) throws -> UUID {
        guard let value = UUID(uuidString: try text(tag, limit: 36)) else { throw invalid }
        return value
      }
    }

    /// The four supported requests only have short positive integers and byte strings.
    static func field(_ tag: UInt8, _ bytes: Data) -> Data {
      var result = Data([tag << 3 | 2])
      var size = bytes.count
      while size > 127 {
        result.append(UInt8(size & 127) | 128)
        size >>= 7
      }
      result.append(UInt8(size))
      result.append(bytes)
      return result
    }

    static func id(_ tag: UInt8, _ uuid: UUID) -> Data {
      field(tag, Data(uuid.uuidString.lowercased().utf8))
    }

    static func list(_ cursor: Data?) -> Data {
      // 100 non-archived entries by descending update time, all originators.
      (cursor.map { field(1, $0) } ?? Data()) + Data([16, 100, 24, 2, 32, 2, 40, 0, 50, 0])
    }

    static func latest(_ thread: UUID) -> Data {
      // limit=1, descending, items_view=not_loaded.
      id(1, thread) + Data([24, 1, 32, 2, 42, 2, 8, 1])
    }

    static func items(_ thread: UUID, _ turn: UUID, cursor: Data?, incremental: Bool = false)
      -> Data
    {
      id(1, thread) + id(2, turn) + (cursor.map { field(3, $0) } ?? Data())
        + Data([32, incremental && cursor == nil ? 16 : 100, 40, 2])
    }

    struct Page {
      let rows: [Data]
      let next: Data?
      init(_ data: Data) throws {
        let envelope = try Fields(data)
        rows = try envelope.nested(1).all(1)
        guard rows.count <= 100 else { throw invalid }
        let cursor = try envelope.has(2) ? envelope.data(2) : Data()
        guard cursor.count <= 4096 else { throw invalid }
        next = cursor.isEmpty ? nil : Data(cursor)
      }
    }

    enum Phase { case working, waiting, idle, inactive, error, unknown }

    struct Thread {
      let id: UUID
      let parent: UUID?
      let phase: Phase
      let model: String
      let effort: String
      let updated: Int

      init(_ bytes: Data) throws {
        let row = try Fields(bytes)
        id = try row.id(14)
        parent = try row.has(19) ? row.id(19) : nil
        let status = try row.nested(29)
        let kinds = (1...4).filter { status.has($0) }
        guard kinds.count == 1 else { throw invalid }
        _ = try status.data(kinds[0])
        switch kinds[0] {
        case 1: phase = .inactive
        case 2: phase = .idle
        case 3: phase = .error
        default:
          let flags = try status.nested(4).nested(1)
          let raw = try flags.flags()
          phase =
            raw.isEmpty ? .working : (raw.allSatisfy { $0 == 1 || $0 == 2 } ? .waiting : .unknown)
        }
        let candidate = (try? row.text(15)) ?? ""
        model = Agent.publicModels.contains(candidate) ? candidate : ""
        let level = (try? row.text(23)) ?? ""
        effort = Agent.levels.contains(level) ? level : ""
        updated = try row.number(32)
      }
    }

    struct Turn {
      let id: UUID
      let start: Int
      init?(_ bytes: Data, now: Int) throws {
        let page = try Page(bytes)
        guard page.rows.count == 1 else { throw invalid }
        let row = try Fields(page.rows[0])
        switch try row.number(8) {
        case 1...3: return nil
        case 4: break
        default: throw invalid
        }
        guard !row.has(1) else { throw invalid }
        id = try row.id(4)
        start = try row.number(7)
        guard start > 0, start <= now + 5 else { throw invalid }
      }
    }

    struct Event {
      let time: Int?
      let children: [UUID]
      let terminal: Bool

      init(_ bytes: Data, turn: UUID) throws {
        let entry = try Fields(bytes)
        guard try entry.id(1) == turn else { throw invalid }
        let item = try entry.nested(2)
        time = try entry.has(3) ? entry.number(3) : (try? item.number(20))
        if item.has(12) {
          let signal = try item.nested(12)
          let kind = try signal.number(4)
          guard (1...4).contains(kind) else { throw invalid }
          children = [try signal.id(2)]
          terminal = kind == 3 || kind == 4
        } else if item.has(11) {
          let call = try item.nested(11)
          let receivers = try call.has(6) ? call.nested(6) : Fields(Data())
          guard !receivers.has(1) || !receivers.all(1).isEmpty else { throw invalid }
          children = try receivers.all(1).map { raw in
            guard raw.count == 36,
              let value = UUID(uuidString: String(decoding: raw, as: UTF8.self))
            else { throw invalid }
            return value
          }
          terminal = false
        } else {
          children = []
          terminal = false
        }
      }
    }
  }
#endif
