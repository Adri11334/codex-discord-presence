import Foundation

struct TokenCounter {
  static func badge(_ total: Int) -> String? {
    switch total {
    case 1_000_000_000_000...: return "blue"
    case 100_000_000_000...: return "black"
    case 10_000_000_000...: return "silver"
    default: return nil
    }
  }

  static func tooltip(_ total: Int) -> String {
    let scale = total >= 1_000_000_000_000 ? 1_000_000_000_000 : 1_000_000_000
    let rounded = (Double(total) / Double(scale) * 100).rounded() / 100
    let ceiling = total < 100_000_000_000 ? 99.99 : (total < 1_000_000_000_000 ? 999.99 : rounded)
    return String(
      format: "%.2f", locale: Locale(identifier: "en_US_POSIX"),
      min(rounded, ceiling)) + (scale == 1_000_000_000 ? "B" : "T")
      + " tokens processed · Lifetime"
  }

  struct Snapshot: Codable, Equatable {
    let total: Int
    let fetchedAt: Int
    let scope: String
  }

  enum Failure: Error { case unavailable, invalidReply, timeout }
  private let cache: URL
  private(set) var snapshot: Snapshot?
  private(set) var source = "unavailable"
  private var nextRead = 0
  private var retry = 60
  private var activeScope: String?
  static let lifetimeSeconds = 6 * 3600

  init(cache: URL = Settings.directory.appendingPathComponent("account-usage-v2.json")) {
    self.cache = cache
  }

  mutating func load() throws {
    do {
      guard let data = try PrivateFiles.read(cache, maxBytes: 1024) else { return }
      let saved = try JSONDecoder().decode(Snapshot.self, from: data)
      guard saved.total >= 0, saved.fetchedAt > 0 else { return }
      snapshot = saved
      source = "cached"
    } catch is DecodingError {
      discard()
    } catch PrivateFiles.Failure.oversized {
      discard()
    }
  }

  mutating func discard() {
    snapshot = nil
    activeScope = nil
    source = "unavailable"
    nextRead = 0
    retry = 60
  }

  /// A disk snapshot is only a candidate, never sufficient to publish by itself.
  func verifiedTotal(for scope: String?, now: Int) -> Int? {
    guard let scope, !scope.isEmpty, let snapshot, snapshot.scope == scope,
      snapshot.fetchedAt <= now, now - snapshot.fetchedAt < Self.lifetimeSeconds
    else { return nil }
    return snapshot.total
  }

  mutating func refresh(now: Int, elapsed: Int? = nil, scope: String = "",
    fetch: () throws -> Int) throws {
    let clock = elapsed ?? now
    if activeScope != scope {
      if snapshot?.scope != scope { discard() }
      activeScope = scope
      nextRead = 0
    }
    guard clock >= nextRead else { return }
    let total: Int
    do {
      total = try fetch()
      guard total >= 0 else { throw Failure.invalidReply }
    } catch {
      nextRead = clock + retry
      retry = min(900, retry * 2)
      source = snapshot == nil ? "unavailable" : "cached"
      return
    }
    retry = 60
    nextRead = clock + Self.lifetimeSeconds
    let fresh = Snapshot(total: total, fetchedAt: now, scope: scope)
    snapshot = fresh
    source = "account"
    try PrivateFiles.save(JSONEncoder().encode(fresh), to: cache)
  }

  static func lifetime(_ reply: Data) throws -> Int {
    struct Response: Decodable {
      struct Result: Decodable {
        struct Summary: Decodable { let lifetimeTokens: Int }
        let summary: Summary
      }
      let id: Int
      let result: Result
    }
    let value = try JSONDecoder().decode(Response.self, from: reply)
    guard value.id == 2, value.result.summary.lifetimeTokens >= 0 else {
      throw Failure.invalidReply
    }
    return value.result.summary.lifetimeTokens
  }
}

#if os(macOS)
  import Darwin

  enum AccountUsage {
    static func read() throws -> Int {
      let cli =
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
      let task = Process()
      let input = Pipe()
      let output = Pipe()
      task.executableURL = URL(fileURLWithPath: cli)
      task.arguments = ["app-server"]
      task.currentDirectoryURL = Settings.home
      task.standardInput = input
      task.standardOutput = output
      task.standardError = FileHandle.nullDevice
      try task.run()
      defer {
        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.closeFile()
        if task.isRunning { task.terminate() }
        task.waitUntilExit()
      }
      let deadline = ProcessInfo.processInfo.systemUptime + 12
      var buffer = Data()
      func send(_ line: String) throws {
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
      }
      func response(_ id: Int) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while ProcessInfo.processInfo.systemUptime < deadline && buffer.count < 2_000_000 {
          while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            let object = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            guard object?["id"] as? Int == id else { continue }
            guard object?["result"] != nil, object?["error"] == nil else {
              throw TokenCounter.Failure.invalidReply
            }
            return line
          }
          let ready = poll(&descriptor, 1, 250)
          if ready == 0 { continue }
          guard ready > 0 else { throw TokenCounter.Failure.unavailable }
          let chunk = output.fileHandleForReading.availableData
          guard !chunk.isEmpty else { throw TokenCounter.Failure.unavailable }
          buffer.append(chunk)
        }
        throw TokenCounter.Failure.timeout
      }
      try send(
        #"{"method":"initialize","id":1,"params":{"clientInfo":{"name":"codex_presence","title":"Codex Presence","version":"0.1.0"}}}"#
      )
      _ = try response(1)
      try send(#"{"method":"initialized"}"#)
      try send(#"{"method":"account/usage/read","id":2,"params":{}}"#)
      return try TokenCounter.lifetime(response(2))
    }
  }
#endif
