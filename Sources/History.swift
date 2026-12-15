#if os(macOS)
  import Foundation

  extension DB {
    private func indexed(_ table: String) throws -> Bool {
      let result = try query(
        """
        SELECT 1 FROM pragma_index_list(?) AS i, pragma_index_info(i.name) AS c
        WHERE i.partial=0 AND c.seqno=0 AND c.name='thread_id' LIMIT 1
        """, [.text(table)])
      return !result.isEmpty
    }

    private static let turnFields = """
      CASE WHEN length(CAST(turn_id AS BLOB))=36 THEN turn_id END,
      CASE WHEN length(CAST(started_at AS BLOB))<=24 THEN started_at END,
      CASE WHEN status='inProgress' THEN 'inProgress' ELSE 'inactive' END,
      CASE WHEN length(CAST(rollout_ordinal AS BLOB))<=20 THEN rollout_ordinal END
      """
    private static let turnOrder = "rollout_ordinal DESC, started_at DESC, turn_id DESC"

    func turns(_ ids: [String]) throws -> [String: [String]] {
      var result = [String: [String]]()
      if try ids.count <= 8 || indexed("thread_turns") {
        for id in ids {
          result[id] = try query(
            """
            SELECT \(Self.turnFields) FROM thread_turns WHERE thread_id=?
            ORDER BY \(Self.turnOrder) LIMIT 1
            """, [.text(id)]
          ).first
        }
        return result
      }

      // Without a leading index, limit full scans to one per batch of candidates.
      for start in stride(from: 0, to: ids.count, by: 128) {
        let batch = ids[start...].prefix(128)
        let keys = Array(repeating: "?", count: batch.count).joined(separator: ",")
        let rows = try query(
          """
          WITH ranked AS (
            SELECT thread_id,turn_id,started_at,status,rollout_ordinal,
              row_number() OVER (PARTITION BY thread_id ORDER BY \(Self.turnOrder)) AS place
            FROM thread_turns WHERE thread_id IN (\(keys))
          )
          SELECT thread_id, \(Self.turnFields) FROM ranked WHERE place=1
          """, batch.map(Value.text), maxRows: batch.count)
        for row in rows { result[row[0]] = Array(row.dropFirst()) }
      }
      return result
    }

    /// Restrict results to known edges before ranking. Never return the collab prompt or message.
    func childSignals(_ edges: [ChildSignal.Edge], now: Int) throws -> [String: ChildSignal] {
      guard !edges.isEmpty else { return [:] }
      let columns = Set(try query("PRAGMA table_info(thread_items)").map { $0[1] })
      guard columns.contains("created_at_ms") else { return [:] }
      let stamp =
        columns.contains("completed_at_ms")
        ? """
        CASE WHEN item_type='collabAgentToolCall' AND completed_at_ms>=created_at_ms
          THEN completed_at_ms ELSE created_at_ms END
        """ : "created_at_ms"
      let ordinal =
        columns.contains("updated_at_ordinal")
        ? "max(rollout_ordinal,coalesce(updated_at_ordinal,rollout_ordinal))" : "rollout_ordinal"
      var signals = [String: ChildSignal]()
      for start in stride(from: 0, to: edges.count, by: 128) {
        let batch = edges[start...].prefix(128)
        let keys = Array(repeating: "(?,?,?)", count: batch.count).joined(separator: ",")
        let rows = try query(
          """
          WITH wanted(parent,child,earliest) AS (VALUES \(keys)),
          owners AS (SELECT parent,min(earliest) AS cutoff FROM wanted GROUP BY parent),
          events AS NOT MATERIALIZED (
            SELECT thread_id,turn_id,\(ordinal) AS seq,\(stamp) AS stamp,item_type,
              CASE WHEN length(CAST(item_json AS BLOB))<=1048576 THEN
                CASE WHEN json_valid(item_json) THEN item_json END END AS payload
            FROM owners JOIN thread_items ON thread_id=parent
            WHERE item_type IN ('subAgentActivity','collabAgentToolCall')
              AND \(stamp) BETWEEN cutoff AND ?
          ), reports AS (
            SELECT thread_id,turn_id,seq,stamp,
              json_extract(payload,'$.agentThreadId') AS agent,
              json_extract(payload,'$.kind') AS kind
            FROM events WHERE item_type='subAgentActivity'
            UNION ALL
            SELECT thread_id,turn_id,seq,stamp,j.key,
              CASE WHEN j.type='object' THEN json_extract(j.value,'$.status') END
            FROM events,json_each(payload,'$.agentsStates') j
            WHERE item_type='collabAgentToolCall'
              AND json_extract(payload,'$.senderThreadId')=thread_id
          ), ranked AS (
            SELECT parent,child,kind,stamp,
              CASE WHEN length(CAST(turn_id AS BLOB))=36 THEN turn_id END AS turn,
              row_number() OVER (PARTITION BY child ORDER BY seq DESC, stamp DESC,
                  kind IN ('started','running') ASC) AS place
            FROM reports JOIN wanted ON parent=thread_id AND child=agent
            WHERE stamp>=earliest
              AND kind IN ('started','running','interrupted','completed','errored','shutdown')
          )
          SELECT parent,child,kind,stamp,turn FROM ranked WHERE place=1
          """,
          batch.flatMap { [Value.text($0.parent), .text($0.child), .number($0.since)] }
            + [.number(now * 1000 + 999)], maxRows: batch.count)
        for row in rows {
          guard let ms = Int(row[3]) else { continue }
          signals[row[1]] = ChildSignal(parent: row[0], kind: row[2], ms: ms, turn: row[4])
        }
      }
      return signals
    }

    private static let classification = """
      CASE WHEN item_type='commandExecution'
        AND length(CAST(item_json AS BLOB))<=1048576 THEN CASE WHEN json_valid(item_json)
        THEN CASE WHEN json_type(item_json,'$.command')='text'
          THEN lower(trim(substr(json_extract(item_json,'$.command'),1,256))) || ' ' END
        END END AS prefix
      """
    private static let category = """
      CASE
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
        WHEN item_type='collabAgentToolCall' THEN 'Coordinating agents'
        WHEN item_type='sleep' THEN 'Waiting for a task'
        WHEN item_type='contextCompaction' THEN 'Compacting context'
        ELSE 'Thinking' END
      """

    /// Only fixed categories leave SQLite. Only requested (thread, turn) pairs can contribute.
    func actions(_ pairs: [(String, String)]) throws -> [String: String] {
      var result = [String: String]()
      if try pairs.count <= 8 || indexed("thread_items") {
        for (id, turn) in pairs {
          let row = try query(
            """
            WITH latest AS (
              SELECT item_type, item_json FROM thread_items WHERE thread_id=? AND turn_id=?
              ORDER BY rollout_ordinal DESC, item_type DESC LIMIT 1
            ), classified AS (
              SELECT item_type, \(Self.classification) FROM latest
            )
            SELECT \(Self.category) FROM classified
            """, [.text(id), .text(turn)])
          result[id] = row.first?.first
        }
        return result
      }

      for start in stride(from: 0, to: pairs.count, by: 128) {
        let batch = pairs[start...].prefix(128)
        let keys = Array(repeating: "(?,?)", count: batch.count).joined(separator: ",")
        let rows = try query(
          """
          WITH ranked AS (
            SELECT thread_id, item_type, \(Self.classification),
              row_number() OVER (
                PARTITION BY thread_id ORDER BY rollout_ordinal DESC, item_type DESC
              ) AS place
            FROM thread_items WHERE (thread_id,turn_id) IN (VALUES \(keys))
          )
          SELECT thread_id, \(Self.category) FROM ranked WHERE place=1
          """, batch.flatMap { [Value.text($0.0), Value.text($0.1)] }, maxRows: batch.count)
        for row in rows { result[row[0]] = row[1] }
      }
      return result
    }
  }
#endif
