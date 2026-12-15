import Foundation
import SQLite3

/// The ways a T3 thread stops and waits on the user.
enum T3RequestKind: String, Codable {
    /// A command or tool call the provider couldn't auto-approve (`approval_request`).
    case approval
    /// A question the agent asked (`user_input_request`).
    case question
    /// A password, token or other secret the agent asked for (`secret_request`).
    case secret
    /// A request to link another T3 environment (`link_request`). Only T3 can answer it.
    case link

    init?(turnItemType: String) {
        switch turnItemType {
        case "approval_request": self = .approval
        case "user_input_request": self = .question
        case "secret_request": self = .secret
        case "link_request": self = .link
        default: return nil
        }
    }

    /// What the card and the notification say, e.g. "Approve a command?".
    var headline: String {
        switch self {
        case .approval: return "Needs your approval"
        case .question: return "Asked you a question"
        case .secret: return "Needs a secret from you"
        case .link: return "Needs a linked environment"
        }
    }

    var symbol: String {
        switch self {
        case .approval: return "checkmark.shield.fill"
        case .question: return "questionmark.bubble.fill"
        case .secret: return "key.fill"
        case .link: return "link"
        }
    }
}

/// A command or tool call waiting for the user's OK, answered with `runtime-request.respond` and a `decision`.
struct T3Approval: Equatable {
    struct Option: Equatable {
        /// T3's `ProviderApprovalDecision`: accept, acceptForSession, acceptAlways, decline or cancel.
        var decision: String
        var label: String
        var warning: String?

        var declines: Bool { decision == "decline" || decision == "cancel" }
    }

    var requestID: String
    /// command, file-read, file-change, mcp-elicitation or permission.
    var requestKind: String
    /// The command or what the tool wants to do.
    var prompt: String
    /// Why it couldn't be auto-approved.
    var reason: String?
    /// Accept options first, then decline.
    var options: [Option]

    /// Approve/Decline when T3 didn't list its options.
    static let defaultOptions = [Option(decision: "accept", label: "Approve"), Option(decision: "decline", label: "Decline")]

    /// "Run this command?" and so on.
    var question: String {
        switch requestKind {
        case "command": return "Run this command?"
        case "file-change": return "Make this change?"
        case "file-read": return "Read this file?"
        case "mcp-elicitation": return "Answer this tool's request?"
        case "permission": return "Grant this permission?"
        default: return "Allow this?"
        }
    }
}

/// A secret the agent asked for, answered with T3's `secrets.answerRequest` (save or decline). The value goes from
/// the field straight to T3, which writes it to an owner-only file for the agent's shell; Clawban never keeps it.
struct T3SecretPrompt: Equatable {
    var turnItemID: String
    var label: String
    var reason: String
    var placeholder: String?
    /// An http(s) page where the user gets the secret (T3 only opens those).
    var url: URL?

    static func pageURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else { return nil }
        return url
    }
}

/// One request a thread is blocked on, parsed from its turn item.
struct T3PendingRequest: Equatable, Identifiable {
    enum Form: Equatable {
        case approval(T3Approval)
        case question(UserQuestions)
        case secret(T3SecretPrompt)
        /// Only T3 can answer it (a link request, or a payload missing what an answer needs).
        case inT3
    }

    /// The turn item id.
    var id: String
    var threadID: String
    var kind: T3RequestKind
    /// One line for the card, e.g. `Approve: rm -rf build` or `GRAFANA_TOKEN (read-only Viewer token)`.
    var title: String
    var form: Form

    var canAnswerHere: Bool { form != .inT3 }

