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
  var version: Int?
  var activityType: ActivityType?
  var applicationID: String?
  var showTokens: Bool?
  var cloud: Bool?
  var cloudDetails: Bool?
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
  static func inheritedBadge() -> Bool {
    if let value = ProcessInfo.processInfo.environment["PRESENCE_LEGACY_BADGE"] {
      return value == "1"
    }
    let url = home.appendingPathComponent("Library/LaunchAgents/local.codex-discord-presence.plist")
    guard let data = try? PrivateFiles.read(url, maxBytes: 16_384),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let environment = plist["EnvironmentVariables"] as? [String: String]
    else { return false }
    return environment["PRESENCE_LEGACY_BADGE"] == "1"
  }

  enum Invalid: String, Error {
    case unknownKey, invalidValue, applicationID, duration, priority, version
  }

  static func load(at folder: URL = directory, legacy: Bool = false) throws -> Settings {
    let path = folder.appendingPathComponent("config.json")
    let data = try PrivateFiles.read(path, maxBytes: 16_384) ?? Data("{}".utf8)
    return try validated(data, legacy: legacy)
  }

  static func validated(_ data: Data, legacy: Bool = false) throws -> Settings {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Invalid.invalidValue
    }
    let keys: Set<String> = [
      "version", "activityType", "applicationID", "showTokens", "cloud", "refreshSeconds",
      "priority", "idleSeconds", "staleSeconds", "cloudDetails",
    ]
    guard keys.isSuperset(of: object.keys) else { throw Invalid.unknownKey }
    guard !object.values.contains(where: { $0 is NSNull }) else { throw Invalid.invalidValue }
    var config = try JSONDecoder().decode(Self.self, from: data)
    guard (config.version ?? 1) == 1 else { throw Invalid.version }
    if let id = config.applicationID {
      guard let number = UInt64(id), number > 0, String(number) == id else {
        throw Invalid.applicationID
      }
    }
    guard (0...86400).contains(config.idleSeconds ?? 0),
      (0...86400).contains(config.staleSeconds ?? 300),
      (0...86400).contains(config.refreshSeconds ?? 45)
    else { throw Invalid.duration }
    guard config.order.count <= 64,
      config.order.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 96 })
    else { throw Invalid.priority }
    config.showTokens = config.showTokens ?? (legacy && config.version == nil)
    return config
  }
}

enum LocalPhase: String {
  case unverified, working, approval, input
  var waiting: Bool { self == .approval || self == .input }
}

struct Agent {
  let model: String
  let effort: String
  let action: String
  let start: Int
  let updated: Int
  var child = false
  var goal = false
  var phase: LocalPhase = .unverified
  static let levels = ["minimal", "low", "medium", "high", "xhigh", "max"]

  // Configuration may rank an alias but cannot make it a public display string.
  static let publicModels: Set<String> = [
    "gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra",
    "gpt-6", "gpt-5.5", "gpt-5.5-pro", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano",
    "gpt-5.3-codex", "gpt-5.3-codex-spark", "gpt-5.2-codex", "gpt-5.2",
    "gpt-5.1-codex", "gpt-5.1-codex-mini", "gpt-5.1", "gpt-5-codex",
    "gpt-5", "gpt-5-mini", "gpt-5-nano",
  ]
  var remote = false
  static func cloud(
    start: Int, updated: Int, child: Bool = false, model: String = "", effort: String = ""
  ) -> Agent {
    Agent(
      model: model, effort: effort, action: "Working", start: start, updated: updated,
      child: child, phase: .working, remote: true)
  }

  var label: String {
    guard Self.publicModels.contains(model) else { return "Codex" }
    let name = model.dropFirst(4).split(separator: "-").map { $0.capitalized }.joined(
      separator: " ")
    guard Self.levels.contains(effort) else { return "GPT-" + name }
    return "GPT-" + name + " · " + (effort == "xhigh" ? "Extra High" : effort.capitalized)
  }

  func rank(_ settings: Settings) -> (Int, Int, Int) {
    (
      -(settings.order.firstIndex(of: model) ?? settings.order.count),
      Self.levels.firstIndex(of: effort) ?? -1, updated
    )
  }
}
