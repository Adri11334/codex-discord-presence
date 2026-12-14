#if os(macOS)
  import Darwin
  import Foundation

  final class Journal {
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
      let device: dev_t
      let inode: ino_t
      let size: Int64
      let scannedDeep: Bool
      let modified: timespec
      let changed: timespec
      let position: Int64
      let event: Event?

      func unchanged(_ f: stat) -> Bool {
        size == f.st_size && modified.tv_sec == f.st_mtimespec.tv_sec
          && modified.tv_nsec == f.st_mtimespec.tv_nsec
          && changed.tv_sec == f.st_ctimespec.tv_sec && changed.tv_nsec == f.st_ctimespec.tv_nsec
      }
    }

    private let root: URL
    private static func canonical(_ path: String) -> String? {
      guard let result = realpath(path, nil) else { return nil }
      defer { free(result) }
      return String(cString: result)
    }
    private var offsets = [String: Cursor]()
    private(set) var bytesRead = 0
    var limit = 32 * 1024 * 1024
    init(root: URL) {
      self.root = root.resolvingSymlinksInPath().standardizedFileURL
    }
    func begin() { bytesRead = 0 }
    func prune(_ ids: Set<String>) { offsets = offsets.filter { ids.contains($0.key) } }

    static func latest(in bytes: Data) -> Event? {
      let decoder = JSONDecoder()
      let marker = Data("event_msg".utf8)
      var end = bytes.lastIndex(of: 10) ?? bytes.startIndex
      while end > bytes.startIndex {
        let start = bytes[..<end].lastIndex(of: 10).map { $0 + 1 } ?? bytes.startIndex
        defer { end = start > bytes.startIndex ? start - 1 : bytes.startIndex }
        guard bytes.range(of: marker, in: start..<end) != nil,
          let event = try? decoder.decode(Event.self, from: bytes[start..<end]),
          event.type == "event_msg", event.ordinal >= 0,
          ["task_started", "task_complete", "turn_aborted", "task_failed"].contains(
            event.payload.type)
        else { continue }
        return event
      }
      return nil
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
      let previous = old.flatMap { $0.size < f.st_size ? $0 : nil }
      let window: Int64 = deep ? 16 * 1024 * 1024 : 256 * 1024
      let floor = max(0, f.st_size - window)
      var position = max(floor, previous?.position ?? 0)
      var event = previous.flatMap { $0.position >= floor ? $0.event : nil }
      let count = Int(f.st_size - position)
      guard count <= limit - bytesRead else { throw DatabaseError.budget }
      if count > 0 {
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try file.seek(toOffset: UInt64(position))
        guard let data = try file.read(upToCount: count), data.count == count else {
          throw DatabaseError.changed
        }
        bytesRead += data.count
        if let newline = data.lastIndex(of: 10) {
          event = Self.latest(in: data) ?? event
          position += Int64(newline + 1)
        }
      }
      offsets[id] = Cursor(
        device: f.st_dev, inode: f.st_ino, size: f.st_size, scannedDeep: deep,
        modified: f.st_mtimespec, changed: f.st_ctimespec, position: position, event: event)
      return event
    }
  }
#endif
