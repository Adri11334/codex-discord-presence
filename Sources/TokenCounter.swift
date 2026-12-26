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

  enum Failure: Error { case unavailable, invalidReply, timeout, unsupported }
  private let cache: URL
  private let save: @Sendable (Data, URL) throws -> Void
  private(set) var snapshot: Snapshot?
  private(set) var source = "unavailable"
  private var nextRead = 0
  private var retry = 60
  private(set) var pendingSave = false
  var needsInitialLoad: Bool { snapshot == nil && activeScope == nil }
  func due(at elapsed: Int) -> Bool { elapsed >= nextRead }
  private var activeScope: String?
  static let lifetimeSeconds = 6 * 3600

  init(
    cache: URL = Settings.directory.appendingPathComponent("account-usage-v2.json"),
    save: @escaping @Sendable (Data, URL) throws -> Void = { try PrivateFiles.save($0, to: $1) }
  ) {
    self.cache = cache
    self.save = save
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
    pendingSave = false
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

  mutating func refresh(
    now: Int, elapsed: Int? = nil, scope: String = "", refreshLead: Int = 0,
    confirm: () throws -> Void = {}, fetch: () throws -> Int
  ) throws {
    let clock = elapsed ?? now
    if activeScope != scope {
      if snapshot?.scope != scope { discard() }
      activeScope = scope
      nextRead = 0
    }
    guard clock >= nextRead else {
      if pendingSave, let snapshot { try persist(snapshot) }
      return
    }
    let total: Int
    do {
      total = try fetch()
      guard total >= 0 else { throw Failure.invalidReply }
    } catch Failure.unsupported {
      // Avoid retrying an unsupported usage method until the account changes or we restart.
      snapshot = nil
      pendingSave = false
      nextRead = .max
      source = "unsupported"
      return
    } catch {
      nextRead = clock + retry
      retry = min(900, retry * 2)
      source = snapshot == nil ? "unavailable" : "cached"
      return
    }
    try confirm()
    retry = 60
    let lead = min(max(0, refreshLead), Self.lifetimeSeconds - 1)
    nextRead = clock + (Self.lifetimeSeconds - lead)
    let fresh = Snapshot(total: total, fetchedAt: now, scope: scope)
    snapshot = fresh
    source = "account"
    try persist(fresh)
  }

  private mutating func persist(_ snapshot: Snapshot) throws {
    let encoded = try JSONEncoder().encode(snapshot)
    do {
      try save(encoded, cache)
      pendingSave = false
    } catch {
      // Retain a confirmed result in memory. Retry disk I/O without a second usage request.
      pendingSave = true
    }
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
