import Foundation
import SQLite3

// The mate chat's transcript, read from T3's turn items.
//
// T3's CLI (`t3 thread show --json`) only returns message text, and T3 has no stream or watch command that
// Clawban can use without its own auth token. T3 does record every turn item (messages, reasoning, commands,
// tool calls, file edits, questions) in `orchestration_v2_projection_turn_items` in its state database and
// updates the rows in place while they run, so the panel reads that table read-only and incrementally.

/// An image shown in the transcript.
struct TranscriptImage: Hashable, Identifiable {
    var id: String
    var name: String
    var url: URL
    /// True when Clawban sent it as a file path in the message text (T3 got the path, not an image attachment).
    var sentAsPath: Bool
}

struct TranscriptTool: Hashable {
    enum Kind: String { case command, edit, mcp, search, web, subagent, other }
    var kind: Kind
    /// One-line summary such as "Ran `xcodebuild …`".
    var summary: String
    /// Full input (command, JSON arguments, pattern), shown when expanded.
    var input: String?
    /// Output, diff or result, shown when expanded. Capped at `MateTranscript.outputCap`.
    var output: String?
    /// Set when the agent drew a page in the chat (T3's `html_render`).
    var page: TranscriptHTMLPage?
}

/// A page T3 stored for an `html_render` call: `~/.t3/userdata/attachments/<attachmentID>.html`.
struct TranscriptHTMLPage: Hashable {
    var attachmentID: String
    var title: String
    var height: Int

    var url: URL? {
        guard !attachmentID.isEmpty, attachmentID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return MateTranscript.t3AttachmentsDir.appendingPathComponent(attachmentID + ".html")
    }
}

enum TranscriptItemStatus: String {
    case pending, running, waiting, completed, failed, interrupted, cancelled, unknown

    init(t3 raw: String) { self = TranscriptItemStatus(rawValue: raw) ?? .unknown }
    var isLive: Bool { self == .pending || self == .running || self == .waiting }
    var isBad: Bool { self == .failed || self == .interrupted || self == .cancelled }
}

struct TranscriptItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case message(isUser: Bool, text: String, images: [TranscriptImage], fromAgent: Bool)
        case reasoning(text: String)
        case tool(TranscriptTool)
        /// A question, approval or secret request for the user. With a `pending` form it can be answered in the chat
        /// while it waits, else only in T3.
        case request(text: String, pending: T3PendingRequest?)
        case notice(text: String, isError: Bool)
    }

    var id: String
    var ordinal: Int
    var status: TranscriptItemStatus
    var streaming: Bool
    var updatedAt: String
    var kind: Kind
}

/// One row of `orchestration_v2_projection_turn_items`.
struct T3TurnItemRow: Decodable, Equatable {
    var turn_item_id: String
    var ordinal: Int
    var type: String
    var status: String
    var updated_at: String
    var payload_json: String
}

/// The state of the thread's latest run, as the panel shows it.
enum MateRunState: Equatable {
    case idle, running, waitingForInput, done, failed(String?), interrupted

    var isActive: Bool { self == .running }
}

