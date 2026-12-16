import Foundation

/// What a column means, independent of its name. Linear workflow state types map onto these,
/// and the agent monitor uses them to move cards (agent started → In Progress, PR merged → Done).
enum ColumnRole: String, Codable, CaseIterable, Identifiable {
    case triage, backlog, todo, inProgress, review, done, canceled

    var id: String { rawValue }

    var label: String {
        switch self {
        case .triage: "Triage"
        case .backlog: "Backlog"
        case .todo: "To Do"
        case .inProgress: "In Progress"
        case .review: "In Review"
        case .done: "Done"
        case .canceled: "Canceled"
        }
    }

    /// Linear `WorkflowState.type`: triage, backlog, unstarted, started, completed, canceled.
    init(linearType: String, name: String) {
        switch linearType {
        case "triage": self = .triage
        case "backlog": self = .backlog
        case "unstarted": self = .todo
        case "started": self = name.localizedCaseInsensitiveContains("review") ? .review : .inProgress
        case "completed": self = .done
        case "canceled": self = .canceled
        default: self = .todo
        }
    }
}

extension ColumnRole {
    /// The Linear workflow state a card in a column with this role belongs in, among a team's `states`: the first
    /// of the matching type (for In Review, one named like a review, else the first "started" one).
    func linearState(in states: [LinearState]) -> LinearState? {
        func first(_ type: String) -> LinearState? { states.first { $0.type == type } }
        switch self {
        case .triage: return first("triage")
        case .backlog: return first("backlog")
        case .todo: return first("unstarted")
        case .inProgress:
            return states.first { $0.type == "started" && !$0.name.localizedCaseInsensitiveContains("review") }
                ?? first("started")
        case .review:
            return states.first { $0.type == "started" && $0.name.localizedCaseInsensitiveContains("review") }
                ?? first("started")
        case .done: return first("completed")
        case .canceled: return first("canceled")
        }
    }
}

struct BoardColumn: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var role: ColumnRole
    /// Set on Linear boards: the workflow state this column mirrors.
    var linearStateID: String?
    var colorHex: String?
    var hidden: Bool = false
    /// Shown as a narrow strip. Optional so older store files still decode.
    var collapsed: Bool?
}

/// Column reordering among the columns on screen. Columns off screen (hidden, or Done/Canceled with
/// "Show Done" off) keep their places relative to the others.
enum ColumnOrder {
    /// Offsets for `Array.move(fromOffsets: [from], toOffset: to)` on `all` that put `moving` at position
    /// `index` among `shown`. Moving right lands just after the shown column it passes; moving left lands
    /// just before it. Nil if the column isn't shown or wouldn't move.
    static func moveOffsets(all: [UUID], shown: [UUID], moving: UUID, to index: Int) -> (from: Int, to: Int)? {
        guard let from = all.firstIndex(of: moving), let source = shown.firstIndex(of: moving) else { return nil }
        let others = shown.filter { $0 != moving }
        let index = min(max(index, 0), others.count)
        guard index != source else { return nil }
        if index > source {
            guard let anchor = all.firstIndex(of: others[index - 1]) else { return nil }
            return (from, anchor + 1)
        }
        guard let anchor = all.firstIndex(of: others[index]) else { return nil }
        return (from, anchor)
    }
}

struct LinearLink: Codable, Hashable {
    var teamID: String
    var teamKey: String
    var teamName: String
    /// Optional: limit the board to one Linear project. New cards are created in it.
    var projectID: String?
    var projectName: String?
    var lastSyncedAt: Date?
    var lastSyncError: String?
}

/// Marks a board built from the Linear tickets assigned to the user that are due on one day.
struct DueTodayLink: Codable, Hashable {
    /// "yyyy-MM-dd".
    var day: String
    /// Tickets due before `day` and still open are included too.
    var includeOverdue: Bool = false
    /// Linear issue ids of tickets the user deleted from this board: top-ups skip them, a resync can bring them back.
    var dismissedIssueIDs: [String]? = nil
}

struct T3Link: Codable, Hashable {
    var projectID: String
    var projectTitle: String
    var workspaceRoot: String
    /// Branch new agent worktrees are cut from.
    var baseBranch: String = "main"
    /// Move cards between columns as their agent thread progresses.
    var autoMoveCards: Bool = true
    /// true: move cards to In Review when their agent finishes cleanly without opening a PR (for review, triage
    /// or research boards). Optional so older store files decode; nil means false.
    var moveToReviewOnFinish: Bool? = nil
    /// true: agents work in the project folder itself (T3's "root" workspace) instead of a new worktree each.
    /// Optional so older store files decode; nil means worktrees.
    var projectFolder: Bool? = nil

