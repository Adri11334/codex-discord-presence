import Foundation

enum RestingState: String {
  case waiting, approval, ready, inactive, error, unavailable

  init(overview: CloudActivity?, degraded: Bool, local: LocalPhase? = nil) {
    guard let overview, !degraded, !overview.partial else {
      self = .unavailable
      return
    }
    if local == .approval {
      self = .approval
    } else if local == .input || overview.waiting > 0 {
      self = .waiting
    } else if overview.errors > 0 {
      self = .error
    } else if overview.inactive > 0 && overview.ready == 0 {
      self = .inactive
    } else {
      self = .ready
    }
  }

  var details: String {
    switch self {
    case .waiting: return "Awaiting input"
    case .approval: return "Awaiting approval"
    case .ready: return "Ready"
    case .inactive: return "Inactive"
    case .error: return "Activity paused"
    case .unavailable: return "Activity unavailable"
    }
  }
}

struct AgentTracker {
  private var started: Int?
  private var lastActive = 0
  private var last: Agent?

  mutating func update(
    _ agents: [Agent], settings: Settings, now: Int, total: Int, elapsed: Int? = nil,
    resting: RestingState = .waiting, waitingAgent: Agent? = nil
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
    let responding = agents.isEmpty && (resting == .waiting || resting == .approval)
    let model = responding ? waitingAgent ?? agent : agent
    let remote = model.remote || (responding && settings.cloud == true && waitingAgent == nil)
    return Presence(
      details: Self.details(agents, selected: agent, resting: resting),
      model: remote
        ? "Codex Cloud" : model.label, start: min(started, now),
      tokens: settings.showTokens == false ? 0 : total,
      type: settings.activityType ?? .watching)
  }

  private static func details(_ agents: [Agent], selected: Agent, resting: RestingState) -> String {
    guard !agents.isEmpty else { return resting.details }
    if agents.count == 1 { return selected.goal ? "Working autonomously" : selected.action }
    let remote = agents.filter(\.remote).count
    let children = agents.filter(\.child).count
    let roots = agents.count - remote - children
    if remote == 0 && roots == 1 && children > 0 { return "Orchestrating \(agents.count) agents" }
    if remote == agents.count { return "Working in \(remote) cloud sessions" }
    let groups = [(roots, "local session"), (children, "subagent"), (remote, "cloud session")]
    return groups.compactMap { count, noun -> String? in
      guard count > 0 else { return nil }
      return "\(count) " + noun + (count > 1 ? "s" : "")
    }.joined(separator: " · ")
  }
}
