import Foundation

struct CloudStarts {
  struct Entry: Codable, Equatable {
    let start: Int
    var seen: Int
    var absent: Bool?
  }
  static let limit = 512
  private var dates: [String: Entry] = [:]
  private let path: URL
  private var rebuild = false

  init(path: URL) throws {
    self.path = path
    do {
      guard let data = try PrivateFiles.read(path, maxBytes: 98_304) else { return }
      let entries = try JSONDecoder().decode([String: Entry].self, from: data)
      dates = Self.bounded(entries)
      rebuild = entries.count != dates.count
    } catch is DecodingError {
      // Old unsalted fingerprints are deliberately not imported.
      rebuild = true
    } catch PrivateFiles.Failure.oversized {
      rebuild = true
    }
  }

  private static func bounded(_ entries: [String: Entry]) -> [String: Entry] {
    let valid = entries.filter {
      !$0.key.isEmpty && $0.key.utf8.count <= 64
        && $0.value.start > 0 && $0.value.start <= $0.value.seen
    }
    guard valid.count > limit else { return valid }
    let recent = valid.sorted { ($0.value.seen, $0.key) > ($1.value.seen, $1.key) }
    return Dictionary(uniqueKeysWithValues: recent.prefix(limit).map { ($0.key, $0.value) })
  }

  mutating func resolve(_ keys: [String]?, now: Int, save: Bool) throws -> [Int] {
    let current = keys ?? []
    let occurrences = Dictionary(grouping: current, by: { $0 })
    var next = dates.filter { key, entry in
      let missing = entry.absent == true || (keys != nil && occurrences[key] == nil)
      return entry.seen <= now && now - entry.seen <= (missing ? 300 : 86400)
    }
    // A verified empty overview ends this run. Omission of one row may just be pagination.
    if keys?.isEmpty == true { next.removeAll() }
    if keys != nil {
      for key in next.keys where occurrences[key] == nil { next[key]?.absent = true }
    }
    let starts = current.map { key -> Int in
      guard !key.isEmpty, key.utf8.count <= 64, occurrences[key]?.count == 1 else { return now }
      let start = next[key]?.start ?? now
      if next[key] == nil || next[key]?.absent == true || now - (next[key]?.seen ?? 0) >= 60 {
        next[key] = Entry(start: start, seen: now)
      }
      return start
    }
    if save && (rebuild || next != dates) {
      dates = Self.bounded(next)
      rebuild = true
      try PrivateFiles.save(JSONEncoder().encode(dates), to: path)
      rebuild = false
    }
    return starts
  }
}