    /// Whether agents get a new worktree by default. A folder that isn't a git repo never does (see `AgentMonitor`).
    var usesWorktrees: Bool { projectFolder != true }
    var movesToReviewOnFinish: Bool { moveToReviewOnFinish == true }

    /// A link to `project`. Same project as the board: keep the board's settings. Otherwise the repo's
    /// default branch (else "main") and auto-move on.
    static func link(for project: T3Project, board: T3Link?,
                     detectBranch: (String) -> String? = Git.defaultBranch) -> T3Link {
        if var b = board, b.projectID == project.id {
            b.projectTitle = project.title
            b.workspaceRoot = project.workspaceRoot
            return b
        }
        return T3Link(projectID: project.id, projectTitle: project.title, workspaceRoot: project.workspaceRoot,
                      baseBranch: detectBranch(project.workspaceRoot) ?? "main")
    }
}

/// Which runtime backs a board, card, mate, or agent. Optional on persisted structs so older store files decode as `.t3`.
enum AgentRuntimeKind: String, Codable, Hashable, Sendable {
    case t3, rex
}

/// CLI coding agent launched inside a Rex pane.
enum RexCLIProvider: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case claude, codex, agy
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .agy: "Antigravity (agy)"
        }
    }
}

/// How a Rex card agent's workspace was provisioned.
enum WorktreeKind: String, Codable, Hashable, Sendable {
    case clove, git, none
}

/// Selected CLI provider and optional validated model slug for a Rex agent role.
struct RexCLIChoice: Codable, Hashable, Sendable {
    var cli: RexCLIProvider
    var model: String?
}

/// Per-board Rex CLI/model defaults across roles. Optional on `RexWorkspaceLink`.
struct BoardRexModels: Codable, Hashable, Sendable {
    var mate: RexCLIChoice?
    var minion: RexCLIChoice?
    var agent: RexCLIChoice?
}

/// A board's or card's Rex workspace configuration (local git repo, Clove/worktree options, and CLI defaults).
struct RexWorkspaceLink: Codable, Hashable, Sendable {
    var repoPath: String
    var repoTitle: String
    var baseBranch: String = "main"
    var autoMoveCards: Bool = true
    var moveToReviewOnFinish: Bool? = nil
    var projectFolder: Bool? = nil
    var useClove: Bool = true
    var approveCloveSteps: Bool? = nil
    var autoRemoveCleanWorktree: Bool? = nil
    var sessionName: String? = nil
    var models: BoardRexModels? = nil

    var usesWorktrees: Bool { projectFolder != true }
    var movesToReviewOnFinish: Bool { moveToReviewOnFinish == true }
    var approvesCloveSteps: Bool { approveCloveSteps == true }
    var autoRemovesCleanWorktree: Bool { autoRemoveCleanWorktree == true }
}

/// Live Rex coordinates and metadata for an agent running in a Rex pane.
struct RexAgentRef: Codable, Hashable, Sendable {
    var agentID: String
    var sessionID: String
    var windowID: String
    var blockID: String
    var cli: RexCLIProvider
    var model: String?
    var worktreeKind: WorktreeKind
    var paneCount: Int? = nil
}

/// The one thread (or Rex pane) that coordinates a board ("mate"). Optional on Board so older store files decode.
struct MateLink: Codable, Hashable {
    var threadID: String
    var link: String?
    var startedAt: Date = .now
    /// The `MateUpdates.currentVersion` of the instructions this thread has. nil (older store files, and threads
    /// adopted rather than started by Clawban) means version 0: it gets every change since. See `MateUpdates`.
    var instructionsVersion: Int? = nil
    /// Which runtime backs this coordinator. nil decodes as `.t3` and is omitted when encoding T3 records.
    var runtime: AgentRuntimeKind? = nil
    var rex: RexAgentRef? = nil

    var effectiveRuntime: AgentRuntimeKind { runtime ?? (rex != nil ? .rex : .t3) }
}

/// A board's custom icon. Optional on Board so older store files decode; nil falls back to `symbol`.
enum BoardIcon: Codable, Hashable {
    case emoji(String)
    /// A file in `AppStore.iconsDirectory` (png, jpg, gif or webp; GIFs animate).
    case image(fileName: String)

    var imageFileName: String? {
        if case .image(let name) = self { return name }
        return nil
    }
}