enum MateTranscript {
    /// The canvas each `clawban_canvas_publish` or `clawban_sketch` call drew (item id -> canvas id), for the latest
    /// call per canvas only: older calls of the same canvas would show the same live page again.
    static func inlineCanvases(_ items: [TranscriptItem]) -> [String: String] {
        var latest: [String: String] = [:]   // canvas id -> item id
        for item in items {
            guard case .tool(let t) = item.kind,
                  t.summary.contains("clawban_canvas_publish") || t.summary.contains("clawban_sketch"),
                  let out = t.output, let r = out.range(of: "Canvas id: ") else { continue }
            let id = String(out[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" })
            if !id.isEmpty { latest[id] = item.id }
        }
        return Dictionary(latest.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
    }

    static let outputCap = 6000

    static var attachmentsDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban/attachments", isDirectory: true)
    }

    static var t3AttachmentsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/attachments", isDirectory: true)
    }

    // MARK: Images sent as file paths

    static let pathMarkerPrefix = "[Attached image, sent as a file path. Open it to view it: "

    /// The line Clawban appends to a message for each image it sends as a file.
    static func pathMarker(for url: URL) -> String { pathMarkerPrefix + url.path + "]" }

    /// Splits Clawban's path markers out of a message: the remaining text, and the images they name.
    /// Also drops the inbox note Clawban appends to the user's messages (`InboxActions.busyNote`).
    static func extractPathImages(_ text: String) -> (text: String, images: [TranscriptImage]) {
        let text = stripInboxNote(text)
        guard text.contains(pathMarkerPrefix) else { return (text, []) }
        var kept: [Substring] = []
        var images: [TranscriptImage] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix(pathMarkerPrefix), l.hasSuffix("]") {
                let path = String(l.dropFirst(pathMarkerPrefix.count).dropLast())
                let url = URL(fileURLWithPath: path)
                images.append(TranscriptImage(id: path, name: url.lastPathComponent, url: url, sentAsPath: true))
            } else {
                kept.append(line)
            }
        }
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), images)
    }

    /// `text` without the inbox note Clawban appended (it's for the mate, not the user's bubble).
    static func stripInboxNote(_ text: String) -> String {
        guard let r = text.range(of: "\n\n" + InboxActions.busyNoteMarker) else { return text }
        let kept = String(text[..<r.lowerBound])
        // Image markers go before the note; keep any that follow it.
        let after = text[r.upperBound...].split(separator: "\n").filter { $0.hasPrefix(pathMarkerPrefix) }
        return ([kept] + after.map(String.init)).joined(separator: "\n")
    }

    // MARK: Parsing

    /// Turns one turn-item row into a transcript item. Nil for bookkeeping rows (checkpoints, stop requests)
    /// and types Clawban doesn't show.
    static func item(from row: T3TurnItemRow) -> TranscriptItem? {
        guard let p = (try? JSONSerialization.jsonObject(with: Data(row.payload_json.utf8))) as? [String: Any] else {
            return nil
        }
        let status = TranscriptItemStatus(t3: row.status)
        let streaming = (p["streaming"] as? Bool) ?? false
        func make(_ kind: TranscriptItem.Kind) -> TranscriptItem {
            TranscriptItem(id: row.turn_item_id, ordinal: row.ordinal, status: status, streaming: streaming,
                           updatedAt: row.updated_at, kind: kind)
        }
        let title = nonEmpty(p["title"] as? String)

        switch row.type {
        case "user_message":
            let raw = p["text"] as? String ?? ""
            let (text, pathImages) = extractPathImages(raw)
            let attached = (p["attachments"] as? [[String: Any]] ?? []).compactMap(t3Attachment)
            let fromAgent = (p["createdBy"] as? String).map { $0 != "user" } ?? false
            return make(.message(isUser: true, text: text, images: attached + pathImages, fromAgent: fromAgent))
        case "assistant_message":
            return make(.message(isUser: false, text: p["text"] as? String ?? "", images: [], fromAgent: false))
        case "reasoning":
            return make(.reasoning(text: p["text"] as? String ?? ""))
        case "command_execution":
            let cmd = p["input"] as? String ?? ""
            return make(.tool(TranscriptTool(kind: .command, summary: "Ran " + code(firstLine(cmd, max: 70)),
                                             input: cmd, output: cap(p["output"] as? String))))
        case "file_change":
            let file = p["fileName"] as? String ?? ""
            let diff = p["diffStr"] as? String
            let created = diff?.hasPrefix("--- /dev/null") == true
            let name = (file as NSString).lastPathComponent
            return make(.tool(TranscriptTool(kind: .edit, summary: (created ? "Created " : "Edited ") + code(name.isEmpty ? "file" : name),
                                             input: file, output: cap(diff))))
        case "dynamic_tool", "mcp_tool_call":
            let raw = p["toolName"] as? String ?? title ?? "tool"
            let name = raw.split(separator: "__").last.map(String.init) ?? raw
            return make(.tool(TranscriptTool(kind: .mcp, summary: "Called " + name,
                                             input: compactJSON(p["input"]), output: cap(toolOutput(p["output"])),
                                             page: name == "html_render" ? htmlPage(p["output"]) : nil)))
        case "file_search":
            let pattern = p["pattern"] as? String ?? title ?? ""
            let files = (p["results"] as? [[String: Any]] ?? []).compactMap { $0["fileName"] as? String }
            return make(.tool(TranscriptTool(kind: .search, summary: "Searched " + code(firstLine(pattern, max: 50)),
                                             input: pattern, output: cap(files.joined(separator: "\n")))))
        case "web_search":
            let q = (p["patterns"] as? [String])?.first ?? title ?? ""
            let results = (p["results"] as? [[String: Any]] ?? []).map {
                "\($0["title"] as? String ?? "")  \($0["url"] as? String ?? "")"
            }
            return make(.tool(TranscriptTool(kind: .web, summary: "Searched the web for " + code(firstLine(q, max: 50)),
                                             input: q, output: cap(results.joined(separator: "\n")))))
        case "subagent":
            return make(.tool(TranscriptTool(kind: .subagent, summary: "Subagent: " + (title ?? "task"),
                                             input: cap(p["prompt"] as? String), output: cap(p["result"] as? String))))
        case "user_input_request", "approval_request", "secret_request", "link_request":
            let pending = T3PendingRequest(turnItemType: row.type, turnItemID: row.turn_item_id, threadID: "", payload: p)
            return make(.request(text: requestText(type: row.type, payload: p), pending: pending))
        case "error":
            let msg = (p["failure"] as? [String: Any])?["message"] as? String ?? title ?? "Error"
            return make(.notice(text: msg, isError: true))
        case "notification":
            return nonEmpty(p["summary"] as? String).map { make(.notice(text: $0, isError: false)) }
        case "system_notice":
            return nonEmpty(p["message"] as? String ?? title).map { make(.notice(text: $0, isError: false)) }
        case "compaction":
            return make(.notice(text: "Context compacted", isError: false))
        case "run_interrupt_result":
            return make(.notice(text: p["message"] as? String ?? "Interrupted", isError: true))
        default:
            return nil   // checkpoint, run_interrupt_request, handoff, …
        }
    }

    /// Merges changed rows into `items` (kept sorted by ordinal). Unchanged items are left as they are, so
    /// SwiftUI only redraws rows that changed. Returns true if anything changed.
    @discardableResult
    static func merge(_ rows: [T3TurnItemRow], into items: inout [TranscriptItem]) -> Bool {
        var changed = false
        var index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        for row in rows {
            guard let item = item(from: row) else { continue }
            if let i = index[item.id] {
                if items[i] != item { items[i] = item; changed = true }
                continue
            }
            changed = true
            if let last = items.last, last.ordinal > item.ordinal {
                let at = items.firstIndex { $0.ordinal > item.ordinal } ?? items.endIndex
                items.insert(item, at: at)
                index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
            } else {
                items.append(item)
                index[item.id] = items.count - 1
            }
        }
        return changed
    }

    /// The newest request still waiting that can be answered in the chat.
    static func pendingRequest(_ items: [TranscriptItem]) -> T3PendingRequest? {
        for item in items.reversed() where item.status == .waiting {
            if case .request(_, let pending?) = item.kind, pending.canAnswerHere { return pending }
        }
        return nil
    }

    /// The newest questions still waiting for an answer.
    static func pendingQuestions(_ items: [TranscriptItem]) -> UserQuestions? {
        for item in items.reversed() where item.status == .waiting {
            if case .request(_, let pending?) = item.kind, case .question(let q) = pending.form { return q }
        }
        return nil
    }

    /// The transcript's text for a request: the questions and options, the command to approve, or what secret.
    /// Never a secret's value (T3 doesn't keep it in the turn item).
    static func requestText(type: String, payload p: [String: Any]) -> String {
        switch type {
        case "user_input_request":
            // Once answered, T3 keeps the answer on the item: `questionAnswer.answers`, question id to a string (or a
            // list for multi-select). Picked options get a check; anything else is what the user typed.
            let answers = (p["questionAnswer"] as? [String: Any])?["answers"] as? [String: Any] ?? [:]
            let qs = (p["questions"] as? [[String: Any]] ?? []).compactMap { q -> String? in
                guard let text = q["question"] as? String else { return nil }
                let opts = (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
                let answer = (q["id"] as? String).flatMap { answers[$0] }
                let given = ((answer as? [String]) ?? (answer as? String).map { [$0] } ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                let typed = given.filter { !opts.contains($0) }
                var lines = [text] + opts.map { (given.contains($0) ? "✓ " : "• ") + $0 }
                lines += typed.map { "✎ You wrote: " + $0 }
                return lines.joined(separator: "\n")
            }
            return qs.isEmpty ? "The mate asked a question." : qs.joined(separator: "\n\n")
        case "approval_request":
            let prompt = firstLine(p["prompt"] as? String ?? "", max: 200)
            return "Approval needed" + (prompt.isEmpty ? "" : ": " + code(prompt))
        case "secret_request":
            let label = nonEmpty(p["label"] as? String) ?? nonEmpty(p["title"] as? String) ?? "a secret"
            let outcome: String
            switch p["secretStatus"] as? String {
            case "saved": outcome = " (saved)"
            case "declined": outcome = " (declined)"
            case "cancelled": outcome = " (cancelled)"
            default: outcome = ""
            }
            return "Asked for " + label + outcome
        default:
            let what = nonEmpty(p["label"] as? String) ?? nonEmpty(p["url"] as? String)
            return "Asked to link an environment" + (what.map { ": " + $0 } ?? "")
        }
    }

    /// The run state shown in the panel, from the latest run's status and any open questions.
    static func runState(latestRunStatus: String?, items: [TranscriptItem]) -> MateRunState {
        let lastError: String? = items.last.flatMap {
            if case .notice(let text, true) = $0.kind { return text }
            return nil
        }
        if items.contains(where: { if case .request = $0.kind { return $0.status == .waiting }; return false }) {
            return .waitingForInput
        }
        switch latestRunStatus {
        case nil: return .idle
        case "queued", "preparing", "starting", "running": return .running
        case "waiting": return .waitingForInput
        case "completed": return .done
        case "failed": return .failed(lastError)
        case "interrupted", "cancelled": return .interrupted
        default: return .idle
        }
    }

    // MARK: Helpers

    private static func t3Attachment(_ a: [String: Any]) -> TranscriptImage? {
        guard (a["type"] as? String) == "image", let id = a["id"] as? String else { return nil }
        let name = a["name"] as? String ?? "image"
        var ext = (name as NSString).pathExtension
        if ext.isEmpty, let mime = a["mimeType"] as? String, let sub = mime.split(separator: "/").last { ext = String(sub) }
        if ext == "jpeg" { ext = "jpg" }
        var url = t3AttachmentsDir.appendingPathComponent(id).appendingPathExtension(ext.isEmpty ? "png" : ext)
        if !FileManager.default.fileExists(atPath: url.path) {
            // T3 names files <id>.<ext>; fall back to whatever extension is on disk.
            let alt = (try? FileManager.default.contentsOfDirectory(atPath: t3AttachmentsDir.path))?
                .first { $0.hasPrefix(id + ".") }
            if let alt { url = t3AttachmentsDir.appendingPathComponent(alt) }
        }
        return TranscriptImage(id: id, name: name, url: url, sentAsPath: false)
    }

    /// The page an `html_render` result points at. The result is `{content: "<json>", structuredContent: {htmlRender}}`.
    static func htmlPage(_ output: Any?) -> TranscriptHTMLPage? {
        func page(_ d: [String: Any]?) -> TranscriptHTMLPage? {
            guard let r = d?["htmlRender"] as? [String: Any], let id = r["attachmentId"] as? String else { return nil }
            return TranscriptHTMLPage(attachmentID: id, title: r["title"] as? String ?? "", height: (r["height"] as? Int) ?? 400)
        }
        func json(_ s: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
        }
        if let d = output as? [String: Any] {
            if let hit = page(d["structuredContent"] as? [String: Any]) { return hit }
            if let c = d["content"] as? String { return page(json(c)) }
            if let parts = d["content"] as? [[String: Any]] {
                for t in parts.compactMap({ $0["text"] as? String }) { if let hit = page(json(t)) { return hit } }
            }
            return page(d)
        }
        if let s = output as? String { return page(json(s)) }
        return nil
    }

    private static func toolOutput(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let parts = any as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }
            return texts.isEmpty ? compactJSON(parts) : texts.joined(separator: "\n")
        }
        return compactJSON(any)
    }

    private static func compactJSON(_ any: Any?) -> String? {
        guard let any, !(any is NSNull) else { return nil }
        if let s = any as? String { return s }
        guard JSONSerialization.isValidJSONObject(any),
              let d = try? JSONSerialization.data(withJSONObject: any, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return "\(any)"
        }
        return String(decoding: d, as: UTF8.self)
    }

    static func firstLine(_ s: String, max: Int) -> String {
        let line = s.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let multi = s.contains("\n")
        if trimmed.count > max { return String(trimmed.prefix(max)) + "…" }
        return multi ? trimmed + " …" : trimmed
    }

    private static func code(_ s: String) -> String { "`" + s.replacingOccurrences(of: "`", with: "'") + "`" }

    private static func cap(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s.count > outputCap ? String(s.prefix(outputCap)) + "\n… (\(s.count - outputCap) more characters)" : s
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }
}

