#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  final class Journal {
    struct Event: Decodable {
      let type: String
      let ordinal: Int
      let payload: Payload
      let recordedAt: Int?

      enum CodingKeys: String, CodingKey {
        case type, ordinal, payload, timestamp
      }

      init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        type = try fields.decode(String.self, forKey: .type)
        ordinal = try fields.decode(Int.self, forKey: .ordinal)
        payload = try fields.decode(Payload.self, forKey: .payload)
        if payload.type == "task_started",
          let timestamp = try? fields.decode(String.self, forKey: .timestamp),
          timestamp.utf8.count <= 64
        {
          let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
          let date =
            (try? fractional.parse(timestamp))
            ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
          recordedAt = date.flatMap { Int(exactly: $0.timeIntervalSince1970.rounded(.down)) }
        } else {
          recordedAt = nil
        }
      }

      struct Payload: Decodable {
        let type: String
        let turnID: String?
        let startedAt: Int?
        enum CodingKeys: String, CodingKey {
          case type
          case turnID = "turn_id"
          case startedAt = "started_at"
        }

        init(from decoder: Decoder) throws {
          let fields = try decoder.container(keyedBy: CodingKeys.self)
          type = try fields.decode(String.self, forKey: .type)
          let token = try fields.decodeIfPresent(String.self, forKey: .turnID)
          turnID = token.flatMap {
            $0.utf8.count == 36 && UUID(uuidString: $0) != nil ? $0 : nil
          }
          // A malformed optional timestamp cannot discard otherwise valid activity evidence.
          startedAt = try? fields.decode(Int.self, forKey: .startedAt)
        }
      }
      var running: Bool { payload.type == "task_started" }
    }

    private struct Witness {
      let start: Int64
      let count: Int
      let digest: Data
    }

    private struct Cursor {
      let device: dev_t
      let inode: ino_t
      let size: Int64
      let scannedDeep: Bool
      let modified: timespec
      let changed: timespec
      // Nil means the beginning of this partial line is outside the scan window.
      let position: Int64?
      let event: Event?
      let proof: Witness?
      let tail: Witness

      func unchanged(_ f: stat) -> Bool {
        size == f.st_size && modified.tv_sec == f.st_mtimespec.tv_sec
          && modified.tv_nsec == f.st_mtimespec.tv_nsec
          && changed.tv_sec == f.st_ctimespec.tv_sec && changed.tv_nsec == f.st_ctimespec.tv_nsec
      }
    }

    private let root: URL
    private let key = SymmetricKey(size: .bits256)
    private let witnessLength = 128
    private static func canonical(_ path: String) -> String? {
      guard let result = realpath(path, nil) else { return nil }
      defer { free(result) }
      return String(cString: result)
    }
    private var offsets = [String: Cursor]()
    private(set) var bytesRead = 0
    var limit = 32 * 1024 * 1024
    var deadline = TimeInterval.infinity
    init(root: URL) {
      self.root = root.resolvingSymlinksInPath().standardizedFileURL
    }
    func begin() { bytesRead = 0 }
    func prune(_ ids: Set<String>) { offsets = offsets.filter { ids.contains($0.key) } }

    static func latest(in bytes: Data) -> Event? {
      try? latestLine(in: bytes, deadline: .infinity)?.event
    }

    private static func latestLine(in bytes: Data, deadline: TimeInterval) throws
      -> (event: Event, range: Range<Int>)?
    {
      let decoder = JSONDecoder()
      let marker = Data("event_msg".utf8)
      var end = bytes.lastIndex(of: 10) ?? bytes.startIndex
      var remaining = 0
      while end > bytes.startIndex {
        if remaining == 0 {
          guard ProcessInfo.processInfo.systemUptime < deadline else { throw DatabaseError.budget }
          remaining = 256
        }
        remaining -= 1
        let start = bytes[..<end].lastIndex(of: 10).map { $0 + 1 } ?? bytes.startIndex
        defer { end = start > bytes.startIndex ? start - 1 : bytes.startIndex }
        guard bytes.range(of: marker, in: start..<end) != nil || bytes[start..<end].contains(92),
          let event = try? decoder.decode(Event.self, from: bytes[start..<end]),
          event.type == "event_msg", event.ordinal >= 0,
          ["task_started", "task_complete", "turn_aborted", "task_failed"].contains(
            event.payload.type)
        else { continue }
        return (event, start..<end)
      }
      return nil
    }

    private func witness(_ data: Data, at start: Int64) -> Witness {
      let code = HMAC<SHA256>.authenticationCode(for: data, using: key)
      return Witness(start: start, count: data.count, digest: Data(code))
    }

    private func block(_ file: FileHandle, from start: Int64, count: Int) throws -> Data {
      guard count > 0 else { return Data() }
      guard count <= limit - bytesRead, ProcessInfo.processInfo.systemUptime < deadline else {
        throw DatabaseError.budget
      }
      try file.seek(toOffset: UInt64(start))
      guard let data = try file.read(upToCount: count) else { throw DatabaseError.changed }
      bytesRead += data.count
      guard data.count == count else { throw DatabaseError.changed }
      return data
    }

    private func checkedTail(_ old: Cursor, file: FileHandle) throws -> Data? {
      let tail = try block(file, from: old.tail.start, count: old.tail.count)
      guard witness(tail, at: old.tail.start).digest == old.tail.digest else { return nil }
      if let proof = old.proof {
        let data = try block(file, from: proof.start, count: proof.count)
        guard witness(data, at: proof.start).digest == proof.digest else { return nil }
      }
      return tail
    }

    func read(id: String, path: String, deep: Bool) throws -> Event? {
      guard !path.isEmpty, !path.utf8.contains(0), path.hasSuffix(".jsonl") else { return nil }
      let fileURL = URL(fileURLWithPath: path, relativeTo: root).absoluteURL.standardizedFileURL
      guard let base = Self.canonical(root.path),
        let parent = Self.canonical(fileURL.deletingLastPathComponent().path),
        parent == base || parent.hasPrefix(base + "/"), fileURL.lastPathComponent.contains(id)
      else { return nil }
      let canonical = parent + "/" + fileURL.lastPathComponent
      let fd = open(canonical, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { return nil }
      defer { close(fd) }
      var f = stat()
      var actual = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      guard fstat(fd, &f) == 0, f.st_uid == geteuid(), f.st_mode & S_IFMT == S_IFREG,
        f.st_size >= 0, fcntl(fd, F_GETPATH, &actual) == 0,
        actual.prefix(while: { $0 != 0 }).map({ UInt8(bitPattern: $0) }).elementsEqual(
          canonical.utf8)
      else { return nil }
      let existing = offsets[id]
      let old = existing.flatMap {
        let sameFile = $0.device == f.st_dev && $0.inode == f.st_ino
        return sameFile && (!deep || $0.scannedDeep || $0.event != nil) ? $0 : nil
      }
      if let old, old.unchanged(f) { return old.event }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      let window: Int64 = deep ? 16 * 1024 * 1024 : 256 * 1024
      let floor = max(0, f.st_size - window)
      var start = floor
      var position: Int64?
      var event: Event?
      var proof: Witness?
      var prefix = Data()
      if let old, old.size >= floor, old.size < f.st_size,
        let verified = try checkedTail(old, file: file)
      {
        start = old.size
        prefix = verified
        position = old.position.flatMap { $0 >= floor ? $0 : nil }
        if let prior = old.proof, prior.start >= floor {
          event = old.event
          proof = prior
        }
      } else if floor == 0 {
        position = 0
      } else if try block(file, from: floor - 1, count: 1).first == 10 {
        position = floor
      }

      let delta = try block(file, from: start, count: Int(f.st_size - start))
      var tail = Data(prefix.suffix(max(0, witnessLength - delta.count)))
      tail.append(delta.suffix(witnessLength))
      if let newline = delta.lastIndex(of: 10) {
        let lines: Data
        let offset: Int64
        if let position {
          // Revisit a pending line only once its delimiter arrives.
          let pending = try block(file, from: position, count: Int(start - position))
          lines = pending.isEmpty ? delta : pending + delta
          offset = position
        } else {
          // Discard a line that began outside the bounded window, including any JSON suffix.
          let skip = (delta.firstIndex(of: 10) ?? newline) + 1
          lines = delta[skip...]
          offset = start
        }
        if let latest = try Self.latestLine(in: lines, deadline: deadline) {
          event = latest.event
          let signal = Data(latest.event.payload.type.utf8)
          let marker = lines.range(of: signal, in: latest.range)?.lowerBound
          let index = max(latest.range.lowerBound, (marker ?? latest.range.lowerBound) - 32)
          proof = witness(
            lines[index..<latest.range.upperBound].prefix(witnessLength), at: offset + Int64(index))
        }
        position = start + Int64(newline + 1)
      }
      var final = stat()
      let cursor = Cursor(
        device: f.st_dev, inode: f.st_ino, size: f.st_size, scannedDeep: deep,
        modified: f.st_mtimespec, changed: f.st_ctimespec, position: position, event: event,
        proof: proof, tail: witness(tail, at: f.st_size - Int64(tail.count)))
      guard fstat(fd, &final) == 0, cursor.unchanged(final) else { throw DatabaseError.changed }
      offsets[id] = cursor
      return event
    }
  }
#endif