/// A Vitalize canvas (a page published to Studio) linked to a board: the board's tracking page. Clawban only keeps
/// the reference; agents and the mate read and update the canvas with Vitalize's `canvas__*` tools.
/// A page the board's mate writes in HTML and Clawban shows inside the app (see `CanvasHTML`). The HTML itself lives
/// in a file next to the store (`AppStore.canvasHTML`); this is what the store file keeps.
struct MateCanvas: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    /// Bumped on every publish; a view reloads when it changes.
    var version: Int = 1
    var updatedAt: Date = .now
    /// Named Grafana queries the page can run with `clawban.query(name)`. The page never sends a query itself.
    var queries: [String: CanvasQuery]?
    /// One line on what the canvas is for (the tools' `description`). Shown under its tab.
    var summary: String?
    /// A main canvas: one that represents the whole project or board, such as its plan and status page. Shown first.
    var favorite: Bool?

    private enum CodingKeys: String, CodingKey { case id, title, version, updatedAt, queries, summary = "description", favorite }

    var isFavorite: Bool { favorite == true }

    /// How a board's canvases are listed: favorites first, then the most recently updated first.
    static func ordered(_ list: [MateCanvas]) -> [MateCanvas] {
        list.sorted { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
    }

    /// The canvas to show when none was picked: the newest favorite, else the newest canvas.
    static func preferred(in list: [MateCanvas]) -> MateCanvas? { ordered(list).first }

    /// A description as stored: one line, at most 200 characters; nil when blank.
    static func cleanSummary(_ s: String) -> String? {
        let line = s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count > 200 ? String(line.prefix(199)) + "…" : line
    }

    static func newID() -> String { String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10)) }
    static func isValidID(_ s: String) -> Bool { !s.isEmpty && s.count <= 40 && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }
}

/// One Grafana query a canvas declared when it was published.
struct CanvasQuery: Codable, Hashable {
    /// A Grafana datasource uid or name.
    var datasource: String
    /// PromQL, for a Prometheus-style datasource.
    var expr: String?
    /// One SELECT, for a ClickHouse datasource (Grafana's time macros like `$__timeFilter(col)` work).
    var sql: String?
    /// A series' name: a fixed name, or a template over its labels like `{{namespace}}`.
    var legend: String?
}

struct LinkedCanvas: Codable, Identifiable, Hashable {
    /// The canvas id, the last part of its Studio link.
    var id: String
    var title: String
    var addedAt: Date = .now

    var url: URL { Self.url(id) }
    static func url(_ id: String) -> URL { URL(string: "https://studio.vitalize.build/c/\(id)")! }

    /// The canvas id in a Studio link (`https://studio.vitalize.build/c/<id>`, any host, query or fragment ignored)
    /// or a bare id. nil when it's neither.
    static func parseID(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        func valid(_ id: String) -> String? {
            id.range(of: "^[A-Za-z0-9_-]{3,100}$", options: .regularExpression) != nil ? id : nil
        }
        if t.contains("/") {
            guard let comps = URLComponents(string: t.contains("://") ? t : "https://" + t) else { return nil }
            let parts = comps.path.split(separator: "/").map(String.init)
            guard let i = parts.firstIndex(of: "c"), parts.indices.contains(i + 1) else { return nil }
            return valid(parts[i + 1])
        }
        return valid(t)
    }
}

