import Foundation

enum ActivityType: String, Codable {
  case watching, playing, listening, competing
  var code: Int {
    switch self {
    case .watching: return 3
    case .playing: return 0
    case .listening: return 2
    case .competing: return 5
    }
  }
}

struct Settings: Codable {
  var activityType: ActivityType?
  var applicationID: String?
  var showTokens: Bool?
  var cloud: Bool?
  var refreshSeconds: Int?
  func refreshInterval(active: Bool) -> Int {
    active ? min(60, max(10, refreshSeconds ?? 45)) : 45
  }
  var priority: [String]?
  var idleSeconds: Int?
  var staleSeconds: Int?
  var appID: String { applicationID ?? "1581659052834947094" }
  var order: [String] {
    priority ?? ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra"]
  }
  static let home = FileManager.default.homeDirectoryForCurrentUser
  static let directory = home.appendingPathComponent(".config/codex-discord-presence")
  static func load() throws -> Settings {
    let path = directory.appendingPathComponent("config.json")
    guard FileManager.default.fileExists(atPath: path.path) else { return Settings() }
    return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: path))
  }
}

struct Agent {
  let model: String
  let effort: String
  let action: String
  let start: Int
  let updated: Int
  var child = false
  var goal = false
  static let levels = ["minimal", "low", "medium", "high", "xhigh", "max"]

  var label: String {
    guard
      model.wholeMatch(
        of: #/gpt-[0-9]+(?:\.[0-9]+)?(?:-(?:astra|sol|luna|terra|codex|mini|nano|spark|pro|high))*/#
      ) != nil
    else { return "Codex" }
    let name = model.dropFirst(4).split(separator: "-").map { $0.capitalized }.joined(
      separator: " ")
    let level = effort == "xhigh" ? "Extra High" : effort.capitalized
    return "GPT-" + name + (Self.levels.contains(effort) ? " · " + level : "")
  }

  func rank(_ settings: Settings) -> (Int, Int, Int) {
    (
      -(settings.order.firstIndex(of: model) ?? settings.order.count),
      Self.levels.firstIndex(of: effort) ?? -1, updated
    )
  }
}