    /// Nil for other turn item types.
    init?(turnItemType: String, turnItemID: String, threadID: String, payload p: [String: Any]) {
        guard let kind = T3RequestKind(turnItemType: turnItemType) else { return nil }
        self.id = turnItemID
        self.threadID = threadID
        self.kind = kind
        let explicitTitle = Self.nonEmpty(p["title"] as? String)
        switch kind {
        case .approval:
            let prompt = (p["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let options = (p["options"] as? [[String: Any]] ?? []).compactMap { o -> T3Approval.Option? in
                guard let d = o["decision"] as? String, !d.isEmpty else { return nil }
                return T3Approval.Option(decision: d, label: Self.nonEmpty(o["label"] as? String) ?? d,
                                         warning: Self.nonEmpty(o["warning"] as? String))
            }
            let sorted = options.filter { !$0.declines } + options.filter(\.declines)
            let approval = (p["requestId"] as? String).flatMap { $0.isEmpty ? nil : $0 }.map {
                T3Approval(requestID: $0, requestKind: p["requestKind"] as? String ?? "command", prompt: prompt,
                           reason: Self.nonEmpty(p["reason"] as? String),
                           options: sorted.isEmpty ? T3Approval.defaultOptions : sorted)
            }
            let what = Self.firstLine(prompt, max: 120)
            title = explicitTitle ?? (what.isEmpty ? "Approval needed" : "Approve: " + what)
            form = approval.map(Form.approval) ?? .inT3
        case .question:
            let questions = UserQuestions(payload: p)
            let first = (p["questions"] as? [[String: Any]])?.first
            let text = ["header", "question", "id"].lazy.compactMap { Self.nonEmpty(first?[$0] as? String) }.first
            title = explicitTitle ?? text.map { Self.firstLine($0, max: 160) } ?? "Question for you"
            form = questions.map(Form.question) ?? .inT3
        case .secret:
            let label = Self.nonEmpty(p["label"] as? String) ?? explicitTitle ?? "Secret"
            title = Self.firstLine(explicitTitle ?? label, max: 160)
            form = .secret(T3SecretPrompt(turnItemID: turnItemID, label: label, reason: p["reason"] as? String ?? "",
                                          placeholder: Self.nonEmpty(p["placeholder"] as? String),
                                          url: T3SecretPrompt.pageURL(p["url"] as? String)))
        case .link:
            let what = Self.nonEmpty(p["label"] as? String) ?? Self.nonEmpty(p["url"] as? String)
            title = explicitTitle ?? what.map { "Link: " + $0 }
                ?? Self.nonEmpty(p["reason"] as? String).map { Self.firstLine($0, max: 160) } ?? "Link needed"
            form = .inT3
        }
    }

    /// Whether a turn item row still waits on the user: its status is open, and a secret's own status is pending.
    static func isOpen(status: String, payload: [String: Any]) -> Bool {
        guard status == "waiting" || status == "pending" else { return false }
        if let s = payload["secretStatus"] as? String, s != "pending" { return false }
        if let s = payload["linkStatus"] as? String, s != "pending" { return false }
        return true
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    static func firstLine(_ s: String, max: Int) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let more = line.count > max || s.contains(where: \.isNewline)
        return more ? String(line.prefix(max)).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}

/// Requests a T3 thread is blocked on (questions, approvals, secrets, links), read read-only from T3's state
/// database. `t3 thread show` reports `pendingRequestCount: 0` for secret requests and keeps the status `running`,
/// so without this Clawban shows "Agent working" while the agent is actually waiting on the user.
enum T3WaitingRequests {
    struct Waiting: Equatable {
        var count: Int
        /// The newest request's title, e.g. `Approve: rm -rf build`.
        var title: String?
        var kind: T3RequestKind? = nil
    }

    static let types = ["user_input_request", "approval_request", "secret_request", "link_request"]

    /// The thread's open requests, oldest first. Nil when T3's database can't be read.
    static func requests(threadID: String) -> [T3PendingRequest]? {
        guard let lease = T3Database.acquire(T3Client.stateDBPath) else { return nil }
        defer { lease.release() }
        let sql = """
            SELECT turn_item_id, type, status, payload_json FROM orchestration_v2_projection_turn_items
            WHERE thread_id = ? AND type IN ('user_input_request','approval_request','secret_request','link_request')
              AND status IN ('waiting','pending')
            ORDER BY ordinal ASC
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(lease.db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var rows: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            rows.append(Row(turnItemID: col(0), type: col(1), status: col(2), payload: col(3)))
        }
        return parse(rows, threadID: threadID)
    }

    struct Row: Equatable {
        var turnItemID: String
        var type: String
        var status: String
        var payload: String
    }

    /// Pure: rows (oldest first) → the requests still open.
    static func parse(_ rows: [Row], threadID: String) -> [T3PendingRequest] {
        rows.compactMap { row in
            guard let p = (try? JSONSerialization.jsonObject(with: Data(row.payload.utf8))) as? [String: Any],
                  T3PendingRequest.isOpen(status: row.status, payload: p) else { return nil }
            return T3PendingRequest(turnItemType: row.type, turnItemID: row.turnItemID, threadID: threadID, payload: p)
        }
    }

    static func waiting(threadID: String) -> Waiting? {
        requests(threadID: threadID).map(summary(of:))
    }

    /// The card's summary: how many, and the newest one's title and kind.
    static func summary(of requests: [T3PendingRequest]) -> Waiting {
        Waiting(count: requests.count, title: requests.last.map { String($0.title.prefix(200)) }, kind: requests.last?.kind)
    }

    /// Pure: payload JSON rows (newest first) → count and a human title. Rows without a `type` count as questions.
    static func summarize(_ payloads: [String]) -> Waiting {
        let rows = payloads.reversed().enumerated().map { i, raw -> Row in
            let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
            return Row(turnItemID: "row-\(i)", type: obj?["type"] as? String ?? "user_input_request", status: "waiting", payload: raw)
        }
        return summary(of: parse(rows, threadID: ""))
    }
}