struct Board: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var symbol: String = "square.grid.3x1.below.line.grid.1x2"
    var columns: [BoardColumn]
    var linear: LinearLink?
    var t3: T3Link?
    /// Optional Rex workspace for boards running on Rex instead of T3. nil for T3 boards and omitted in JSON.
    var rex: RexWorkspaceLink? = nil
    /// Optional: older store files have no `mate` key.
    var mate: MateLink?
    /// The board's minion: a second T3 thread that runs the board day to day and gets every `[Clawban]` event, so the
    /// mate only talks with the user. Optional: older store files have no `minion` key, and most boards have none.
    var minion: MateLink?
    /// Optional: an emoji or image shown instead of `symbol`.
    var icon: BoardIcon?
    /// Send agent updates (needs input, PRs, finished, failed) to the mate thread. nil means on.
    var notifyMate: Bool?
    /// GitHub labels added to every PR the board's agents open. Optional so older store files decode.
    var prLabels: [String]?
    /// Why labelling last failed for good, e.g. a label the repo doesn't have. Cleared on success or a label change.
    var prLabelError: String?
    /// T3 project id of the last quick task started on this board. Optional so older store files decode.
    var lastTaskProjectID: String?
    /// Linear boards: whether New T3 Session and Import T3 Session create a Linear issue for the new card (the
    /// sheets remember the last choice here). nil means on. Optional so older store files decode.
    var createTicketForSessions: Bool?
    /// Settle a card's T3 thread when the card lands in a Done column. nil means on. Optional so older store files decode.
    var autoSettleOnDone: Bool?
    /// Vitalize canvases the board tracks its work in. Optional so older store files decode.
    var canvases: [LinkedCanvas]?
    /// Pages the mate draws in HTML inside Clawban. Optional so older store files decode.
    var localCanvases: [MateCanvas]?
    /// The user's standing instructions for this board's mate, on top of the global ones. Optional so older
    /// store files decode.
    var mateInstructions: String?
    /// Set on boards made from the tickets due on a day. Optional so older store files decode.
    var dueToday: DueTodayLink?
    /// The sidebar section the user put this board in; nil (or a deleted section) leaves it under Boards / Linear.
    /// Optional so older store files decode.
    var sectionID: UUID?
    /// When the user completed the board (Complete Board); nil while it's open. Its mate and minion hear nothing
    /// while it's set. Optional so older store files decode.
    var completedAt: Date?
    /// What the minion brought to the user (`clawban_tell_mate`): open items and the last resolved ones. Optional
    /// so older store files decode.
    var inbox: [InboxItem]?
    /// Models for this board's threads, instead of the ones in Settings. Optional so older store files decode.
    var models: BoardModels?
    /// PRs the mate or minion asked Clawban to watch (`clawban_watch_pr`). Optional so older store files decode.
    var watchedPRs: [PRWatch]?
    /// Goals the mate plans with the user and builds as cards (docs/missions.md).
    var missions: [Mission]?
    /// The mission the mate is working on: one is live per board.
    var liveMissionID: UUID?
    var createdAt: Date = .now
    var sortOrder: Double = 0

    /// The mate used to be called the master: store files keep the old keys.
    enum CodingKeys: String, CodingKey {
        case id, name, symbol, columns, linear, t3, rex, minion, icon, prLabels, prLabelError, lastTaskProjectID
        case createTicketForSessions, autoSettleOnDone, canvases, localCanvases, dueToday, sectionID, completedAt
        case inbox, models, watchedPRs, missions, liveMissionID, createdAt, sortOrder
        case mate = "master", notifyMate = "notifyMaster", mateInstructions = "masterInstructions"
    }

    var isLinear: Bool { linear != nil }
    var hasAgentWorkspace: Bool { t3 != nil || rex != nil }
    var effectiveRuntime: AgentRuntimeKind { rex != nil ? .rex : .t3 }
    var isCompleted: Bool { completedAt != nil }
    var linkedCanvases: [LinkedCanvas] { canvases ?? [] }
    var boardCanvases: [MateCanvas] { localCanvases ?? [] }
    var prWatches: [PRWatch] { watchedPRs ?? [] }
    var allMissions: [Mission] { missions ?? [] }
    var notifiesMate: Bool { notifyMate ?? true }
    /// The thread that gets the board's `[Clawban]` events: the minion when there is one, else the mate.
    var eventsThreadID: String? { minion?.threadID ?? mate?.threadID }
    /// True for the board's mate or minion thread.
    func isCoordinator(_ threadID: String) -> Bool { mate?.threadID == threadID || minion?.threadID == threadID }
    /// The mate's and minion's thread ids, mate first.
    var coordinatorThreadIDs: [String] { [mate?.threadID, minion?.threadID].compactMap { $0 } }
    var agentPRLabels: [String] { prLabels ?? [] }
    /// New sessions on this Linear board get a Linear issue unless the user turned that off.
    var createsTicketsForSessions: Bool { createTicketForSessions ?? true }
    /// Cards that land in Done get their T3 thread settled unless the user turned that off.
    var settlesThreadsOnDone: Bool { autoSettleOnDone ?? true }

    func column(for role: ColumnRole) -> BoardColumn? {
        columns.first { $0.role == role && !$0.hidden } ?? columns.first { $0.role == role }
    }

    /// The column is Done or Canceled: the card's work is closed.
    func isClosedColumn(_ columnID: UUID) -> Bool {
        guard let role = columns.first(where: { $0.id == columnID })?.role else { return false }
        return role == .done || role == .canceled
    }

    /// "Your turn": the card's agent finished and handed the work back (no PR, idle, not settled) and the card
    /// isn't in a Done/Canceled column. Clears when the user replies, a PR opens, the card moves to Done, or the
    /// thread is settled. Never true while the agent needs input (that state wins).
    func awaitsUser(_ card: Card) -> Bool {
        guard card.boardID == id, card.agent?.finishedAwaitingUser == true else { return false }
        return !isClosedColumn(card.columnID)
    }

    /// The card's agent failed (and isn't settled) and the card isn't in a Done/Canceled column.
    func hasFailedAgent(_ card: Card) -> Bool {
        guard card.boardID == id, card.agent?.hasFailed == true else { return false }
        return !isClosedColumn(card.columnID)
    }

    /// The card waits on the user: its agent failed or needs input, or it's the user's turn.
    func needsUser(_ card: Card) -> Bool {
        hasFailedAgent(card) || card.agent?.needsInput == true || awaitsUser(card)
    }

    /// Cards that wait on the user, failed then needs-input first (the next bar names the first).
    func cardsNeedingUser(_ cards: [Card]) -> [Card] {
        let failed = cards.filter { hasFailedAgent($0) }
        let input = cards.filter { $0.agent?.needsInput == true && !hasFailedAgent($0) }
        return failed + input + cards.filter { awaitsUser($0) }
    }

    static func personalColumns() -> [BoardColumn] {
        [
            BoardColumn(name: "To Do", role: .todo, colorHex: "#8E8E93"),
            BoardColumn(name: "Doing", role: .inProgress, colorHex: "#F2C94C"),
            BoardColumn(name: "Done", role: .done, colorHex: "#5E6AD2"),
        ]
    }

    static func projectColumns() -> [BoardColumn] {
        [
            BoardColumn(name: "Backlog", role: .backlog, colorHex: "#BEC2C8"),
            BoardColumn(name: "To Do", role: .todo, colorHex: "#8E8E93"),
            BoardColumn(name: "In Progress", role: .inProgress, colorHex: "#F2C94C"),
            BoardColumn(name: "In Review", role: .review, colorHex: "#26B5CE"),
            BoardColumn(name: "Done", role: .done, colorHex: "#5E6AD2"),
        ]
    }
}

