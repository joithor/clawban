import Foundation

/// Importing a T3 thread the user started in T3 Code as a card: which threads can be imported, and where they land.
/// The thread itself is never renamed or messaged.
enum T3Import {
    /// Where a thread already lives in Clawban.
    enum Claim: Equatable {
        /// A board's mate thread. These aren't offered for import.
        case mate(boardID: UUID, board: String)
        /// The agent thread of a card.
        case card(cardID: UUID, boardID: UUID, board: String)

        var boardName: String {
            switch self {
            case .mate(_, let board), .card(_, _, let board): board
            }
        }
    }

    /// A thread offered in the import sheet.
    struct Row: Identifiable, Hashable {
        var thread: T3ThreadSummary
        var projectTitle: String?
        /// The card it's on already, if any (picking it selects that card instead).
        var onCard: OnCard?
        var id: String { thread.id }
    }

    struct OnCard: Hashable {
        var cardID: UUID
        var board: String
    }

    /// A thread id compared without any `prefix:` T3 puts on it (CLI-started threads can be `mcp:<uuid>`).
    static func key(_ threadID: String) -> String {
        let trimmed = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.split(separator: ":").last ?? Substring(trimmed)).lowercased()
    }

    /// A thread id from what the user passed: the id itself or a T3 thread link (…/threads/<id>).
    static func threadReference(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme?.hasPrefix("http") == true {
            let parts = url.pathComponents.filter { $0 != "/" }
            if let i = parts.firstIndex(of: "threads"), parts.indices.contains(i + 1) { return parts[i + 1] }
            return parts.last
        }
        return trimmed
    }

    /// Every thread Clawban already holds: board mates, and the agents of cards that aren't being deleted.
    static func claims(_ data: AppData) -> [String: Claim] {
        var out: [String: Claim] = [:]
        let names = Dictionary(data.boards.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        for card in data.cards where !card.pendingArchive {
            guard let agent = card.agent, agent.effectiveRuntime == .t3, let name = names[card.boardID] else { continue }
            out[key(agent.threadID)] = .card(cardID: card.id, boardID: card.boardID, board: name)
        }
        for board in data.boards {
            if let m = board.mate, m.effectiveRuntime == .t3 { out[key(m.threadID)] = .mate(boardID: board.id, board: board.name) }
            if let m = board.minion, m.effectiveRuntime == .t3 { out[key(m.threadID)] = .mate(boardID: board.id, board: board.name) }
        }
        return out
    }

    /// The threads to offer, newest first: mate threads and sub-threads (those with a parent) are left out; threads already on a card are kept (marked)
    /// so the user can find their session and jump to its card.
    static func rows(threads: [T3ThreadSummary], projects: [T3Project], data: AppData) -> [Row] {
        let claims = claims(data)
        let titles = Dictionary(projects.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        return threads
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            .compactMap { t in
                if t.parentThreadID != nil { return nil }
                var row = Row(thread: t, projectTitle: t.projectID.flatMap { titles[$0] })
                switch claims[key(t.id)] {
                case .mate: return nil
                case .card(let cardID, _, let board): row.onCard = OnCard(cardID: cardID, board: board)
                case nil: break
                }
                return row
            }
    }

    /// Whether a row matches the search text (title, project, status or id), case- and diacritic-insensitive.
    static func matches(_ row: Row, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let fields = [ThreadTitle.stripped(row.thread.title), row.thread.title, row.projectTitle ?? "",
                      row.thread.status.rawValue, row.thread.id]
        let words = q.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { w in
            fields.contains { $0.range(of: w, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// The column role a thread's state suggests: working or waiting on the user → In Progress, an open PR →
    /// In Review, every PR merged → Done, otherwise To Do.
    static func suggestedRole(_ thread: T3ThreadSummary) -> ColumnRole {
        let agent = CardAgent(threadID: thread.id, status: thread.status, pullRequests: thread.pullRequests)
        if agent.status.isActive || agent.needsInput { return .inProgress }
        if agent.hasOpenPR { return .review }
        if agent.allPRsDone { return .done }
        return .todo
    }

    /// The column an imported thread goes in: `columnID` if the board has it, else the suggested role's column
    /// (In Review falls back to In Progress), else To Do, else the first shown column.
    static func column(for thread: T3ThreadSummary, board: Board, columnID: UUID?) -> BoardColumn? {
        if let columnID, let c = board.columns.first(where: { $0.id == columnID }) { return c }
        let role = suggestedRole(thread)
        let fallback: [ColumnRole] = role == .review ? [.review, .inProgress] : [role]
        for r in fallback + [.todo] { if let c = board.column(for: r) { return c } }
        return board.columns.first { !$0.hidden } ?? board.columns.first
    }

    /// The card's agent for an imported thread, filled from the listing so the first refresh sees no false changes.
    /// `titlePrefixed` stays nil: Clawban never adds its `[🦞 board]` mark to a thread the user started.
    static func agent(for thread: T3ThreadSummary, now: Date = .now) -> CardAgent {
        var agent = CardAgent(threadID: thread.id, link: thread.link, status: thread.status,
                              pullRequests: thread.pullRequests)
        agent.startedAt = thread.createdAt ?? now
        agent.updatedAt = thread.updatedAt
        agent.settled = thread.settled == true ? true : nil
        agent.threadTitle = thread.title
        return agent
    }

    /// The card's notes: where it came from, so a Linear-board import isn't an empty issue.
    static func notes(_ thread: T3ThreadSummary) -> String {
        "Imported from T3: \(thread.link ?? "thread \(thread.id)")"
    }

    /// The card title for a thread: its T3 title without any `[🦞 …]` mark.
    static func cardTitle(_ thread: T3ThreadSummary) -> String {
        let t = ThreadTitle.stripped(thread.title)
        return t.isEmpty ? "Untitled T3 session" : t
    }
}
