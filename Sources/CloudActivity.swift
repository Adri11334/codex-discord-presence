import Foundation

/// A sample contains either verified turns or the coarser terminal rows, never both.
struct CloudActivity: Equatable, Sendable {
  struct Work: Equatable, Sendable {
    let start: Int
    let updated: Int
    let child: Bool
    let model: String
    let effort: String
  }
  var working = [String]()
  var waiting = 0
  var ready = 0
  var inactive = 0
  var errors = 0
  var unknown = 0
  var incomplete = 0
  var turns: [Work]?
  var grouped = false
  var issue: String?
  var requests = 0
  var downloadKB = 0
  var count: Int { turns?.count ?? working.count }

  var partial: Bool { unknown > 0 || incomplete > 0 }
  var labels: [String]? {
    incomplete > 0 || (unknown > 0 && working.isEmpty) ? nil : working
  }

  private static let states = [
    "Working", "Needs input", "Ready", "Inactive", "Error", "Opening…",
    "Failed", "Stopped", "Waiting", "Done",
  ]

  mutating func add(label: String, status: String) {
    // Branches are arbitrary content. Only the leading field can be a status.
    guard !status.isEmpty, !status.hasSuffix(" ·") else {
      incomplete += 1
      return
    }
    let name = status.range(of: " · ").map { String(status[..<$0.lowerBound]) } ?? status
    switch name {
    case "Working":
      working.append(
        label.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
          .precomposedStringWithCanonicalMapping)
    case "Needs input": waiting += 1
    case "Ready": ready += 1
    case "Inactive", "Stopped", "Done", "Waiting": inactive += 1
    case "Error", "Failed": errors += 1
    case "Opening…": incomplete += 1
    default:
      if Self.states.contains(where: { $0.hasPrefix(name) }) {
        incomplete += 1
      } else {
        unknown += 1
      }
    }
  }
}

/// Cache only confirmed work or a complete overview. A redraw cannot renew a missing result.
struct CloudSnapshot {
  private var last: CloudActivity?
  private var checkedAt = 0

  mutating func accept(_ sample: CloudActivity, now: Int) {
    guard !sample.partial || sample.count > 0 else { return }
    last = sample
    checkedAt = now
  }

  func activity(now: Int) -> CloudActivity? {
    guard let last, now >= checkedAt else { return nil }
    let ttl = last.turns == nil ? (last.working.isEmpty && last.waiting == 0 ? 210 : 150) : 75
    return now - checkedAt <= ttl ? last : nil
  }

  mutating func record(_ sample: [String]?, now: Int) {
    if let sample { accept(CloudActivity(working: sample), now: now) }
  }
  func current(now: Int) -> [String]? { activity(now: now)?.working }
}