/// Linear's priority scale: 0 none, 1 urgent, 2 high, 3 medium, 4 low.
enum Priority: Int, Codable, CaseIterable, Identifiable {
    case none = 0, urgent = 1, high = 2, medium = 3, low = 4
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .none: "No priority"
        case .urgent: "Urgent"
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        }
    }
    var symbol: String {
        switch self {
        case .none: "minus"
        case .urgent: "exclamationmark.square.fill"
        case .high: "chart.bar.fill"
        case .medium: "chart.bar"
        case .low: "chart.bar.xaxis"
        }
    }
    /// Sort key: urgent first, none last.
    var rank: Int { self == .none ? 5 : rawValue }
}

/// Who a Linear issue is assigned to, as of the last time Clawban read the issue.
struct CardAssignee: Codable, Hashable {
    /// Linear's display name.
    var name: String
    /// The issue is assigned to the signed-in Linear user.
    var isYou: Bool
    /// Linear's avatar image for them; nil when they have none (initials are shown instead). Optional so older
    /// store files decode.
    var avatarURL: String?
}

struct CardLinear: Codable, Hashable {
    var issueID: String
    var identifier: String
    var url: String
    /// Linear's `updatedAt` the last time we saw or wrote the issue.
    var remoteUpdatedAt: Date?
    /// Linear's workflow state when it differs from the card's column because the card is pinned (auto-move
    /// off): sync left the card where the user put it. Nil when they agree.
    var pinnedStateID: String?
    /// The issue's assignee; nil when unassigned or not yet read. Refreshed on every sync pull, even for a card
    /// with unpushed edits. Optional so older store files decode.
    var assignee: CardAssignee?
    /// The issue's project milestone the last time we saw or wrote it (missions mirrored to milestones,
    /// docs/missions.md). Optional so older store files decode.
    var milestoneID: String?
}

/// A card moved to a Linear board whose issue still has to follow: the next push sends the board's team and project
/// with the update. Remembers where the card came from, so a move Linear refuses can be undone.
struct CardRehome: Codable, Hashable {
    var fromBoardID: UUID
    var fromColumnID: UUID
    /// The issue changes team and the new board has no project: the old project (another team's) goes.
    var clearProject: Bool
}

/// Thread status values from T3 Code.
enum AgentStatus: String, Codable {
    case idle, preparing, queued, starting, running, waiting, completed
    case interrupted, failed, cancelled, rolledBack = "rolled_back"
    case unknown, missing

    var isActive: Bool { [.preparing, .queued, .starting, .running].contains(self) }
    var isFinishedBadly: Bool { [.failed, .interrupted, .cancelled, .rolledBack, .missing].contains(self) }
}

struct PullRequestRef: Codable, Hashable {
    var number: Int
    var url: String
    var state: String?
    var repository: String?
}

