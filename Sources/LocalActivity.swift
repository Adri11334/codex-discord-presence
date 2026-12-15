#if os(macOS)
  import Foundation

  /// Follow only recorded parent/child relationships. An open edge is not a running turn.
  struct LocalActivity {
    let state: DB
    let selection: String
    let hasParent: Bool
    private let openEdge: String

    init(state: DB) throws {
      self.state = state
      let columns = Set(try state.query("PRAGMA table_info(thread_spawn_edges)").map { $0[1] })
      let child = columns.contains("child_thread_id")
      hasParent = child && columns.contains("parent_thread_id")
      openEdge = columns.contains("status") ? "AND e.status IS NOT 'closed'" : ""
      let hasPath = try state.query("PRAGMA table_info(threads)").contains {
        $0[1] == "rollout_path"
      }
      let path =
        hasPath ? "CASE WHEN length(CAST(rollout_path AS BLOB))<=4096 THEN rollout_path END" : "''"
      let edge = "FROM thread_spawn_edges e WHERE e.child_thread_id=t.id"
      let closed =
        child && columns.contains("status")
        ? "WHEN EXISTS(SELECT 1 \(edge) AND e.status='closed') THEN 'closed'" : ""
      let spawned = child ? "WHEN EXISTS(SELECT 1 \(edge)) THEN 'child'" : ""
      let parent =
        hasParent
        ? "(SELECT parent_thread_id \(edge) AND length(CAST(parent_thread_id AS BLOB))=36 LIMIT 1)"
        : "''"
      // Older versions have a literal source. Current builds also create internal subagents.
      selection = """
        SELECT id,
        CASE WHEN length(CAST(model AS BLOB))<=96 THEN model END,
        CASE WHEN length(CAST(reasoning_effort AS BLOB))<=32 THEN reasoning_effort END,
        CASE WHEN updated_at>=100000000000 THEN CAST(updated_at AS INTEGER)/1000
             ELSE CAST(updated_at AS INTEGER) END,
        CASE WHEN length(CAST(created_at AS BLOB))<=24 THEN created_at END,
        CASE \(closed)
          WHEN length(CAST(source AS BLOB))<=4096 AND CASE WHEN json_valid(source) THEN
            json_type(source,'$.subagent') IS NOT NULL
            AND json_type(source,'$.subagent.thread_spawn') IS NULL
            AND json_type(source,'$.subagent.threadSpawn') IS NULL
            AND json_extract(source,'$.subagent') IS NOT 'review' END THEN 'internal'
          \(spawned)
          WHEN length(CAST(source AS BLOB))<=4096 THEN CASE
            WHEN lower(source) IN ('subagent','"subagent"','subagentthreadspawn') THEN 'child'
            WHEN json_valid(source) THEN CASE
              WHEN json_type(source,'$.subagent') IS NOT NULL THEN 'child' END
          END END, \(path), \(parent)
        FROM threads t WHERE archived=0 AND length(CAST(id AS BLOB))=36
          AND typeof(updated_at) IN ('integer','real') AND
        """
    }

    func rows(for ids: [String], now: Int) throws -> [[String]] {
      var rows = [[String]]()
      for start in stride(from: 0, to: ids.count, by: 128) {
        let chunk = ids[start...].prefix(128)
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        let current = try state.query(
          selection + " id IN (\(placeholders))", chunk.map(DB.Value.text), maxRows: chunk.count)
        rows += current.filter { (0...now).contains(Int($0[3]) ?? -1) }
      }
      return rows
    }

    func descendants(of seeds: [String], excluding seen: Set<String>) throws -> [String] {
      guard hasParent, !seeds.isEmpty else { return [] }
      var discovered = Set<String>()
      for start in stride(from: 0, to: seeds.count, by: 128) {
        let batch = seeds[start...].prefix(128)
        let values = Array(repeating: "(?)", count: batch.count).joined(separator: ",")
        // UNION deduplicates before recursion, including cycles. LIMIT includes the seeds.
        let tree = try state.query(
          """
          WITH RECURSIVE tree(id) AS (
            VALUES \(values)
            UNION
            SELECT child_thread_id FROM thread_spawn_edges e JOIN tree ON e.parent_thread_id=tree.id
            WHERE length(CAST(child_thread_id AS BLOB))=36 \(openEdge) LIMIT 1025
          ) SELECT id FROM tree
          """, batch.map(DB.Value.text), maxRows: 1024)
        for row in tree where !seen.contains(row[0]) && UUID(uuidString: row[0]) != nil {
          discovered.insert(row[0])
          guard seen.count + discovered.count <= 1024 else { throw DatabaseError.budget }
        }
      }
      return discovered.sorted()
    }
  }
#endif
