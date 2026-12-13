import Foundation

struct AgentTracker {
  private var started: Int?
  private var lastActive = 0
  private var last: Agent?

  mutating func update(_ agents: [Agent], settings: Settings, now: Int, total: Int) -> Presence? {
    if now - lastActive > (settings.idleSeconds ?? 300) {
      started = nil
      last = nil
    }
    if let selected = agents.max(by: { $0.rank(settings) < $1.rank(settings) }) {
      started = min(agents.map(\.start).min() ?? now, now)
      lastActive = now
      last = selected
    }
    guard let agent = last, let started else { return nil }
    let details: String
    switch agents.count {
    case 0: details = "Awaiting input"
    case 1: details = agent.goal ? "Working autonomously" : agent.action
    default: details = "Orchestrating \(agents.count) agents"
    }
    return Presence(
      details: details,
      model: agent.model.isEmpty && agent.action == "Working in the cloud"
        ? "Codex Cloud" : agent.label, start: started,
      tokens: settings.showTokens == false ? 0 : total,
      type: settings.activityType ?? .watching)
  }
}

// Restrict matching to cloud rows and their following status line. Never retain titles.
enum CloudRows {
  static func count(_ screen: String) -> Int? { visible(screen)?.count }

  static func visible(_ screen: String) -> [String]? {
    let rows = screen.split(separator: "\u{1B}", omittingEmptySubsequences: false)
    var cloudLine: Int?
    var working = [Int: String]()
    var label = ""
    var recognized = false
    var line = -1
    for part in rows {
      if let cursor = part.prefixMatch(of: #/^\[([0-9]+);[0-9]+H/#), let n = Int(cursor.1) {
        line = n
      }
      if part.unicodeScalars.contains("☁"), line > 0 {
        cloudLine = line
        label = ""
        continue
      }
      if cloudLine == line {
        label += part.replacing(#/^\[[0-9;]*[mH]/#, with: "")
        continue
      }
      guard let previous = cloudLine, line == previous + 1 else { continue }
      let text = part.replacing(#/^\[[0-9;]*[mH]/#, with: "").trimmingCharacters(in: .whitespaces)
      if text == "Working" {
        working[line] =
          label.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(
            in: CharacterSet(charactersIn: "…")
          ).precomposedStringWithCanonicalMapping
        recognized = true
      }
      if ["Ready", "Failed", "Stopped", "Waiting", "Done"].contains(text) {
        working.removeValue(forKey: line)
        recognized = true
      }
    }
    return recognized ? working.keys.sorted().compactMap { working[$0] } : nil
  }
}

struct CloudStarts {
  private var dates: [String: Int] = [:]
  private let path: URL

  init(path: URL) throws {
    self.path = path
    if FileManager.default.fileExists(atPath: path.path) {
      dates = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: path))
    }
  }

  mutating func resolve(_ keys: [String], now: Int, save: Bool) throws -> [Int] {
    let occurrences = Dictionary(grouping: keys, by: { $0 })
    var next = dates
    let starts = keys.map { key -> Int in
      guard !key.isEmpty, occurrences[key]?.count == 1 else { return now }
      if let known = dates[key], known > 0, known <= now { return known }
      next[key] = now
      return now
    }
    if save && next != dates {
      try JSONEncoder().encode(next).write(to: path, options: .atomic)
      dates = next
    }
    return starts
  }
}
