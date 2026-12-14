import Foundation

struct AgentTracker {
  private var started: Int?
  private var lastActive = 0
  private var last: Agent?

  mutating func update(
    _ agents: [Agent], settings: Settings, now: Int, total: Int, elapsed: Int? = nil
  ) -> Presence? {
    let clock = elapsed ?? now
    let idle = settings.idleSeconds ?? 300
    if idle == 0 || clock < lastActive || clock - lastActive > idle {
      started = nil
      last = nil
    }
    let selected = agents.max { a, b in
      if a.remote != b.remote { return a.remote }
      if a.rank(settings) != b.rank(settings) { return a.rank(settings) < b.rank(settings) }
      return (a.label, a.start) < (b.label, b.start)
    }
    if let selected {
      started = min(agents.map(\.start).min() ?? now, now)
      lastActive = clock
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
      model: agent.remote
        ? "Codex Cloud" : agent.label, start: min(started, now),
      tokens: settings.showTokens == false ? 0 : total,
      type: settings.activityType ?? .watching)
  }
}