struct CardAgent: Codable, Hashable {
    var threadID: String
    var link: String?
    var status: AgentStatus = .starting
    var pendingRequestCount: Int = 0
    /// Title of a request the thread is blocked on that T3's own count misses (e.g. a sign-in / secret request).
    var waitingRequest: String?
    /// What kind of request `waitingRequest` is (approval, question, secret, link). Optional so older files decode.
    var waitingKind: T3RequestKind?
    var branch: String?
    var worktreePath: String?
    var pullRequests: [PullRequestRef] = []
    var lastMessage: String?
    var startedAt: Date = .now
    var updatedAt: Date?
    /// Settled in T3 (filed away as done). Optional so older store files decode.
    var settled: Bool?
    /// The thread's title in T3 the last time we looked, so a card that follows it can tell T3 renamed it.
    var threadTitle: String?
    /// The `[🦞 board]` title mark: nil when Clawban doesn't manage it (older agents), false while a New T3 Session
    /// waits for T3's generated title before renaming the thread once, true when done. Optional so older files decode.
    var titlePrefixed: Bool?
    /// The thread's first title (unmarked), so a pending agent can tell when T3's generated title arrives.
    var titleBaseline: String?
    /// What T3 still waits on after the run ended, e.g. `Watching PR #25292` (T3 shows the thread as "Waiting").
    /// While set the agent isn't done: the card stays put. Optional so older files decode.
    var backgroundWork: String?
    /// Clawban already settled the thread (or found it settled) for the card's current stay in a Done column, so
    /// it doesn't settle it again after the user unsettles it there. Cleared once the card leaves Done.
    /// Optional so older files decode (nil on cards already in Done, so they're settled once after updating).
    var doneSettleHandled: Bool?
    /// The user dismissed "Your turn" for now (e.g. it waits on something outside). Cleared once the agent runs
    /// again or needs input, so the next hand-back flags again.
    var turnDismissed: Bool?
    /// When the thread's latest run finished and when the user last opened it in T3 (from T3's state DB), and
    /// when the user marked that finish read in Clawban (a click on its sidebar row, or Mark as Read).
    var lastFinishedAt: Date?
    var lastVisitedAt: Date?
    var finishAckedAt: Date?
    /// Why the run failed (T3's error, e.g. "… (branch_already_exists)") and when, while the status is failed.
    /// Optional so older files decode.
    var failure: String?
    var failedAt: Date?
    /// Which runtime owns this agent. nil decodes as `.t3` and is omitted when encoding T3 records.
    var runtime: AgentRuntimeKind? = nil
    /// Live Rex pane coordinates when `effectiveRuntime == .rex`. Omitted when encoding T3 records.
    var rex: RexAgentRef? = nil

    var effectiveRuntime: AgentRuntimeKind { runtime ?? (rex != nil ? .rex : .t3) }

    var isSettled: Bool { settled == true }
    /// The agent's run failed and the user hasn't filed it away (settled).
    var hasFailed: Bool { status == .failed && !isSettled }
    /// Running, waiting or needing input: a second start would compete with it.
    var isLive: Bool { status.isActive || needsInput }

    /// The latest run finished within `T3Visits.window` and the user hasn't opened the thread since.
    /// A T3 visit this close after the finish is T3's own stamp, not the user.
    static let finishStampSlack: TimeInterval = 5

    func hasUnreadFinish(now: Date = .now) -> Bool {
        guard !status.isActive, let finished = lastFinishedAt, now.timeIntervalSince(finished) < T3Visits.window
        else { return false }
        // T3 stamps `lastVisitedAt` with the run's finish time when the run ends (whether or not anyone looked),
        // so only a visit clearly after the finish counts as the user opening it.
        let visited = lastVisitedAt.flatMap { $0.timeIntervalSince(finished) > Self.finishStampSlack ? $0 : nil }
        if visited != nil { return false }
        if let acked = finishAckedAt, acked >= finished { return false }
        return true
    }
    /// The run ended but T3 still holds the thread for background work (a PR watch, a subagent, an awaited task).
    var isBackgroundWorking: Bool { backgroundWork != nil && !status.isActive }
    /// Running, or waiting on background work: not done yet, so not ready for review.
    var isWorking: Bool { status.isActive || isBackgroundWorking }
    var needsInput: Bool { status == .waiting || pendingRequestCount > 0 || waitingRequest != nil }
    var hasMergedPR: Bool { pullRequests.contains { $0.state == "merged" } }
    var hasOpenPR: Bool { pullRequests.contains { $0.state == "open" } }
    var openPRCount: Int { pullRequests.filter { $0.state == "open" }.count }
    /// The card's work is merged: at least one PR merged and every PR is settled (merged or closed).
    /// A PR with an unknown (nil) state counts as not done, so we keep polling until it resolves.
    var allPRsDone: Bool {
        hasMergedPR && pullRequests.allSatisfy { $0.state == "merged" || $0.state == "closed" }
    }

    /// The run finished cleanly and handed the work back without a PR: nothing is running, nothing is pending, no PR
    /// is open (or unknown) or merged, and the thread isn't settled. T3 doesn't flag a final message like "once you've
    /// pushed X, I can…", so this is state-based. The card's column matters too (Done/Canceled never count), which
    /// only the board knows: use `Board.awaitsUser(_:)` rather than this alone.
    var finishedAwaitingUser: Bool {
        guard !needsInput, !isWorking, !isSettled, turnDismissed != true,
              status == .completed || status == .idle else { return false }
        if allPRsDone { return false }
        return !pullRequests.contains { $0.state == "open" || $0.state == nil || $0.state == "merged" }
    }

