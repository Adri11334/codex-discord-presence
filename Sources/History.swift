#if os(macOS)
  import Foundation

  extension DB {
    func turn(_ id: String) throws -> [String]? {
      try query(
        """
        SELECT turn_id, started_at, status, rollout_ordinal
        FROM thread_turns WHERE thread_id=?
        ORDER BY rollout_ordinal DESC, started_at DESC, turn_id DESC LIMIT 1
        """, [.text(id)]
      ).first
    }

    /// Only a fixed category leaves SQLite. A malformed payload is local to this item.
    func action(_ id: String, turn: String?) throws -> String {
      guard let turn, UUID(uuidString: turn) != nil else { return "Thinking" }
      let category = try query(
        """
        WITH latest AS (
          SELECT item_type, item_json FROM thread_items WHERE thread_id=? AND turn_id=?
          ORDER BY rollout_ordinal DESC, item_type DESC LIMIT 1
        ), classified AS (
          SELECT item_type, CASE WHEN item_type='commandExecution' AND json_valid(item_json)
            THEN CASE WHEN json_type(item_json,'$.command')='text'
              THEN lower(trim(substr(json_extract(item_json,'$.command'),1,256))) || ' ' END
            END AS prefix FROM latest
        )
        SELECT CASE
          WHEN item_type='fileChange' THEN 'Writing code'
          WHEN item_type='webSearch' THEN 'Researching'
          WHEN item_type='commandExecution' AND (
            prefix LIKE 'swift test %' OR prefix LIKE 'pytest %' OR prefix LIKE 'python -m pytest %'
            OR prefix LIKE 'python3 -m pytest %' OR prefix LIKE 'npm test %'
            OR prefix LIKE 'pnpm test %' OR prefix LIKE 'yarn test %'
            OR prefix LIKE 'cargo test %' OR prefix LIKE 'go test %') THEN 'Running tests'
          WHEN item_type='commandExecution' THEN 'Running commands'
          WHEN item_type='mcpToolCall' THEN 'Using tools'
          WHEN item_type='imageGeneration' THEN 'Generating images'
          ELSE 'Thinking' END FROM classified
        """, [.text(id), .text(turn)])
      return category.first?.first ?? "Thinking"
    }
  }
#endif
