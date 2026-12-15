import Foundation

/// The user's choices for the board of tickets due today. Global, in UserDefaults.
enum DueTodaySettings {
    static let autoKey = "dueToday.auto"
    static let overdueKey = "dueToday.includeOverdue"
    static let instructionsKey = "dueToday.instructions"
    static let mateKey = "dueToday.startMaster"

    /// Build the board on its own each day. Off until the user turns it on.
    static var auto: Bool { UserDefaults.standard.bool(forKey: autoKey) }
    static var includeOverdue: Bool { UserDefaults.standard.bool(forKey: overdueKey) }
    /// Standing instructions for the day board's mate (what to do with the day's tickets).
    static var instructions: String? { MateInstructions.clean(UserDefaults.standard.string(forKey: instructionsKey)) }
    /// Start a mate on a new day board when there are instructions to give it.
    static var startMate: Bool {
        UserDefaults.standard.object(forKey: mateKey) == nil ? true : UserDefaults.standard.bool(forKey: mateKey)
    }
}

enum DueToday {
    /// "Due Thu Dec 10".
    static func boardName(day: String) -> String {
        guard let date = LinearDates.fromDay(day) else { return "Due Today" }
        return "Due " + dayFormatter.string(from: date)
    }

    /// Every day board starts with this icon.
    static let icon = "📅"

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE MMM d")
        return f
    }()

    /// A new day board: personal columns, the mate instructions given, and the agent project of the most recent
    /// earlier day board (else the board named "Misc"), so a mate can start without setup.
    static func newBoard(day: String, includeOverdue: Bool, instructions: String?, inheriting: Board?) -> Board {
        var b = Board(name: boardName(day: day), symbol: "calendar.badge.clock", columns: Board.personalColumns())
        b.icon = .emoji(icon)
        b.dueToday = DueTodayLink(day: day, includeOverdue: includeOverdue)
        b.mateInstructions = instructions
        b.t3 = inheriting?.t3
        b.rex = inheriting?.rex
        b.models = inheriting?.models
        return b
    }

    /// Columns that copy Linear's workflow states: the union of the teams' states by name, in workflow order
    /// (triage, backlog, unstarted, started, completed, canceled, then Linear's own order). Empty when there are none,
    /// so the caller keeps the personal columns.
    static func columns(from teamStates: [[LinearState]]) -> [BoardColumn] {
        let typeOrder = ["triage", "backlog", "unstarted", "started", "completed", "canceled"]
        var seen = Set<String>()
        var states: [LinearState] = []
        for team in teamStates {
            for s in team where seen.insert(s.name.lowercased()).inserted { states.append(s) }
        }
        states.sort {
            let a = typeOrder.firstIndex(of: $0.type) ?? typeOrder.count
            let b = typeOrder.firstIndex(of: $1.type) ?? typeOrder.count
            return (a, $0.position) < (b, $1.position)
        }
        return states.map { s in
            let role = ColumnRole(linearType: s.type, name: s.name)
            return BoardColumn(name: s.name, role: role, colorHex: s.color, hidden: role == .canceled)
        }
    }

    /// The column a ticket belongs in: the one named like its Linear state, else the first with the state's role.
    static func column(for issue: LinearIssueDetail, in board: Board) -> UUID? {
        if let named = board.columns.first(where: { $0.name.caseInsensitiveCompare(issue.state.name) == .orderedSame }) {
            return named.id
        }
        let role = ColumnRole(linearType: issue.state.type, name: issue.state.name)
        return board.columns.first { $0.role == role && !$0.hidden }?.id
    }

    static func inheritedBoard(in boards: [Board], excludingDay day: String) -> Board? {
        let earlier = boards.filter { $0.dueToday != nil && $0.dueToday?.day != day && $0.hasAgentWorkspace }
            .max { ($0.dueToday?.day ?? "") < ($1.dueToday?.day ?? "") }
        return earlier ?? boards.first { $0.name.caseInsensitiveCompare("Misc") == .orderedSame && $0.hasAgentWorkspace }
    }

    /// A ticket due on the board's day that isn't on the board.
    struct Missing: Identifiable {
        var issue: LinearIssueDetail
        /// The user deleted it from the board earlier.
        var wasRemoved: Bool
        var id: String { issue.id }
    }

    struct Outcome {
        var board: Board
        var created: Bool
        var added: Int
        var total: Int
    }
}

/// Builds and refreshes the board of Linear tickets due today. Runs at launch and every few minutes while
/// enabled in Settings, and on demand (Settings button, the `clawban_create_due_today_board` MCP tool).
@MainActor
@Observable
final class DueTodayAutomation {
    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var lastRun: Date?
    private(set) var lastOutcome: String?

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let linear: LinearSync
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Fetches the tickets; replaced in tests.
    @ObservationIgnored var fetch: (_ client: LinearClient, _ day: String, _ overdue: Bool) async throws -> [LinearIssueDetail] = { client, day, overdue in
        try await client.dueIssues(day: day, includeOverdue: overdue)
    }
    /// The workflow states of the teams the tickets belong to (to copy as columns); replaced in tests.
    @ObservationIgnored var fetchStates: (_ client: LinearClient, _ teamIDs: [String]) async throws -> [String: [LinearState]] = { client, ids in
        try await client.teamStates(teamIDs: ids)
    }
    /// Starts a mate on a board; replaced in tests.
    @ObservationIgnored var startMate: ((_ boardID: UUID) async throws -> Void)?
    @ObservationIgnored var today: () -> String = { LinearDates.day(.now) ?? "" }

    static let interval: Duration = .seconds(600)

