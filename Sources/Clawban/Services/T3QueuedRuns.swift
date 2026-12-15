import Foundation
import SQLite3

/// A thread's queued turns (messages sent while it was busy), read read-only from T3's state database, so a queued
/// message can be taken back with `T3Server.cancelQueued`.
enum T3QueuedRuns {
    struct Run: Equatable {
        var runID: String
        /// The queued message's text, when T3 has recorded it.
        var text: String?
    }

    /// The thread's queued runs, oldest first. Missing or unreadable database: empty. Never writes.
    static func queued(threadID: String, dbPath: String = T3Client.stateDBPath) -> [Run] {
        guard let lease = T3Database.acquire(dbPath) else { return [] }
        defer { lease.release() }
        let sql = """
            SELECT r.run_id, (SELECT json_extract(t.payload_json, '$.text') FROM orchestration_v2_projection_turn_items t
                              WHERE t.thread_id = r.thread_id AND t.type = 'user_message'
                                AND (t.turn_item_id = json_extract(r.payload_json, '$.userMessageId')
                                     OR json_extract(t.payload_json, '$.messageId') = json_extract(r.payload_json, '$.userMessageId'))
                              LIMIT 1)
            FROM orchestration_v2_projection_runs r
            WHERE r.thread_id = ?1 AND r.status = 'queued' ORDER BY r.ordinal
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(lease.db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var out: [Run] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0) else { continue }
            out.append(Run(runID: String(cString: id), text: sqlite3_column_text(stmt, 1).map { String(cString: $0) }))
        }
        return out
    }

    /// Which queued run is the `index`-th of `sentTexts` (Clawban's delivered queued messages, oldest first).
    /// Matches by text when T3 recorded it, else by position counted from the newest, since anything queued
    /// in T3 itself came before or after Clawban's sends rather than between them.
    static func match(index: Int, sentTexts: [String], runs: [Run]) -> String? {
        guard sentTexts.indices.contains(index) else { return nil }
        let want = sentTexts[index].trimmingCharacters(in: .whitespacesAndNewlines)
        let byText = runs.filter { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(want) == true && !want.isEmpty }
        if byText.count == 1 { return byText[0].runID }
        let fromEnd = sentTexts.count - 1 - index
        let i = runs.count - 1 - fromEnd
        return runs.indices.contains(i) ? runs[i].runID : nil
    }
}
