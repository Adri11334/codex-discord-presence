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
    var start = max(range.lowerBound, (marker?.lowerBound ?? data.endIndex) - 512)
    while start < data.endIndex, data[start] & 0xC0 == 0x80 { start += 1 }
    guard let frame = String(data: data[start...], encoding: .utf8) else { return nil }
    return CloudRows.visible(frame)
  }
}

enum CloudRows {
  static func count(_ screen: String) -> Int? { visible(screen)?.count }

  private struct Field {
    var value = ""
    var origin = 0
    var next = 0
    var valid = true

    mutating func write(_ text: String, at column: Int, moved: Bool) {
      if moved && column <= origin { self = Field() }
      guard !text.isEmpty else { return }
      // The panel divider may be painted after the row, across a gap in its own column.
      if next > 0, column > next, text == "│" { return }
      if origin == 0 { origin = column }
      if moved, next > 0, column != next { valid = false }
      guard valid, value.utf8.count + text.utf8.count <= 1024 else {
        valid = false
        return
      }
      value += text
      next = column + text.count
    }

    var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
  }

  private struct Row {
    var icon: Int
    var label = Field()
    var state = Field()
  }

  private enum Activity {
    case working, inactive, unknown, incomplete

    init(_ text: String) {
      // The CLI can append context after a middle dot. Only the leading field is a state.
      let state: String
      if let separator = text.range(of: " · ") {
        state = String(text[..<separator.lowerBound])
      } else if text.isEmpty || text.hasSuffix(" ·") {
        self = .incomplete
        return
      } else {
        state = text
      }
      let inactive = ["Ready", "Failed", "Stopped", "Waiting", "Done"]
      if state == "Working" {
        self = .working
      } else if inactive.contains(state) {
        self = .inactive
      } else if "Working".hasPrefix(text) || inactive.contains(where: { $0.hasPrefix(text) }) {
        self = .incomplete
      } else {
        self = .unknown
      }
    }
  }

  private struct Frame {
    var rows = [Int: Row]()
    var line = 0
    var column = 1
    var empty = false

    mutating func consume(_ part: Substring, escaped: Bool) -> Bool {
      var text = part
      var moved = false
      if escaped {
        guard !part.isEmpty else { return false }
        if let position = part.prefixMatch(of: #/^\[([0-9]+);([0-9]+)H/#) {
          guard let row = Int(position.1), let col = Int(position.2),
            (1...120).contains(row), (1...200).contains(col)
          else { return false }
          line = row
          column = col
          moved = true
          text = part[position.range.upperBound...]
        } else if let code = part.prefixMatch(of: #/^\[[0-9;?]*[A-Za-z~]/#) {
          text = part[code.range.upperBound...]
          switch code.0 {
          case "[2J", "[3J":
            self = Frame()
          case "[2K", "[K", "[0K", "[1K":
            if let row = rows[line] {
              let erased =
                code.0 == "[2K" || (code.0 == "[1K" ? column >= row.icon : column <= row.icon)
              if erased {
                rows[line] = nil
              } else {
                rows[line]?.label = Field()
                rows[line]?.state = Field()
              }
            }
            rows[line - 1]?.state = Field()
          default:
            if code.0.last != "m" { line = 0 }
          }
        } else {
          // A trailing, incomplete control sequence is not a new successful observation.
          if part.hasPrefix("[") { return false }
          line = 0
          return true
        }
      }

      let fragment = text.prefix { !$0.isNewline }
      defer { if fragment.endIndex != text.endIndex { line = 0 } }
      let value = String(fragment)
      let trimmed = value.trimmingCharacters(in: .whitespaces)
      if rows.isEmpty, trimmed == "No cloud agents" || trimmed == "No cloud sessions" {
        empty = true
        return true
      }
      guard line > 0 else { return true }
      if let glyph = value.unicodeScalars.firstIndex(of: "☁") {
        let start = value.unicodeScalars.index(after: glyph)
        let icon = column + value.unicodeScalars[..<glyph].count
        let label = String(value.unicodeScalars[start...].drop(while: { $0 == "\u{FE0F}" }))
        var row = Row(icon: icon)
        row.label.write(label, at: icon + 2, moved: false)
        rows[line] = row
        column = icon + 2 + label.count
        empty = false
        return true
      }
      if let row = rows[line] {
        if column <= row.icon && (moved || !value.isEmpty) {
          rows[line] = nil
        } else if !value.isEmpty || moved {
          rows[line]?.label.write(value, at: column, moved: moved)
          rows[line]?.state = Field()
        }
      } else if rows[line - 1] != nil {
        rows[line - 1]?.state.write(value, at: column, moved: moved)
      }
      column += value.count
      return true
    }

    func labels() -> [String]? {
      guard !rows.isEmpty else { return empty ? [] : nil }
      var result = [String]()
      var unknown = false
      for key in rows.keys.sorted() {
        guard let row = rows[key], row.state.valid, row.label.valid else { return nil }
        switch Activity(row.state.trimmed) {
        case .working:
          result.append(
            row.label.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
              .precomposedStringWithCanonicalMapping)
        case .inactive: continue
        case .incomplete: return nil
        case .unknown: unknown = true
        }
      }
      // An unfamiliar state cannot prove the screen is idle or hide confirmed work.
      return unknown && result.isEmpty ? nil : result
    }
  }

  static func visible(_ screen: String) -> [String]? {
    var frame = Frame()
    var remaining = screen[...]
    var escaped = false
    var controls = 0
    while let boundary = remaining.firstIndex(of: "\u{1B}") {
      guard controls < 50_000, frame.consume(remaining[..<boundary], escaped: escaped) else {
        return nil
      }
      remaining = remaining[remaining.index(after: boundary)...]
      escaped = true
      controls += 1
    }
    guard frame.consume(remaining, escaped: escaped) else { return nil }
    return frame.labels()
  }
}
