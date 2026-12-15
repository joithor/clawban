import Foundation
import SQLite3

/// Why a thread's latest run failed, read read-only from T3's state database. `t3 thread show` only says
/// "failed"; the error itself (e.g. `git worktree add failed (branch_already_exists)`) is a turn item of the run.
enum T3Failures {
    struct Failure: Equatable, Sendable {
        /// T3's heading, e.g. "Workspace preparation failed".
        var title: String?
        var message: String?
        /// e.g. `workspace_preparation_failed`; often nil.
        var code: String?
        /// e.g. `validation_error`, `provider_error`.
        var errorClass: String?
        var failedAt: Date?
    }

    /// The thread's latest run, if it failed. Missing or unreadable database, or a run that didn't fail: nil.
    /// Never writes.
    static func latest(threadID: String, dbPath: String = T3Client.stateDBPath) -> Failure? {
        guard let lease = T3Database.acquire(dbPath) else { return nil }
        defer { lease.release() }
        let db = lease.db
        let sql = """
            SELECT r.completed_at,
                   json_extract(e.payload_json, '$.title'),
                   json_extract(e.payload_json, '$.failure.message'),
                   json_extract(e.payload_json, '$.failure.code'),
                   json_extract(e.payload_json, '$.failure.class')
            FROM (SELECT run_id, status, completed_at FROM orchestration_v2_projection_runs
                  WHERE thread_id = ?1 ORDER BY ordinal DESC LIMIT 1) r
            LEFT JOIN orchestration_v2_projection_turn_items e
              ON e.thread_id = ?1 AND e.run_id = r.run_id AND e.type = 'error' AND e.status = 'failed'
            WHERE r.status = 'failed'
            ORDER BY e.updated_at DESC, e.ordinal DESC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, threadID, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return Failure(title: text(1), message: text(2), code: text(3), errorClass: text(4),
                       failedAt: text(0).flatMap(T3Visits.parse))
    }

    // MARK: Wording

    /// The stored failure text: the T3 title and message, e.g. "Workspace preparation failed: … (branch_already_exists)".
    static func describe(_ f: Failure?) -> String {
        guard let f else { return genericMessage }
        switch (f.title, f.message) {
        case let (t?, m?): return m.hasPrefix(t) ? m : "\(t): \(m)"
        case let (nil, m?): return m
        case let (t?, nil): return t
        case (nil, nil): return genericMessage
        }
    }

    static let genericMessage = "The agent's run failed in T3 (no error details)."

    /// A short line for the card, e.g. "Workspace setup failed: branch already exists".
    static func summary(_ failure: String?) -> String {
        guard let failure, failure != genericMessage else { return "Agent failed" }
        let lower = failure.lowercased()
        if lower.contains("branch_already_exists") { return "Workspace setup failed: branch already exists" }
        if layoutUnapproved(lower) { return "Workspace setup failed: worktree command not approved" }
        if lower.contains("worktree layout command") { return "Workspace setup failed: worktree command failed" }
        if lower.hasPrefix("workspace preparation failed") { return "Workspace setup failed" }
        if lower.contains("provider could not start") { return "Provider couldn't start the turn" }
        // T3's own title, the text before the first colon.
        let head = failure.split(separator: ":", maxSplits: 1).first.map(String.init) ?? failure
        return MateNotifications.oneLine(head, limit: 60)
    }

    /// What to do about it, for the mate and the card panel.
    static func suggestedFix(_ failure: String?, branch: String? = nil) -> String {
        if let failure, failure.lowercased().contains("branch_already_exists") {
            let name = branch.map { " (\($0))" } ?? ""
            return "A git branch with this name\(name) already exists, often from an earlier attempt on this card. "
                + "Check nothing still needs it, delete or rename it, then Retry in T3."
        }
        if let failure {
            let lower = failure.lowercased()
            if layoutUnapproved(lower) {
                return "This repo makes its worktrees with its own command (worktreeLayout in t3.json, e.g. Clove), "
                    + "and T3 runs it only once it's approved. Approve it in T3 Code (the project's settings, "
                    + "Worktree layout), then Retry in T3."
            }
            if lower.contains("worktree layout command") {
                return "The worktreeLayout command in the repo's t3.json failed. If it's Clove's, check clove is "
                    + "installed and `clove init` has run in the repo, then Retry in T3."
            }
        }
        return "Check the error, then Retry in T3."
    }

    /// T3 refused to run a repo's `worktreeLayout` command because nobody approved its current text.
    private static func layoutUnapproved(_ lower: String) -> Bool {
        lower.contains("worktreelayout in t3.json") && lower.contains("approved")
    }
}