    /// `displayState`, saying "Your turn" when the card awaits the user (see `Board.awaitsUser(_:)`).
    func displayState(awaitingUser: Bool) -> String {
        awaitingUser && !needsInput ? "Your turn" : displayState
    }

    var displayState: String {
        if needsInput { return "Needs input" }
        if status.isActive { return "Running" }
        if let backgroundWork { return backgroundWork }
        if allPRsDone { return "PR merged" }
        if hasOpenPR { return openPRCount > 1 ? "\(openPRCount) PRs open" : "PR open" }
        switch status {
        case .completed, .idle: return "Finished"
        case .failed: return "Failed"
        case .interrupted, .cancelled, .rolledBack: return "Stopped"
        case .missing: return effectiveRuntime == .rex ? "Pane missing" : "Thread missing"
        default: return status.rawValue.capitalized
        }
    }
}

struct Card: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var boardID: UUID
    var columnID: UUID
    var title: String
    var notes: String = ""
    var priority: Priority = .none
    var dueDate: Date?
    var labels: [String] = []
    var sortOrder: Double = 0
    var createdAt: Date = .now
    var updatedAt: Date = .now
    var linear: CardLinear?
    /// The Linear issue a card on a personal board was imported from. Display and agent prompts only: it never
    /// syncs, marks the card dirty or archives the issue (only `linear` does). Optional so older store files decode.
    var importedFrom: CardLinear?
    var agent: CardAgent?
    /// This card's own T3 project; nil uses the board's. Optional so older store files decode.
    var t3: T3Link?
    /// This card's own Rex workspace; nil uses the board's. Optional so older store files decode.
    var rex: RexWorkspaceLink? = nil
    /// Set true only when created locally from QuickTaskSheet so a leading `/skill` prompt passes through verbatim.
    /// Cleared on MCP/Linear notes edits. Optional so older store files decode.
    var allowSlashPassthrough: Bool? = nil
    /// Local edits not yet pushed to Linear.
    var dirty: Bool = false
    /// Deleted locally; the Linear issue still has to be archived.
    var pendingArchive: Bool = false
    /// The user handles this card themselves: the board's mate must not touch it. nil means false, so
    /// older store.json files still decode. Only the user sets it, in the app.
    var mateHandsOff: Bool?
    /// URLs of this card's PRs that already got the board's PR labels, so each is labelled once (and a label
    /// the user removes by hand stays removed). Optional so older store files decode.
    var labelledPRs: [String]?
    /// Older builds: extra GitHub labels on top of the board's. Still honored until `prLabelOverride` is set
    /// (which clears it). Optional so older store files decode.
    var prLabels: [String]?
    /// This card's PR labels, replacing the board's: nil uses the board's (plus any legacy `prLabels`), empty
    /// means none. Set in New T3 Session, "PR Labels…" or the card panel. Optional so older store files decode.
    var prLabelOverride: [String]?
    /// T3 threads this card was linked to before its current one (a restart, or "Switch Thread…"), oldest first.
    /// Offered again by "Switch Thread…". Optional so older store files decode.
    var pastThreadIDs: [String]?
    /// The title tracks the agent thread's title in T3 (which T3 generates from the prompt), until the user
    /// renames the card. Set on cards made from a prompt. Optional so older store files decode.
    var titleFollowsThread: Bool?
    /// A card on a Linear board that stays on this Mac: sync never creates, updates or archives an issue for it,
    /// local edits don't mark it dirty, and pulls never remove it. Cleared (one way) by "Create Linear Ticket".
    /// nil means false, so older store files decode.
    var localOnly: Bool?
    /// false: the card never moves with its agent (In Progress / In Review / Done), whatever the board says.
    /// nil follows the board's "Move cards as agents progress", so older store files decode.
    var autoMove: Bool?
    /// The user's own move out of Done/Canceled turned `autoMove` off (shown as a hint). Cleared when the user
    /// sets the toggle. Optional so older store files decode.
    var autoMoveOffByMove: Bool?
    /// The card's last column change: where to, and what did it. Shown in the card panel; also in moves.log.
    var lastMove: CardMove?
    /// The Linear identifier of the issue this card is a sub-issue of (`PLA-123`). Set by sync and import from the
    /// issue's `parent`, so it is there even when the parent isn't on the board. Optional so older store files decode.
    var parentIdentifier: String?
    /// A parent card on the same board, for cards whose parent isn't a Linear issue. Set by `clawban_update_card`
    /// (never on cards synced with Linear, whose parent comes from Linear). Optional so older store files decode.
    var parentCardID: UUID?
    /// The mission this card is part of; a card belongs to at most one.
    var missionID: UUID?
    /// Set when the card moved to another Linear board with its issue: the issue follows on the next push.
    /// Optional so older store files decode.
    var rehome: CardRehome?

    /// The mate used to be called the master: store files keep the old key.
    enum CodingKeys: String, CodingKey {
        case id, boardID, columnID, title, notes, priority, dueDate, labels, sortOrder, createdAt, updatedAt, linear
        case importedFrom, agent, t3, rex, allowSlashPassthrough, dirty, pendingArchive, labelledPRs, prLabels, prLabelOverride, pastThreadIDs
        case titleFollowsThread, localOnly, autoMove, autoMoveOffByMove, lastMove, parentIdentifier, parentCardID, missionID
        case rehome
        case mateHandsOff = "masterHandsOff"
    }

    var effectiveRuntime: AgentRuntimeKind? {
        if let r = agent?.effectiveRuntime { return r }
        if rex != nil { return .rex }
        if t3 != nil { return .t3 }
        return nil
    }

    var isHandsOff: Bool { mateHandsOff == true }
    /// The labels this card's PRs get on `board`.
    func agentPRLabels(on board: Board) -> [String] { PRLabelLogic.effective(board: board.agentPRLabels, card: self) }
    /// The card may move as its agent progresses (when the board's auto-move is on too).
    var movesWithAgent: Bool { autoMove != false }
    var isLocalOnly: Bool { localOnly == true }
    /// The Linear issue this card is about: the synced one, else the one it was imported from.
    var linearIssue: CardLinear? { linear ?? importedFrom }
    /// "Link Linear Ticket…" applies: the card has no issue yet (synced or referenced), on any board.
    var canLinkLinearIssue: Bool { linearIssue == nil && !pendingArchive }
    /// For UI toggles: stores true or nil, never false.
    var isHandsOffBinding: Bool {
        get { isHandsOff }
        set { mateHandsOff = newValue ? true : nil }
    }
}