    init(store: AppStore, linear: LinearSync) {
        self.store = store
        self.linear = linear
        startMate = { id in _ = try await MateSession.start(boardID: id, store: store) }
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20)) // let the first Linear sync go first
            while !Task.isCancelled {
                // Today's board is topped up with new tickets whether or not it's built automatically.
            if let self, DueTodaySettings.auto || self.store.dueTodayBoard(day: self.today()) != nil {
                _ = try? await self.run(startMateIfNew: true)
            }
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    /// Builds today's board, or adds newly due tickets to it. `overdue` nil uses the Settings choice.
    @discardableResult
    func run(day requested: String? = nil, name: String? = nil, t3: T3Link? = nil, rex: RexWorkspaceLink? = nil,
             overdue: Bool? = nil, instructions: String? = nil, models: BoardModels? = nil,
             rexModels: BoardRexModels? = nil, startMateIfNew: Bool = true) async throws -> DueToday.Outcome {
        guard !isRunning else { throw LinearError(message: "Already building today's board.") }
        isRunning = true
        defer { isRunning = false }
        do {
            guard let client = linear.client else {
                throw LinearError(message: "Connect Linear in Settings first.")
            }
            let day = requested ?? today()
            var board = store.dueTodayBoard(day: day)
            let includeOverdue = overdue ?? board?.dueToday?.includeOverdue ?? DueTodaySettings.includeOverdue
            let issues = try await fetch(client, day, includeOverdue)
            let created = board == nil
            // Nothing due and no board yet: don't make an empty one.
            if board == nil, issues.isEmpty {
                lastRun = .now
                throw LinearError(message: "No open tickets assigned to you are due today.")
            }
            if board == nil {
                let given = MateInstructions.clean(instructions) ?? DueTodaySettings.instructions
                let inherit = DueToday.inheritedBoard(in: store.data.boards, excludingDay: day)
                var new = DueToday.newBoard(day: day, includeOverdue: includeOverdue, instructions: given, inheriting: inherit)
                // Copy Linear's states as columns so cards sit where they are in Linear and moves can follow.
                let teamIDs = Array(Set(issues.map(\.team.id))).sorted()
                if !teamIDs.isEmpty, let states = try? await fetchStates(client, teamIDs) {
                    let cols = DueToday.columns(from: teamIDs.compactMap { states[$0] })
                    if !cols.isEmpty { new.columns = cols }
                }
                if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { new.name = name }
                if let rex {
                    var updated = rex
                    var merged = new.rex?.models ?? BoardRexModels()
                    if let m = rex.models?.mate { merged.mate = m }
                    if let m = rex.models?.minion { merged.minion = m }
                    if let m = rex.models?.agent { merged.agent = m }
                    if let m = rexModels?.mate { merged.mate = m }
                    if let m = rexModels?.minion { merged.minion = m }
                    if let m = rexModels?.agent { merged.agent = m }
                    updated.models = (merged.mate == nil && merged.minion == nil && merged.agent == nil) ? nil : merged
                    new.rex = updated
                    new.t3 = nil
                    new.models = nil
                } else if let t3 {
                    new.t3 = t3
                    new.rex = nil
                } else if let rm = rexModels, var existingRex = new.rex {
                    var merged = existingRex.models ?? BoardRexModels()
                    if let m = rm.mate { merged.mate = m }
                    if let m = rm.minion { merged.minion = m }
                    if let m = rm.agent { merged.agent = m }
                    existingRex.models = merged
                    new.rex = existingRex
                }
                if let models, !models.isEmpty {
                    // Roles without a model keep the inherited one.
                    var merged = new.models ?? BoardModels()
                    for role in T3ThreadRole.allCases { if let m = models[role] { merged[role] = m } }
                    new.models = merged
                }
                board = store.addBoardQuietly(new)
            }
            guard let board else { throw LinearError(message: "Couldn't create the board.") }
            let added = store.addDueIssues(issues, boardID: board.id)
            lastError = nil
            lastRun = .now
            lastOutcome = created ? "Built \(board.name) with \(added.count) tickets."
                                  : added.isEmpty ? "Up to date." : "Added \(added.count) new tickets."
            if created, startMateIfNew, DueTodaySettings.startMate, board.mateInstructions != nil,
               board.hasAgentWorkspace, board.mate == nil {
                do { try await startMate?(board.id) } catch {
                    lastError = "Built the board, but the mate didn't start: \(error.localizedDescription)"
                }
            }
            return DueToday.Outcome(board: store.board(board.id) ?? board, created: created, added: added.count,
                                    total: issues.count)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// The tickets due on `boardID`'s day that aren't on it: new ones, and ones deleted from it earlier.
    func missingTickets(boardID: UUID) async throws -> [DueToday.Missing] {
        guard let client = linear.client else { throw LinearError(message: "Connect Linear in Settings first.") }
        guard let board = store.board(boardID), let link = board.dueToday else { return [] }
        let issues = try await fetch(client, link.day, link.includeOverdue)
        let have = Set(store.data.cards.filter { $0.boardID == boardID && !$0.pendingArchive }.compactMap { $0.linearIssue?.issueID })
        let removed = Set(link.dismissedIssueIDs ?? [])
        return issues.filter { !have.contains($0.id) }.map { DueToday.Missing(issue: $0, wasRemoved: removed.contains($0.id)) }
    }

    /// Adds the chosen tickets to the board, bringing back ones that were deleted from it.
    @discardableResult
    func add(_ issues: [LinearIssueDetail], to boardID: UUID) -> Int {
        store.addDueIssues(issues, boardID: boardID, includeDismissed: true).count
    }
}