/// Reads a thread's turn items and latest run status from T3's state database, read-only, on a background queue.
/// Keeps one connection open per thread and only fetches rows that changed since the last read.
final class T3TurnItemReader: @unchecked Sendable {
    let threadID: String
    private let queue = DispatchQueue(label: "clawban.t3-turn-items", qos: .userInitiated)
    private var db: OpaquePointer?
    /// Highest `updated_at` seen (ISO-8601 strings sort correctly).
    private var cursor: String?
    static let initialLimit = 300

    init(threadID: String) { self.threadID = threadID }

    deinit { if let db { sqlite3_close(db) } }

    struct Batch {
        var rows: [T3TurnItemRow]
        var latestRunStatus: String?
    }

    /// The first call returns the latest `initialLimit` items; later calls return rows updated since.
    func read() async throws -> Batch {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { cont.resume(returning: try self.readSync()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    private func readSync() throws -> Batch {
        if db == nil {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(T3Client.stateDBPath, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                sqlite3_close(handle)
                throw T3Error(message: "Couldn't open T3's state database.")
            }
            sqlite3_busy_timeout(handle, 1000)
            db = handle
        }
        let cols = "turn_item_id, ordinal, type, status, updated_at, payload_json"
        let rows: [T3TurnItemRow]
        if let cursor {
            // `>=` so rows written in the same millisecond as the cursor aren't missed; merge ignores repeats.
            rows = try query("SELECT \(cols) FROM orchestration_v2_projection_turn_items "
                             + "WHERE thread_id = ? AND updated_at >= ? ORDER BY ordinal", [threadID, cursor])
        } else {
            rows = try query("SELECT * FROM (SELECT \(cols) FROM orchestration_v2_projection_turn_items "
                             + "WHERE thread_id = ? ORDER BY ordinal DESC LIMIT \(Self.initialLimit)) ORDER BY ordinal",
                             [threadID])
        }
        if let maxUpdated = rows.map(\.updated_at).max(), maxUpdated > (cursor ?? "") { cursor = maxUpdated }
        let run = try? queryStrings("SELECT status FROM orchestration_v2_projection_runs WHERE thread_id = ? "
                                    + "ORDER BY ordinal DESC LIMIT 1", [threadID]).first
        return Batch(rows: rows, latestRunStatus: run)
    }

    private func prepare(_ sql: String, _ args: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
            throw T3Error(message: "T3's state database changed shape (\(msg)).")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), a, -1, transient) }
        return stmt
    }

    private func query(_ sql: String, _ args: [String]) throws -> [T3TurnItemRow] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var out: [T3TurnItemRow] = []
        func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(T3TurnItemRow(turn_item_id: col(0), ordinal: Int(sqlite3_column_int64(stmt, 1)), type: col(2),
                                     status: col(3), updated_at: col(4), payload_json: col(5)))
        }
        return out
    }

    private func queryStrings(_ sql: String, _ args: [String]) throws -> [String] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }
}
