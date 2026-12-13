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
      if started == nil { started = min(agents.map(\.start).min() ?? now, now) }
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
  static func count(_ screen: String) -> Int? {
    let rows = screen.split(separator: "\u{1B}", omittingEmptySubsequences: false)
    var cloudLine: Int?
    var working = Set<Int>()
    var recognized = false
    var line = -1
    for part in rows {
      if let cursor = part.prefixMatch(of: #/^\[([0-9]+);[0-9]+H/#), let n = Int(cursor.1) {
        line = n
      }
      if part.unicodeScalars.contains("☁"), line > 0 { cloudLine = line }
      guard let previous = cloudLine, line == previous + 1 else { continue }
      let text = part.replacing(#/^\[[0-9;]*[mH]/#, with: "").trimmingCharacters(in: .whitespaces)
      if text == "Working" {
        working.insert(line)
        recognized = true
      }
      if ["Ready", "Failed", "Stopped", "Waiting", "Done"].contains(text) {
        working.remove(line)
        recognized = true
      }
    }
    return recognized ? working.count : nil
  }
}
