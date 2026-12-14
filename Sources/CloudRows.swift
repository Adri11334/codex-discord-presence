import Foundation

enum CloudPolicy {
  static func interval(localActive: Bool, remote: Int?) -> Int {
    localActive || (remote ?? 0) > 0 ? 60 : 180
  }

  static func parse(_ data: Data) -> Int? { labels(data)?.count }

  static func labels(_ data: Data) -> [String]? {
    let clear = data.range(of: Data("\u{1B}[2J".utf8), options: .backwards)?.upperBound
    let range = (clear ?? data.startIndex)..<data.endIndex
    let marker = data.range(of: Data("☁".utf8), in: range)
    let start = max(range.lowerBound, (marker?.lowerBound ?? data.endIndex) - 512)
    return CloudRows.visible(String(decoding: data[start...], as: UTF8.self))
  }
}

enum CloudRows {
  static func count(_ screen: String) -> Int? { visible(screen)?.count }

  static func visible(_ screen: String) -> [String]? {
    var labels = [Int: String]()
    var states = [Int: String]()
    var line = -1
    var empty = false
    for part in screen.split(separator: "\u{1B}", omittingEmptySubsequences: false) {
      if part.hasPrefix("[2J") {
        labels.removeAll()
        states.removeAll()
        line = -1
        empty = false
        continue
      }
      let cursor = part.prefixMatch(of: #/^\[([0-9]+);[0-9]+H/#)
      if let cursor, let n = Int(cursor.1) {
        line = (1...120).contains(n) ? n : -1
      }
      if part.hasPrefix("[2K") {
        labels[line] = nil
        states[line] = nil
        states[line - 1] = nil
      }
      let value = part.replacing(#/^\[[0-9;]*[mHK]/#, with: "")
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if line > 0, let glyph = value.unicodeScalars.firstIndex(of: "☁") {
        let start = value.unicodeScalars.index(after: glyph)
        labels[line] = String(value.unicodeScalars[start...].drop(while: { $0 == "\u{FE0F}" }))
        states[line] = nil
        empty = false
      } else if labels[line] != nil {
        labels[line]?.append(contentsOf: value)
      } else if labels[line - 1] != nil {
        if cursor != nil || part.hasPrefix("[2K") { states[line - 1] = "" }
        if !trimmed.isEmpty { states[line - 1, default: ""].append(trimmed) }
      } else if trimmed == "No cloud agents" || trimmed == "No cloud sessions" {
        empty = true
      }
    }
    guard !labels.isEmpty else { return empty ? [] : nil }
    var result = [String]()
    for row in labels.keys.sorted() {
      switch states[row] {
      case "Working":
        let value = labels[row] ?? ""
        result.append(
          value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            .precomposedStringWithCanonicalMapping)
      case "Ready", "Failed", "Stopped", "Waiting", "Done": continue
      default: return nil
      }
    }
    return result
  }
}
