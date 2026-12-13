import Foundation

struct Presence {
  let details: String
  let model: String
  let start: Int
  let tokens: Int
  let type: ActivityType

  var payload: [String: Any] {
    var assets = ["large_image": "codex_square", "large_text": "Codex"]
    if let badge = TokenCounter.badge(tokens) {
      assets["small_image"] = badge
      assets["small_text"] = TokenCounter.tooltip(tokens)
    }
    return [
      "type": type.code, "details": details, "state": model,
      "timestamps": ["start": start], "assets": assets,
    ]
  }
}
