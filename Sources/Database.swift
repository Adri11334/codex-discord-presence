#if os(macOS)
  import Darwin
  import Foundation
  import SQLite3

  enum DatabaseError: Error { case unavailable, incompatible, invalidValue, budget, changed }

  /// A cycle owns its handles. No handle or read transaction survives a poll.
  final class DB {
    struct Stamp: Equatable {
      let device: dev_t
      let inode: ino_t
      let size: off_t
      let seconds: Int
      let nanos: Int

      init?(_ path: String) {
        var file = stat()
        guard stat(path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return nil }
        device = file.st_dev
        inode = file.st_ino
        size = file.st_size
        seconds = file.st_ctimespec.tv_sec
        nanos = file.st_ctimespec.tv_nsec
      }
    }

    enum Value {
      case text(String)
      case number(Int)
    }
    private var db: OpaquePointer?
    private var prepared: [String: OpaquePointer] = [:]
    private let path: String
    private let original: Stamp
    private var deadline: TimeInterval
    private(set) var statementCount = 0

    init(_ url: URL, deadline: TimeInterval = .infinity) throws {
      path = url.path
      guard let stamp = Stamp(path) else { throw DatabaseError.unavailable }
      original = stamp
      self.deadline = deadline
      guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
        sqlite3_db_readonly(db, "main") == 1, sqlite3_busy_timeout(db, 100) == SQLITE_OK
      else {
        sqlite3_close(db)
        db = nil
        throw DatabaseError.unavailable
      }
      sqlite3_progress_handler(
        db, 2000,
        { raw in
          guard let raw else { return 1 }
          let reader = Unmanaged<DB>.fromOpaque(raw).takeUnretainedValue()
          return ProcessInfo.processInfo.systemUptime >= reader.deadline ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func within<T>(_ seconds: TimeInterval, _ body: () throws -> T) rethrows -> T {
      let overall = deadline
      deadline = min(overall, ProcessInfo.processInfo.systemUptime + seconds)
      defer { deadline = overall }
      return try body()
    }
    deinit {
      guard let db else { return }
      sqlite3_progress_handler(db, 0, nil, nil)
      for statement in prepared.values { sqlite3_finalize(statement) }
      sqlite3_close(db)
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
      if let stmt = prepared[sql] { return stmt }
      var result: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK,
        let stmt = result
      else {
        try checkGeneration()
        throw DatabaseError.incompatible
      }
      prepared[sql] = stmt
      return stmt
    }

    func query(_ sql: String, _ values: [Value] = [], maxRows: Int = 1024) throws -> [[String]] {
      guard ProcessInfo.processInfo.systemUptime < deadline else { throw DatabaseError.budget }
      let stmt = try statement(sql)
      defer {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
      }
      guard sqlite3_bind_parameter_count(stmt) == values.count else {
        throw DatabaseError.invalidValue
      }
      for (i, value) in values.enumerated() {
        let code: Int32
        switch value {
        case .number(let n): code = sqlite3_bind_int64(stmt, Int32(i + 1), Int64(n))
        case .text(let s):
          guard !s.utf8.contains(0) else { throw DatabaseError.invalidValue }
          code = sqlite3_bind_text(
            stmt, Int32(i + 1), s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard code == SQLITE_OK else { throw DatabaseError.invalidValue }
      }
      statementCount += 1
      var rows = [[String]]()
      while true {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
          guard rows.count < maxRows else { throw DatabaseError.budget }
          let row = try (0..<sqlite3_column_count(stmt)).map { i -> String in
            guard let p = sqlite3_column_text(stmt, i) else { return "" }
            let length = Int(sqlite3_column_bytes(stmt, i))
            guard length <= 4096 else { throw DatabaseError.invalidValue }
            return String(decoding: UnsafeBufferPointer(start: p, count: length), as: UTF8.self)
          }
          rows.append(row)
        case SQLITE_DONE: return rows
        case SQLITE_INTERRUPT: throw DatabaseError.budget
        default:
          try checkGeneration()
          throw DatabaseError.unavailable
        }
      }
    }

    func version() throws -> String {
      guard let result = try query("PRAGMA data_version").first?.first else {
        throw DatabaseError.unavailable
      }
      try checkGeneration()
      return result
    }

    func checkGeneration() throws {
      guard let current = Stamp(path), current.device == original.device,
        current.inode == original.inode
      else { throw DatabaseError.changed }
    }
  }
#endif
