import Foundation
import SQLite3

/// The board inbox's behaviour: what the minion's `clawban_tell_mate` turns into, the messages the user's answers
/// become, and when the mate hears about it. Items live on `Board.inbox` (see `InboxItem`).
enum InboxActions {
    /// Sends a message to a T3 thread: the real T3 send in the app, a fake in tests.
    typealias Send = (_ threadID: String, _ message: String) async throws -> Void

    static let summaryLimit = 120

    // MARK: Parsing

    /// The first sentence of `message`, flattened to one line, without markdown emphasis; at most `summaryLimit`.
    static func summary(from message: String) -> String {
        let firstPara = message.components(separatedBy: "\n\n").first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        var flat = flatten(firstPara.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: ""))
        while let first = flat.first, "#->*".contains(first) { flat = String(flat.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if let end = flat.range(of: #"[.!?](\s|$)"#, options: .regularExpression) {
            flat = String(flat[..<end.lowerBound]) + (flat[end.lowerBound] == "." ? "" : String(flat[end.lowerBound]))
        }
        return cap(flat, summaryLimit)
    }

    /// The item ids a mate's message answers: "Re: ib-1a2b3c".
    static func settledItemIDs(in message: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"Re:\s*(ib-[0-9a-f]{6})"#, options: .caseInsensitive) else { return [] }
        let range = NSRange(message.startIndex..., in: message)
        return re.matches(in: message, range: range).compactMap { m in
            Range(m.range(at: 1), in: message).map { String(message[$0]).lowercased() }
        }
    }

    /// An item's drawn page is cut at this many characters.
    static let htmlLimit = 20_000

    /// Drops a leading "[decision]", "[action]" or "[fyi]" the minion put in front of a line: the icon says it already.
    static func stripKindTag(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*\[(decision|action|fyi)\]:?\s*"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
    }

    /// One line, whitespace collapsed.
    static func flatten(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    static func cap(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    /// `kind`: decision, action or fyi; nil when not given.
    static func kind(_ raw: Any?) throws -> InboxItem.Kind? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let s = raw as? String, let kind = InboxItem.Kind(rawValue: s.trimmingCharacters(in: .whitespaces).lowercased()) else {
            throw ToolError("`kind` must be decision, action or fyi.")
        }
        return kind
    }

    /// `options`: a list of {label, detail?} or of plain labels; nil when not given or empty.
    static func options(_ raw: Any?) throws -> [InboxItem.Option]? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let list = raw as? [Any] else { throw ToolError("`options` must be a list of {label, detail?}.") }
        let options = try list.map { entry -> InboxItem.Option in
            let label: String?, detail: String?
            if let s = entry as? String {
                label = s; detail = nil
            } else if let d = entry as? [String: Any] {
                label = d["label"] as? String; detail = d["detail"] as? String
            } else {
                label = nil; detail = nil
            }
            guard let label = label.map(flatten), !label.isEmpty else {
                throw ToolError("Each of `options` needs a `label`.")
            }
            let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            return InboxItem.Option(label: label, detail: d?.isEmpty == false ? d : nil)
        }
        return options.isEmpty ? nil : options
    }

    /// `pick`: the recommended option, by 0-based index or by label (case-insensitive); nil when not given.
    static func pick(_ raw: Any?, options: [InboxItem.Option]) throws -> Int? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard !options.isEmpty else { throw ToolError("`pick` needs `options` to pick from.") }
        let index: Int?
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            index = n.intValue
        } else if let s = (raw as? String)?.trimmingCharacters(in: .whitespaces) {
            index = Int(s) ?? options.firstIndex { $0.label.caseInsensitiveCompare(s) == .orderedSame }
        } else {
            index = nil
        }
        guard let index, options.indices.contains(index) else {
            throw ToolError("`pick` must be an option's 0-based index (0…\(options.count - 1)) or its exact label.")
        }
        return index
    }

    // MARK: Messages

    /// What the minion hears when the user answers (or dismisses) an item.
    static func answerMessage(_ item: InboxItem, answer: String, by: Responder = .user) -> String {
        switch by {
        case .user: return "[User] Re: \(item.summary) — \(answer)"
        case .mate: return "[Mate] Re: \(item.summary) — \(answer) (the mate settled this from the user's instructions; "
            + "the user hasn't seen it, and it is still theirs to change)"
        }
    }

    /// Who answered an inbox item.
    enum Responder { case user, mate }

    /// Ends the `[Inbox]` message: Clawban's note to the mate, cut from the chat's view of it (`ChatNote`).
    static let discussHintMarker = "\n\n(The user brought this from their inbox"

    /// What the mate hears when the user brings an item to talk through.
    static func discussMessage(_ item: InboxItem, card: Card?) -> String {
        var lines = ["[Inbox] \(item.summary)"]
        if let card { lines.append("Card: \(label(card)) \(DeepLink.card(card.id).string)") }
        var text = lines.joined(separator: "\n")
        let detail = item.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty, detail != item.summary { text += "\n\n" + detail }
        if !item.choices.isEmpty {
            text += "\n\nOptions:\n" + item.choices.enumerated().map { i, o in
                "\(i + 1). \(o.label)" + (o.detail.map { " — \($0)" } ?? "") + (item.pick == i ? " (the minion's pick)" : "")
            }.joined(separator: "\n")
        }
        return text + discussHintMarker + " (item \(item.id), from the board's minion) to talk it through with you. Help "
            + "them decide; once they have, call clawban_inbox_resolve {item: \"\(item.id)\", answer} and Clawban passes "
            + "the answer to the minion.)"
    }

    /// What the mate hears when items come in and it's quiet: one line each with its id. It settles what it can
    /// and tells the user in a line or two about the rest.
    static func digestMessage(_ items: [InboxItem], boardID: UUID, cards: [Card]) -> String {
        let lines = items.map { item -> String in
            let card = item.linkedCardID.flatMap { id in cards.first { $0.id == id } }
            return "- \(item.id) [\(item.kind.label)] \(stripKindTag(item.summary))"
                + (card.map { " (\(label($0)) \(DeepLink.card($0.id).string))" } ?? "")
        }
        let count = items.count == 1 ? "1 new item" : "\(items.count) new items"
        return "[Clawban] Inbox triage: \(count) from the minion.\n" + lines.joined(separator: "\n")
            + "\n\n" + MateSession.inboxTriage(inboxLink: DeepLink.inbox(boardID).string)
    }

    /// The first line of the inbox note Clawban appends to a message the user sends the mate. The chat hides it from
    /// the user's bubble (`MateTranscript.extractPathImages`).
    static let busyNoteMarker = "[Clawban] Also new in the Inbox"

    /// Items the mate hasn't heard about, appended to the user's message while the mate is busy, so it sees them now
    /// rather than after its turn. Empty when there are none.
    static func busyNote(_ items: [InboxItem], boardID: UUID, cards: [Card]) -> String {
        guard !items.isEmpty else { return "" }
        let lines = items.map { item -> String in
            let card = item.linkedCardID.flatMap { id in cards.first { $0.id == id } }
            return "- \(item.id) [\(item.kind.label)] \(stripKindTag(item.summary))"
                + (card.map { " (\(label($0)) \(DeepLink.card($0.id).string))" } ?? "")
        }
        return "\n\n\(busyNoteMarker) (from the minion; answer the user first, then triage these as usual):\n"
            + lines.joined(separator: "\n")
    }

    static func label(_ card: Card) -> String {
        card.linearIssue.map { "\($0.identifier) \(card.title)" } ?? card.title
    }

    /// "5m", "3h", "2d".
    static func age(of item: InboxItem, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(item.createdAt))
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86_400))d"
    }

    // MARK: Actions

    enum Failure: LocalizedError {
        case noMate
        var errorDescription: String? { "This board has no mate to talk it through with." }
    }

    /// Sends the user's answer to the board's minion as `[User] Re: …`, then resolves the item. A send that fails throws
    /// and leaves the item open. With no minion (it was removed) the item is just resolved.
    @MainActor
    static func answer(_ item: InboxItem, with answer: String, boardID: UUID, store: AppStore, send: Send,
                       by: Responder = .user) async throws {
        let text = flatten(answer)
        guard !text.isEmpty else { return }
        if let minion = store.board(boardID)?.minion {
            try await send(minion.threadID, answerMessage(item, answer: text, by: by))
        }
        store.resolveInboxItem(item.id, boardID: boardID, resolution: by == .mate ? "Mate: " + text : text)
    }

    /// Dismisses an item. The minion hears "[User] Re: <summary> — dismissed" for decisions and actions; an FYI
    /// dismisses silently.
    @MainActor
    static func dismiss(_ item: InboxItem, boardID: UUID, store: AppStore, send: Send, by: Responder = .user) async throws {
        if item.kind.needsUser, let minion = store.board(boardID)?.minion {
            try await send(minion.threadID, answerMessage(item, answer: "dismissed", by: by))
        }
        store.resolveInboxItem(item.id, boardID: boardID, resolution: by == .mate ? "Mate dismissed it" : "Dismissed")
    }

    /// Brings an item to the mate as an `[Inbox]` message, to talk it through with the user. Leaves it open, but
    /// "with the mate": out of the user's count and notifications until it is resolved.
    @MainActor
    static func discuss(_ item: InboxItem, boardID: UUID, store: AppStore, send: Send) async throws {
        guard let mate = store.board(boardID)?.mate else { throw Failure.noMate }
        let card = item.linkedCardID.flatMap { store.card($0) }
        try await send(mate.threadID, discussMessage(item, card: card))
        store.holdInboxItem(item.id, boardID: boardID)
    }

    // MARK: Lulls

    /// A thread's latest run: still going (a `waiting` run counts) and, if not, when it ended (nil: never ran, or no time).
    struct LatestRun: Equatable, Sendable {
        var active: Bool
        var endedAt: Date?
    }

    static let activeStatuses: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]
    /// How long after the mate got an item for triage it still counts as unsettled and notifies the user.
    static let triageGrace: TimeInterval = 3 * 60
    /// An item the mate never got (it's busy or T3 is down) notifies anyway after this long.
    static let notifyAnywayAfter: TimeInterval = 10 * 60

    /// Whether the user should hear about an open decision or action now: the mate has had it for `triageGrace` and
    /// didn't settle it, or it has waited `notifyAnywayAfter` unseen.
    static func shouldNotify(_ item: InboxItem, now: Date) -> Bool {
        guard item.isOpen, !item.isHeld, item.kind.needsUser, item.notifiedAt == nil else { return false }
        if let digested = item.digestedAt, now.timeIntervalSince(digested) >= triageGrace { return true }
        return now.timeIntervalSince(item.createdAt) >= notifyAnywayAfter
    }

    /// How long the mate must have been quiet before it gets a digest: long enough not to land mid-exchange, short
    /// enough that a new item reaches it within about half a minute.
    static let lull: TimeInterval = 15
    /// At most one digest per board this often (failed sends included).
    static let digestSpacing: TimeInterval = 60

    /// Whether the mate has been quiet long enough for a digest.
    static func isLull(_ run: LatestRun, now: Date) -> Bool {
        guard !run.active else { return false }
        return run.endedAt.map { now.timeIntervalSince($0) >= lull } ?? true
    }

    /// The thread's latest run, read read-only from T3's state database; nil when it can't be read. Never writes.
    static func latestRun(threadID: String, dbPath: String = T3Client.stateDBPath) -> LatestRun? {
        guard let lease = T3Database.acquire(dbPath) else { return nil }
        defer { lease.release() }
        let sql = """
            SELECT r.status, r.completed_at,
                   (SELECT MAX(completed_at) FROM orchestration_v2_projection_runs WHERE thread_id = ?1)
            FROM orchestration_v2_projection_runs r WHERE r.thread_id = ?1 ORDER BY r.ordinal DESC LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(lease.db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return LatestRun(active: false, endedAt: nil)
        case SQLITE_ROW:
            func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
            guard let status = text(0) else { return nil }
            let active = activeStatuses.contains(status)
            return LatestRun(active: active, endedAt: active ? nil : (text(1) ?? text(2)).flatMap(T3Visits.parse))
        default: return nil
        }
    }
}
