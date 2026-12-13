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
    return String(
      format: "%.2f", locale: Locale(identifier: "en_US_POSIX"),
      Double(total / (scale / 100)) / 100) + (scale == 1_000_000_000 ? "B" : "T")
      + " tokens processed · Lifetime"
  }

  static func baseline(_ line: Data) throws -> Int? {
    guard line.prefix(200).range(of: Data(#""type":"token_count""#.utf8)) != nil else { return nil }
    let event = try JSONSerialization.jsonObject(with: line) as? [String: Any]
    guard let payload = event?["payload"] as? [String: Any],
      payload["type"] as? String == "token_count",
      let info = payload["info"] as? [String: Any],
      let usage = info["total_token_usage"] as? [String: Any],
      let last = info["last_token_usage"] as? [String: Any],
      let cumulative = usage["total_tokens"] as? Int,
      let delta = last["total_tokens"] as? Int
    else { return nil }
    // A fork can begin with a copy of the parent's latest token event.
    return cumulative == delta ? 0 : cumulative
  }

  #if os(macOS)
    private var inherited = [String: Int]()
    private let cache = Settings.directory.appendingPathComponent("baselines-v1.json")
    private let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first {
      FileManager.default.isExecutableFile(atPath: $0)
    }
    mutating func load() throws {
      if FileManager.default.fileExists(atPath: cache.path) {
        inherited = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: cache))
      }
    }

    private func scan(_ handle: FileHandle) throws -> Int? {
      var data = Data()
      while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
        data.append(chunk)
        while let end = data.firstIndex(of: 10) {
          if let count = try Self.baseline(data[..<end]) { return count }
          data.removeSubrange(...end)
        }
      }
      return nil
    }
    private func firstEvent(_ path: String) throws -> Int? {
      if FileManager.default.fileExists(atPath: path) {
        let f = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { f.closeFile() }
        return try scan(f)
      }
      guard let zstd, FileManager.default.fileExists(atPath: path + ".zst") else { return nil }
      let proc = Process()
      let pipe = Pipe()
      proc.executableURL = URL(fileURLWithPath: zstd)
      proc.arguments = ["-qdc", "--", path + ".zst"]
      proc.standardOutput = pipe
      proc.standardError = FileHandle.nullDevice
      try proc.run()
      defer {
        pipe.fileHandleForReading.closeFile()
        proc.waitUntilExit()
      }
      return try scan(pipe.fileHandleForReading)
    }

    mutating func count(_ db: CodexReader) throws -> (total: Int, excluded: Int) {
      let rows = try db.state.query(
        "SELECT id,rollout_path,tokens_used FROM threads WHERE tokens_used>0")
      var dirty = false
      var total = 0
      var excluded = 0
      for row in rows {
        let id = row[0]
        let path = row[1]
        if inherited[id] == nil, path.hasPrefix(db.root.path + "/"),
          URL(fileURLWithPath: path).lastPathComponent.contains(id), path.hasSuffix(".jsonl"),
          let base = try firstEvent(path)
        {
          inherited[id] = base
          dirty = true
        }
        guard let baseline = inherited[id], let current = Int(row[2]) else {
          excluded += 1
          continue
        }
        total += max(0, current - baseline)
      }
      if dirty {
        try FileManager.default.createDirectory(
          at: Settings.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(inherited).write(to: cache, options: .atomic)
      }
      return (total, excluded)
    }
  #endif
}
