import Foundation
import Observation

/// Two-way sync between Linear-backed boards and Linear.
///
/// Each pass, per board: mirror the team's workflow states as columns, push local changes
/// (creates, edits, moves, deletes → archive), then pull issues. A card with unpushed edits
/// is never overwritten by a pull; otherwise the newer Linear `updatedAt` wins. Local-only cards
/// (`Card.localOnly`) are left out entirely: never created, updated or archived in Linear, never removed by a pull.
@MainActor
@Observable
final class LinearSync {
    private(set) var isSyncing = false
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?
    /// The Linear API key, if the user pasted one instead of signing in. Saved by `saveKey` (see `Secrets`) and deleted
    /// only by `removeKey` (the user's "Remove Key").
    private(set) var apiKey: String?

    func saveKey(_ key: String) {
        apiKey = key
        Secrets.set(key, for: "linear-api-key")
    }

    func removeKey() {
        apiKey = nil
        Secrets.remove("linear-api-key")
    }

    /// Signed in through Linear's MCP server (no API key needed). Used over the API key when both are set.
    private(set) var oauth: LinearOAuthSession?
    var isSignedIn: Bool { oauth != nil }

    /// Opens Linear's consent page in the browser and keeps the tokens it hands back. Returns the user's name.
    @discardableResult
    func signIn() async throws -> String {
        let tokens = try await LinearOAuth.signIn()
        let session = LinearOAuthSession(tokens: tokens)
        let name = try await LinearClient(auth: .oauth(session)).viewerName()
        LinearOAuthSession.store(tokens)
        oauth = session
        return name
    }

    func signOut() {
        oauth = nil
        Secrets.remove(LinearOAuthSession.secretsAccount)
    }

    /// Tests only: sign in with made-up tokens, never touching the secrets file.
    func useOAuthForTesting(_ tokens: LinearOAuthTokens) {
        oauth = LinearOAuthSession(tokens: tokens, save: { _ in })
    }

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var rerunRequested = false

    static let interval: Duration = .seconds(60)

    init(store: AppStore) {
        self.store = store
        self.apiKey = Secrets.get("linear-api-key")
        if let tokens = LinearOAuthSession.load() { self.oauth = LinearOAuthSession(tokens: tokens) }
        store.onLocalLinearChange = { [weak self] in self?.scheduleSoon() }
        store.onReferencedIssueMoved = { [weak self] issue, role, name in
            Task { [weak self] in await self?.followMove(issue: issue, role: role, columnName: name) }
        }
    }

    /// A card that only references a Linear issue (personal boards, like Due Today) moved to a column: set the issue
    /// to the matching workflow state of its team. A team without such a state, or a refusal, leaves Linear as it is.
    func followMove(issue: CardLinear, role: ColumnRole, columnName: String) async {
        guard let client else { return }
        do {
            let states = try await client.issueTeamStates(issueID: issue.issueID)
            // A state named like the column wins (the Due Today board copies the team's states); else the column's role.
            guard let state = states.first(where: { $0.name.caseInsensitiveCompare(columnName) == .orderedSame })
                ?? role.linearState(in: states) else {
                Self.log("\(issue.identifier): no Linear state for \(role.label)")
                return
            }
            try await client.setIssueState(id: issue.issueID, stateID: state.id)
            Self.log("\(issue.identifier): Linear state → \(state.name)")
        } catch {
            Self.log("\(issue.identifier): couldn't update Linear state: \(error.localizedDescription)")
        }
    }

    var isConfigured: Bool { client != nil }

    var client: LinearClient? {
        if let oauth { return LinearClient(auth: .oauth(oauth)) }
        guard let apiKey, !apiKey.isEmpty else { return nil }
        return LinearClient(apiKey: apiKey)
    }