/// A named group of boards in the sidebar, made by the user. Boards in none sit under "Boards" or "Linear".
struct BoardSection: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var sortOrder: Double = 0
}

struct AppData: Codable {
    var boards: [Board] = []
    var cards: [Card] = []
    var version: Int = 1
    /// Optional so older store files decode.
    var sections: [BoardSection]?
}


/// One column change of a card, and what made it (you, auto-move, Linear sync, a tool call…).
struct CardMove: Codable, Hashable {
    var from: String
    var to: String
    var by: String
    var at: Date = .now
}

/// How prompts describe a board's linked canvases to the mate and to agents.
/// The user's standing instructions for mates: global (Settings) and per board (Board Settings). The mate gets them
/// in its starting prompt and again with every `clawban_board_status`, so edits reach a running mate.
enum MateInstructions {
    static let globalKey = "masterInstructions"

    static func clean(_ text: String?) -> String? {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func global(_ defaults: UserDefaults = .standard) -> String? { clean(defaults.string(forKey: globalKey)) }

    /// Global instructions, then the board's.
    static func text(board: Board, global: String? = MateInstructions.global()) -> String? {
        let parts = [("For every board", clean(global)), ("For this board", clean(board.mateInstructions))]
            .compactMap { label, text in text.map { (label, $0) } }
        guard !parts.isEmpty else { return nil }
        return parts.count == 1 ? parts[0].1 : parts.map { "\($0.0):\n\($0.1)" }.joined(separator: "\n\n")
    }

    static func section(_ board: Board, global: String? = MateInstructions.global()) -> String {
        guard let t = text(board: board, global: global) else { return "" }
        return "\n\n## The user's standing instructions\nFollow these on every card and event, on top of the rules above. "
            + "They can change: `clawban_board_status` always returns the current ones.\n\n" + t
    }
}

enum BoardCanvasPrompt {
    static let howTo = "A linked canvas is the board's living tracking page on Vitalize Studio. Read it with the "
        + "Vitalize MCP's canvas__get {id}; keep it current with canvas__publish {id, title, tsx or html} (the same id "
        + "keeps the link and bumps the version; only the canvas's owner can change it); add PRs or issues to it with "
        + "canvas__link {id, refs}."

    /// A prompt section for the board's canvases, or "" when it has none.
    static func section(_ board: Board?) -> String {
        guard let list = board?.linkedCanvases, !list.isEmpty else { return "" }
        let lines = list.map { "- \($0.title): \($0.url.absoluteString) (id `\($0.id)`)" }.joined(separator: "\n")
        return "## Board canvas\n\nThe board \"\(board?.name ?? "")\" tracks its work in:\n\(lines)\n\n\(howTo)\n\n"
    }
}
