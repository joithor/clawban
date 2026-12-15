import Foundation
import SQLite3

/// The latest message the user typed themselves into each T3 thread (in T3's app, web or mobile), read read-only
/// from T3's state database. Messages Clawban, a mate or minion, or another thread sent are `createdBy: agent` in
/// T3 and never count.
enum T3UserMessages {
    struct Message: Equatable, Sendable {
        /// T3's turn item id: a new id is a new message.
        var id: String
        var text: String
    }

    /// Thread id → its latest user-typed message, for `threadIDs` that have one. Missing or unreadable database:
    /// empty. Never writes.
    static func latest(threadIDs: [String], dbPath: String = T3Client.stateDBPath) -> [String: Message] {
        guard !threadIDs.isEmpty, let lease = T3Database.acquire(dbPath) else { return [:] }
        defer { lease.release() }
        let db = lease.db
        // Newest first per thread, along T3's user_message index; the first row by the user wins.
        let sql = """
            SELECT turn_item_id, json_extract(payload_json, '$.text') FROM orchestration_v2_projection_turn_items
            WHERE thread_id = ?1 AND type = 'user_message' AND json_extract(payload_json, '$.createdBy') = 'user'
            ORDER BY ordinal DESC, turn_item_id DESC LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: Message] = [:]
        for threadID in threadIDs {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW, let id = sqlite3_column_text(stmt, 0) else { continue }
            let text = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            out[threadID] = Message(id: String(cString: id), text: text)
        }
        return out
    }

    /// The messages to report: a thread's latest user message whose id changed since the last look. A thread's first
    /// look only records it (messages from before Clawban was watching aren't news), and so does an empty one.
    static func newMessages(latest: [String: Message], seen: inout [String: String]) -> [String: Message] {
        var out: [String: Message] = [:]
        for (thread, message) in latest {
            let before = seen.updateValue(message.id, forKey: thread)
            guard let before, before != message.id,
                  !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            out[thread] = message
        }
        return out
    }
}