    func start() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncAll()
                try? await Task.sleep(for: LinearSync.interval)
            }
        }
    }

    /// Push local edits shortly after they happen, batching rapid edits.
    func scheduleSoon() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            // Run the pass in its own task: cancelling the debounce for a newer edit must not
            // cancel a pass already talking to Linear (that surfaced as a "cancelled" sync error).
            Task { [weak self] in await self?.syncAll() }
        }
    }

    func syncAll() async {
        guard let client else { return }
        if isSyncing { rerunRequested = true; return }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            rerunRequested = false
            var errors: [String] = []
            for board in store.boards where board.isLinear {
                do {
                    try await sync(boardID: board.id, client: client)
                    setBoardSync(board.id, error: nil)
                } catch {
                    errors.append("\(board.name): \(error.localizedDescription)")
                    Self.log("\(board.name): \(error.localizedDescription)")
                    setBoardSync(board.id, error: error.localizedDescription)
                }
            }
            lastError = errors.isEmpty ? nil : errors.joined(separator: "\n")
            lastSyncedAt = .now
        } while rerunRequested
    }

    func sync(boardID: UUID) async {
        guard let client else { return }
        // One pass at a time: two overlapping pushes could create the same issue twice.
        if isSyncing { rerunRequested = true; return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await sync(boardID: boardID, client: client)
            setBoardSync(boardID, error: nil)
        } catch {
            setBoardSync(boardID, error: error.localizedDescription)
            Self.log("\(store.board(boardID)?.name ?? "board"): \(error.localizedDescription)")
        }
        if rerunRequested { isSyncing = false; await syncAll() }
    }

    /// Sync errors go to ~/Library/Logs/Clawban/sync.log as well, so a passing failure can be read later.
    nonisolated static func log(_ line: String, file: String = "sync.log") {
        // Unit tests mustn't write into the user's real logs.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Clawban")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: file)
        let entry = Data("\(Date.now.formatted(.iso8601)) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: entry)
        } else {
            try? entry.write(to: url)
        }
    }

    private func setBoardSync(_ boardID: UUID, error: String?) {
        store.syncMutate { data in
            guard let i = data.boards.firstIndex(where: { $0.id == boardID }) else { return }
            data.boards[i].linear?.lastSyncError = error
            if error == nil { data.boards[i].linear?.lastSyncedAt = .now }
        }
    }

    // MARK: One board

    /// One pass for one board with the given client (internal so tests can pass a client on a fake session).
    func sync(boardID: UUID, client: LinearClient) async throws {
        guard let link = store.board(boardID)?.linear else { return }
        let states = try await client.states(teamID: link.teamID)
        reconcileColumns(boardID: boardID, states: states)
        rejections = []
        try await push(boardID: boardID, link: link, client: client)
        let issues = try await client.issues(teamID: link.teamID, projectID: link.projectID)
        pull(boardID: boardID, issues: issues)
        // The rest of the board synced; surface what Linear refused (shown until the next clean pass).
        if !rejections.isEmpty { throw LinearError(message: rejections.joined(separator: " ")) }
    }

    /// Columns mirror workflow states. Column order is local: existing columns keep the user's order, and a
    /// state new to the board goes right after the nearest state before it in Linear's order (first if none).
    /// Order is never pushed to Linear. Hidden flags survive; cards in a column whose state disappeared move
    /// to the first column.
    func reconcileColumns(boardID: UUID, states: [LinearState]) {
        store.syncMutate { data in
            guard let bi = data.boards.firstIndex(where: { $0.id == boardID }) else { return }
            let stateByID = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var seen = Set<String>()
            var columns: [BoardColumn] = data.boards[bi].columns.compactMap { col in
                guard let sid = col.linearStateID, let s = stateByID[sid], seen.insert(sid).inserted else { return nil }
                var c = col
                c.name = s.name
                c.role = ColumnRole(linearType: s.type, name: s.name)
                c.colorHex = s.color ?? c.colorHex  // the MCP server sends no colors: keep the last known one
                return c
            }
            for (k, s) in states.enumerated() where !columns.contains(where: { $0.linearStateID == s.id }) {
                let role = ColumnRole(linearType: s.type, name: s.name)
                let new = BoardColumn(name: s.name, role: role, linearStateID: s.id,
                                      colorHex: s.color, hidden: role == .canceled)
                // States are visited in Linear's order, so earlier new states are already placed.
                let after = states[..<k].reversed().lazy
                    .compactMap { p in columns.firstIndex { $0.linearStateID == p.id } }.first
                columns.insert(new, at: after.map { $0 + 1 } ?? 0)
            }
            guard !columns.isEmpty else { return }
            let keep = Set(columns.map(\.id))
            let fallback = columns.first(where: { !$0.hidden })?.id ?? columns[0].id
            for ci in data.cards.indices where data.cards[ci].boardID == boardID && !keep.contains(data.cards[ci].columnID) {
                data.cards[ci].columnID = fallback
                data.cards[ci].lastMove = CardMove(from: "a removed column", to: columns.first { $0.id == fallback }?.name ?? "?",
                                                   by: "Linear sync (its Linear state was removed)")
            }
            if data.boards[bi].columns != columns { data.boards[bi].columns = columns }
        }
    }

    /// Changes Linear refused during the last push, as messages for the board's sync status.
    @ObservationIgnored private var rejections: [String] = []

    private func push(boardID: UUID, link: LinearLink, client: LinearClient) async throws {
        // Deletes → archive in Linear (reversible there).
        for card in store.data.cards where card.boardID == boardID && card.pendingArchive {
            if let issueID = card.linear?.issueID, !card.isLocalOnly {
                try await client.archiveIssue(id: issueID)
            }
            store.syncMutate { $0.cards.removeAll { $0.id == card.id } }
        }

        for card in store.data.cards where card.boardID == boardID && card.dirty && !card.pendingArchive
            && !card.isLocalOnly {
            guard let board = store.board(boardID) else { return }
            let stateID = board.columns.first { $0.id == card.columnID }?.linearStateID
            let editedAt = card.updatedAt
            let result: LinearClient.IssueResult
            do {
                if let issueID = card.linear?.issueID {
                    // A card moved here from another Linear board takes its issue along: team and project too.
                    let moved = card.rehome
                    result = try await client.updateIssue(
                        id: issueID, stateID: stateID, title: card.title, description: card.notes,
                        priority: card.priority.rawValue, dueDate: LinearDates.day(card.dueDate),
                        teamID: moved == nil ? nil : link.teamID, projectID: moved == nil ? nil : link.projectID,
                        clearProject: moved?.clearProject == true)
                } else {
                    result = try await client.createIssue(
                        teamID: link.teamID, projectID: link.projectID, stateID: stateID, title: card.title,
                        description: card.notes, priority: card.priority.rawValue, dueDate: LinearDates.day(card.dueDate))
                }
            } catch let error as LinearError {
                // Linear refused this change (e.g. moving to "Duplicate" needs a duplicate relation).
                // Undo it locally instead of failing every sync: the pull below restores Linear's
                // version of an existing issue. Network errors still fail the pass and retry.
                let name = card.linear?.identifier ?? "“\(card.title)”"
                rejections.append("\(name): Linear refused the change (\(error.localizedDescription)), so it was undone.")
                Self.log("\(name): rejected by Linear: \(error.localizedDescription)")
                store.syncMutate { data in
                    guard let i = data.cards.firstIndex(where: { $0.id == card.id }) else { return }
                    data.cards[i].dirty = false
                    data.cards[i].linear?.remoteUpdatedAt = nil
                    // A move to this board that Linear refused: the issue is still where it was, so the card goes back.
                    if let moved = data.cards[i].rehome {
                        data.cards[i].rehome = nil
                        if data.boards.contains(where: { $0.id == moved.fromBoardID }) {
                            data.cards[i].boardID = moved.fromBoardID
                            data.cards[i].columnID = moved.fromColumnID
                        }
                    }
                }
                continue
            }
            store.syncMutate { data in
                guard let i = data.cards.firstIndex(where: { $0.id == card.id }) else { return }
                let pinned = data.cards[i].linear?.pinnedStateID
                data.cards[i].linear = CardLinear(issueID: result.id, identifier: result.identifier,
                                                  url: result.url, remoteUpdatedAt: LinearDates.parse(result.updatedAt),
                                                  pinnedStateID: pinned)
                data.cards[i].rehome = nil
                // An edit made while the request was in flight stays dirty for the next pass.
                if data.cards[i].updatedAt == editedAt { data.cards[i].dirty = false }
            }
        }
    }

    func pull(boardID: UUID, issues: [LinearIssue]) {
        HangWatchdog.mark("LinearSync.pull")
        store.syncMutate { data in
            guard let board = data.boards.first(where: { $0.id == boardID }) else { return }
            let columnForState = Dictionary(board.columns.compactMap { c in c.linearStateID.map { ($0, c.id) } },
                                            uniquingKeysWith: { a, _ in a })
            let fallback = board.columns.first(where: { !$0.hidden })?.id ?? board.columns.first?.id
            var seen = Set<String>()
            // Where each issue's card is, looked up once (a scan of every card per issue adds up on big stores).
            var indexByIssue: [String: Int] = [:]
            for (i, c) in data.cards.enumerated() {
                if let id = c.linear?.issueID, indexByIssue[id] == nil { indexByIssue[id] = i }
            }

            for issue in issues where issue.archivedAt == nil {
                seen.insert(issue.id)
                guard let columnID = columnForState[issue.state.id] ?? fallback else { continue }
                let remoteDate = LinearDates.parse(issue.updatedAt)
                let labels = issue.labels?.nodes.map(\.name) ?? []

                if let i = indexByIssue[issue.id] {
                    // The parent link isn't an edit: it follows Linear even for a card with unpushed edits, and for
                    // cards whose `updatedAt` hasn't moved since before parents were read.
                    if data.cards[i].parentIdentifier != issue.parent?.identifier {
                        data.cards[i].parentIdentifier = issue.parent?.identifier
                        data.cards[i].parentCardID = nil
                    }
                    var c = data.cards[i]
                    // A card that lives on another board (moved there, its issue not re-homed yet) isn't this board's to update.
                    if c.dirty || c.pendingArchive || c.boardID != boardID { continue }
                    if let known = c.linear?.remoteUpdatedAt, let remoteDate, remoteDate <= known { continue }
                    c.title = issue.title
                    c.notes = issue.description ?? ""
                    c.priority = Priority(rawValue: issue.priority) ?? .none
                    c.dueDate = LinearDates.fromDay(issue.dueDate)
                    c.labels = labels
                    if c.autoMove == false && c.columnID != columnID {
                        // Pinned (auto-move off): Linear's status changes (e.g. Linear's GitHub integration
                        // marking it Done on merge) don't move the card. Remember Linear's state for the hint.
                        c.linear?.pinnedStateID = issue.state.id
                    } else {
                        c.linear?.pinnedStateID = nil
                        if c.columnID != columnID {
                            // Entering a column: to its top, like every other move.
                            c.sortOrder = AppStore.topSortOrder(data.cards, boardID: boardID, columnID: columnID, excluding: c.id)
                            let from = c.columnID
                            c.columnID = columnID
                            AppStore.noteMove(&c, from: from, board: board,
                                              by: "Linear sync (the ticket's status changed in Linear)")
                        }
                    }
                    c.linear?.remoteUpdatedAt = remoteDate
                    c.linear?.identifier = issue.identifier
                    c.linear?.url = issue.url
                    c.updatedAt = remoteDate ?? .now
                    data.cards[i] = c
                } else {
                    data.cards.append(Card(
                        boardID: boardID, columnID: columnID, title: issue.title, notes: issue.description ?? "",
                        priority: Priority(rawValue: issue.priority) ?? .none,
                        dueDate: LinearDates.fromDay(issue.dueDate), labels: labels,
                        sortOrder: issue.sortOrder ?? 0, updatedAt: remoteDate ?? .now,
                        linear: CardLinear(issueID: issue.id, identifier: issue.identifier, url: issue.url,
                                           remoteUpdatedAt: remoteDate),
                        parentIdentifier: issue.parent?.identifier))
                }
            }

            // Issues that left the board's scope in Linear (archived, deleted, moved to another
            // project or team). Keep cards with an agent still working so their thread isn't lost.
            data.cards.removeAll { c in
                guard c.boardID == boardID, !c.isLocalOnly, let id = c.linear?.issueID else { return false }
                return !seen.contains(id) && !c.dirty && !c.pendingArchive && c.agent?.status.isActive != true
            }
        }
    }
}
