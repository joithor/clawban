import Foundation
import Observation

/// Single source of truth. Every mutation goes through here so it is saved and,
/// for Linear boards, marked dirty for the next push.
@MainActor
@Observable
final class AppStore {
    /// The persisted state. Storage is observation-ignored: views register only the narrow signals the queries
    /// below hand out (one card, one board, a board's layout, derived aggregates), so one card's agent changing
    /// re-evaluates that card's views and not everything that reads the store. Reading `data` itself is the
    /// coarse dependency (any change), for rarely shown sheets and for services (where nothing is tracked).
    @ObservationIgnored var storage: AppData
    var data: AppData {
        access(keyPath: \.data)
        return storage
    }

    /// Every mutation goes through here: the coarse `data` observers are notified, then the diff against the
    /// previous state bumps the narrow signals (see `publishChanges(from:)`). Reads are untracked.
    ///
    /// Inside `batch(_:)` a write only mutates: the state from before the batch is diffed once when it ends.
    private var live: AppData {
        get { storage }
        _modify {
            if batchDepth > 0 {
                if batchStart == nil {
                    // First write of the batch: remember the state to diff against, and tell `data` observers.
                    batchStart = storage
                    _$observationRegistrar.willSet(self, keyPath: \.data)
                }
                yield &storage
            } else {
                let old = storage
                _$observationRegistrar.willSet(self, keyPath: \.data)
                yield &storage
                _$observationRegistrar.didSet(self, keyPath: \.data)
                publishChanges(from: old)
            }
        }
    }

    @ObservationIgnored private var batchDepth = 0
    /// The state before the open batch's first write (nil: nothing written yet).
    @ObservationIgnored private var batchStart: AppData?

    /// Run several writes as one change: observers and the narrow signals are notified once, at the end of the
    /// outermost batch, from the diff against the state before it (each `live` write otherwise diffs every card).
    /// Nested batches join the outer one. Saving is unchanged: `save()` snapshots the data as it is when called.
    func batch<T>(_ body: () throws -> T) rethrows -> T {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0, let old = batchStart {
                batchStart = nil
                _$observationRegistrar.didSet(self, keyPath: \.data)
                publishChanges(from: old)
            }
        }
        return try body()
    }

    /// Changes the card at `i` (and nothing else) and publishes only what one card can touch: its signal, its
    /// board's layout and summary, and the aggregates (`publishCardChanges`). A plain `live` write diffs every card
    /// and rebuilds every board's summary, which at a few thousand cards is ~10 ms of main thread per write, and a
    /// poll writes one agent card after another. Inside `batch` it's an ordinary write (the batch diffs once).
    /// Nothing is published when the change leaves the card as it was.
    func writeCard(at i: Int, _ change: (inout Card) -> Void) {
        guard batchDepth == 0 else {
            change(&live.cards[i])
            return
        }
        let old = storage.cards[i]
        var new = old
        change(&new)
        guard new != old else { return }
        _$observationRegistrar.willSet(self, keyPath: \.data)
        storage.cards[i] = new
        _$observationRegistrar.didSet(self, keyPath: \.data)
        publishCardChanges([(old, new)])
    }

    /// `writeCard` for several cards: `change` may change only the cards at `indices` (it gets every card, to read
    /// the others), and adds or removes none.
    func writeCards(at indices: Set<Int>, _ change: (inout [Card]) -> Void) {
        guard batchDepth == 0 else {
            change(&live.cards)
            return
        }
        let before = indices.map { ($0, storage.cards[$0]) }
        var cards = storage.cards
        change(&cards)
        precondition(cards.count == storage.cards.count, "writeCards added or removed cards")
        let changes = before.map { (old: $0.1, new: cards[$0.0]) }.filter { $0.old != $0.new }
        guard !changes.isEmpty else { return }
        _$observationRegistrar.willSet(self, keyPath: \.data)
        storage.cards = cards
        _$observationRegistrar.didSet(self, keyPath: \.data)
        publishCardChanges(changes)
    }

    // Narrow change tokens (see AppStoreObservation.swift).
    @ObservationIgnored var cardSignals: [UUID: StoreSignal] = [:]
    /// Told when cards on a board (by its id) change column, before the views update.
    @ObservationIgnored var cardMoveObservers: [UUID: ([CardRelocation]) -> Void] = [:]
    @ObservationIgnored var boardSignals: [UUID: StoreSignal] = [:]
    @ObservationIgnored var layoutSignals: [UUID: StoreSignal] = [:]
    @ObservationIgnored var summaries: [UUID: BoardSummary] = [:]
    /// Bumped when a board is added or removed, its order changes, or it turns Linear/personal.
    @ObservationIgnored let boardListSignal = StoreSignal()
    /// Bumped when any card is added or removed (what a lookup of a missing card waits on).
    @ObservationIgnored let cardSetSignal = StoreSignal()
    /// What the sidebar lists under Agents (ids by group), what the menu bar counts. Assigned only when it changed.
    var agentGroups: [AgentGroupEntry] = []
    var needingUserIDs: [UUID] = []
    var selectedBoardID: UUID?
    var selectedCardID: UUID?
    /// The card whose title is being edited on the board: a click or drag in its text field isn't one on the card.
    @ObservationIgnored var editingTitleCardID: UUID?
    /// Each board's mate panel: open or closed, its tab, its width. Boards not listed have a new board's (closed,
    /// Chat). Saved to `panelDefaults` on every change (see `MatePanelStates`).
    private(set) var matePanels: [UUID: MatePanelState] = [:]
    /// Where `matePanels` is saved; nil keeps it in memory only.
    @ObservationIgnored private let panelDefaults: UserDefaults?

    /// The board's mate panel state.
    func matePanel(for boardID: UUID) -> MatePanelState { matePanels[boardID] ?? MatePanelState() }

    /// Changes the board's mate panel state and saves it (only when something changed).
    func updateMatePanel(for boardID: UUID, _ change: (inout MatePanelState) -> Void) {
        var state = matePanel(for: boardID)
        change(&state)
        guard state != matePanel(for: boardID) else { return }
        matePanels[boardID] = state
        if let panelDefaults { MatePanelStates.save(matePanels, to: panelDefaults) }
    }

    /// Opens the board's mate panel on `tab`.
    func openMatePanel(for boardID: UUID, tab: MatePanelTab) {
        updateMatePanel(for: boardID) { $0.isOpen = true; $0.tab = tab }
    }

    /// The board's mate panel width: the one the user dragged it to, else the width saved before widths were per
    /// board, else the ideal. Clamped to the panel's limits (not to the window; the view does that).
    func matePanelWidth(for boardID: UUID) -> CGFloat {
        if let w = matePanel(for: boardID).width { return PanelWidth.mate.clamp(CGFloat(w)) }
        return panelDefaults.map { PanelWidth.mate.saved(in: $0) } ?? PanelWidth.mate.ideal
    }

    func setMatePanelWidth(_ width: CGFloat, for boardID: UUID) {
        let w = Double(PanelWidth.mate.clamp(width).rounded())
        updateMatePanel(for: boardID) { $0.width = w }
    }

    /// Whether the selected board's mate panel is open.
    var matePanelOpen: Bool {
        get { selectedBoardID.map { matePanel(for: $0).isOpen } ?? false }
        set {
            guard let id = selectedBoardID else { return }
            updateMatePanel(for: id) { $0.isOpen = newValue }
        }
    }
    /// A one-line message for the user about something that happened in the background (e.g. a ticket that couldn't
    /// be linked after its sheet closed); shown as a dismissible banner on the board. Not persisted.
    var notice: String?
    /// A card ⌘-clicked on the board while the mate panel is open: the open chat puts a mention of it at its cursor,
    /// then clears this. Not persisted.
    var mateMentionRequest: MateMentionRequest?
    /// A board whose inbox tray should open (set by `clawban://board/<id>/inbox`); the tray clears it once it has.
    var inboxExpandRequest: UUID?

    @ObservationIgnored private let fileURL: URL
    /// Board icon images live in an `icons` folder next to the store file.
    @ObservationIgnored let iconsDirectory: URL
    /// The mate's HTML canvases live in a `canvases` folder next to the store file, one `<id>.html` each.
    @ObservationIgnored let canvasesDirectory: URL
    /// Where `clawban_show_board` writes its pages, one file per board.
    var boardPagesDirectory: URL { fileURL.deletingLastPathComponent().appendingPathComponent("board-pages", isDirectory: true) }
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// The save being encoded and written off the main thread (`save()`), so the next one writes after it.
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    /// Called after a local edit to a Linear-backed card, so the sync engine can push soon.
    @ObservationIgnored var onLocalLinearChange: (() -> Void)?
    /// A card on a personal board that references a Linear issue moved to a column with this role: Linear's state
    /// should follow. (Cards on Linear boards are pushed by the sync instead.)
    @ObservationIgnored var onReferencedIssueMoved: ((_ issue: CardLinear, _ role: ColumnRole, _ columnName: String) -> Void)?

    /// `panelDefaults` is where each board's mate panel state is saved; nil (the default) uses the app's defaults
    /// for the app's own store file and keeps it in memory for any other file (tests).
    init(fileURL: URL? = nil, panelDefaults: UserDefaults? = nil) {
        let url = fileURL ?? AppStore.defaultFileURL()
        self.fileURL = url
        self.panelDefaults = panelDefaults ?? (fileURL == nil ? AppDefaults.current : nil)
        self.iconsDirectory = url.deletingLastPathComponent().appendingPathComponent("icons", isDirectory: true)
        self.canvasesDirectory = url.deletingLastPathComponent().appendingPathComponent("canvases", isDirectory: true)
        if let raw = try? Data(contentsOf: url) {
            if let decoded = try? AppStore.decoder.decode(AppData.self, from: raw) {
                storage = decoded
            } else {
                // Never overwrite data we couldn't read: keep a copy next to it.
                let backup = url.deletingPathExtension()
                    .appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
                try? FileManager.default.copyItem(at: url, to: backup)
                storage = AppData()
            }
        } else {
            storage = AppData()
        }
        if live.boards.isEmpty { seed() }
        if let panelDefaults = self.panelDefaults { matePanels = MatePanelStates.load(from: panelDefaults) }
        selectedBoardID = live.boards.sorted { $0.sortOrder < $1.sortOrder }.first?.id
        refreshAggregates()
    }

    /// A read-only stand-in for `other`, as it is now: what a hidden board canvas reads so later changes to
    /// the real store don't re-evaluate it. Never saved (nothing mutates it).
    init(frozenCopyOf other: AppStore) {
        fileURL = other.fileURL
        iconsDirectory = other.iconsDirectory
        canvasesDirectory = other.canvasesDirectory
        panelDefaults = nil
        storage = other.storage
        selectedBoardID = other.selectedBoardID
        selectedCardID = other.selectedCardID
        agentGroups = other.agentGroups
        needingUserIDs = other.needingUserIDs
    }

    static func defaultFileURL() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("store.json")
        migrateLegacyStore(to: url)
        return url
    }

    /// The app used to be called Clawverview. Copy (never move) its store over on first launch as Clawban.
    private static func migrateLegacyStore(to url: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return }
        let legacy = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawverview", isDirectory: true)
            .appendingPathComponent("store.json")
        guard fm.fileExists(atPath: legacy.path) else { return }
        try? fm.copyItem(at: legacy, to: url)
    }

    nonisolated static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    nonisolated static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func seed() {
        let chores = Board(name: "Chores", symbol: "house", columns: Board.personalColumns(), sortOrder: 0)
        live.boards = [chores]
        let todo = chores.columns[0].id
        live.cards = [
            Card(boardID: chores.id, columnID: todo, title: "Drag me to Doing", sortOrder: 0),
            Card(boardID: chores.id, columnID: todo, title: "Make a Linear board from the + button",
                 notes: "Connect Linear in Settings (⌘,) first.", sortOrder: 1),
        ]
        save()
    }

    // MARK: Persistence

    /// Saves soon: 300 ms after the last change, the data as it is then is encoded and written off the main thread.
    /// The snapshot is taken after the wait, not per call, so a burst of writes doesn't hold an old copy of the
    /// cards that makes every following write copy them all. Writes run one at a time, in order.
    func save() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let snapshot = self.storage
            let url = self.fileURL
            let previous = self.writeTask
            self.writeTask = Task.detached(priority: .utility) {
                await previous?.value
                if let raw = try? AppStore.encoder.encode(snapshot) {
                    try? raw.write(to: url, options: .atomic)
                }
            }
        }
    }

    /// Writes the data now, on this thread (at quit).
    func saveNow() {
        saveTask?.cancel()
        if let raw = try? AppStore.encoder.encode(live) {
            try? raw.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: Queries

    var boards: [Board] {
        boardListSignal.track()
        let list = storage.boards.sorted { $0.sortOrder < $1.sortOrder }
        for b in list { boardSignal(b.id).track() }
        return list
    }

    /// Every board's id, in order: tracks only membership and order, not any board's contents.
    var allBoardIDs: [UUID] {
        boardListSignal.track()
        return storage.boards.sorted { $0.sortOrder < $1.sortOrder }.map(\.id)
    }

    /// The open boards outside any section, in order, personal or linked, as ids: tracks only membership/order changes.
    func boardIDs(linked: Bool) -> [UUID] {
        boardListSignal.track()
        let sections = Set((storage.sections ?? []).map(\.id))
        return storage.boards.sorted { $0.sortOrder < $1.sortOrder }
            .filter { !$0.isCompleted && $0.isLinear == linked && !($0.sectionID.map(sections.contains) ?? false) }.map(\.id)
    }

    /// Completed boards from every section, the latest completed first.
    var completedBoardIDs: [UUID] {
        boardListSignal.track()
        return storage.boards.filter(\.isCompleted)
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }.map(\.id)
    }

    var hasLinearBoards: Bool {
        boardListSignal.track()
        return storage.boards.contains(where: \.isLinear)
    }

    /// The Linear projects boards mirror. A board's project is set when it's made, so this tracks only board membership.
    var linkedLinearProjectIDs: Set<String> {
        boardListSignal.track()
        return Set(storage.boards.compactMap { $0.linear?.projectID })
    }

    /// The user's sidebar sections, in order.
    var sections: [BoardSection] {
        boardListSignal.track()
        return (storage.sections ?? []).sorted { $0.sortOrder < $1.sortOrder }
    }

    /// The section's open boards; completed ones are in `completedBoardIDs`.
    func boardIDs(inSection id: UUID) -> [UUID] {
        boardListSignal.track()
        return storage.boards.sorted { $0.sortOrder < $1.sortOrder }.filter { !$0.isCompleted && $0.sectionID == id }.map(\.id)
    }

    @discardableResult
    func addSection(name: String) -> BoardSection {
        let section = BoardSection(name: name, sortOrder: Double((live.sections ?? []).count))
        live.sections = (live.sections ?? []) + [section]
        save()
        return section
    }

    func renameSection(_ id: UUID, to name: String) {
        guard let i = live.sections?.firstIndex(where: { $0.id == id }) else { return }
        live.sections?[i].name = name
        save()
    }

    /// Deletes the section; its boards go back under Boards / Linear.
    func deleteSection(_ id: UUID) {
        batch {
            live.sections?.removeAll { $0.id == id }
            for i in live.boards.indices where live.boards[i].sectionID == id { live.boards[i].sectionID = nil }
        }
        save()
    }

    /// Puts a board in `sectionID` (nil: under Boards / Linear) just before `before`, or last. Ordering is kept
    /// per visible group, so only that group's order changes.
    func moveBoard(_ boardID: UUID, toSection sectionID: UUID?, before: UUID? = nil) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), boardID != before else { return }
        batch {
            live.boards[i].sectionID = sectionID
            let moved = live.boards[i]
            let sections = Set((live.sections ?? []).map(\.id))
            func group(_ b: Board) -> Bool {
                if let sectionID { return b.sectionID == sectionID }
                return b.isLinear == moved.isLinear && !(b.sectionID.map(sections.contains) ?? false)
            }
            var ids = live.boards.sorted { $0.sortOrder < $1.sortOrder }.filter { group($0) && $0.id != boardID }.map(\.id)
            let at = before.flatMap { ids.firstIndex(of: $0) } ?? ids.count
            ids.insert(boardID, at: at)
            for (n, id) in ids.enumerated() {
                if let j = live.boards.firstIndex(where: { $0.id == id }) { live.boards[j].sortOrder = Double(n) }
            }
        }
        save()
    }

    /// Moves a section just before `before`, or to the end.
    func moveSection(_ id: UUID, before: UUID?) {
        guard id != before, var all = live.sections?.sorted(by: { $0.sortOrder < $1.sortOrder }),
              let from = all.firstIndex(where: { $0.id == id }) else { return }
        let section = all.remove(at: from)
        all.insert(section, at: before.flatMap { b in all.firstIndex { $0.id == b } } ?? all.count)
        for n in all.indices { all[n].sortOrder = Double(n) }
        live.sections = all
        save()
    }

    /// Marks the board completed (keeping the first completion time) or reopens it.
    func setCompleted(_ completed: Bool, boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        live.boards[i].completedAt = completed ? (live.boards[i].completedAt ?? .now) : nil
        save()
    }

    func setSection(_ sectionID: UUID?, forBoard boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        live.boards[i].sectionID = sectionID
        save()
    }

    func board(_ id: UUID?) -> Board? {
        guard let id else { return nil }
        guard let b = storage.boards.first(where: { $0.id == id }) else { boardListSignal.track(); return nil }
        boardSignal(id).track()
        return b
    }

    func card(_ id: UUID?) -> Card? {
        guard let id else { return nil }
        guard let c = storage.cards.first(where: { $0.id == id }) else { cardSetSignal.track(); return nil }
        cardSignal(id).track()
        return c
    }

    /// The ids of a column's cards in order: tracks only the board's card layout, not the cards themselves.
    func cardIDs(in boardID: UUID, column columnID: UUID) -> [UUID] {
        layoutSignal(boardID).track()
        return storage.cards
            .filter { $0.boardID == boardID && $0.columnID == columnID && !$0.pendingArchive }
            .sorted { $0.sortOrder < $1.sortOrder }.map(\.id)
    }

    /// `cardIDs(in:column:)` with only `missionID`'s cards (nil: all). Still tracks only the layout: a card joining or
    /// leaving a mission counts as a layout change (see `publishChanges`).
    func cardIDs(in boardID: UUID, column columnID: UUID, mission missionID: UUID?) -> [UUID] {
        guard missionID != nil else { return cardIDs(in: boardID, column: columnID) }
        layoutSignal(boardID).track()
        let list = storage.cards.filter { $0.boardID == boardID && $0.columnID == columnID && !$0.pendingArchive }
        return Missions.filter(cards: list, missionID: missionID).sorted { $0.sortOrder < $1.sortOrder }.map(\.id)
    }

    func cards(in boardID: UUID, column columnID: UUID) -> [Card] {
        layoutSignal(boardID).track()
        let list = storage.cards
            .filter { $0.boardID == boardID && $0.columnID == columnID && !$0.pendingArchive }
            .sorted { $0.sortOrder < $1.sortOrder }
        for c in list { cardSignal(c.id).track() }
        return list
    }

    func cards(in boardID: UUID) -> [Card] {
        layoutSignal(boardID).track()
        let list = storage.cards.filter { $0.boardID == boardID && !$0.pendingArchive }
        for c in list { cardSignal(c.id).track() }
        return list
    }

    var cardsWithAgents: [Card] {
        access(keyPath: \.data)
        return live.cards.filter { $0.agent != nil && !$0.pendingArchive }
    }

    /// The first agent card (not pending archive) with the PR `url`. Scans in place: `cardsWithAgents` copies every
    /// agent card, which adds up when each of a few hundred fetched PRs looks up its card.
    func cardWithPR(_ url: String) -> Card? {
        access(keyPath: \.data)
        return storage.cards.first { c in
            !c.pendingArchive && c.agent?.pullRequests.contains { $0.url == url } == true
        }
    }

    var cardsNeedingInput: [Card] {
        cardsWithAgents.filter { $0.agent?.needsInput == true }
    }

    /// The card's agent finished and handed the work back (see `Board.awaitsUser(_:)`).
    func awaitsUser(_ card: Card) -> Bool {
        board(card.boardID)?.awaitsUser(card) ?? false
    }

    /// Hide (or bring back) a card's "Your turn" until its agent runs again or needs input.
    func setTurnDismissed(_ dismissed: Bool, cardID: UUID) {
        guard var a = card(cardID)?.agent else { return }
        a.turnDismissed = dismissed ? true : nil
        setAgent(a, for: cardID)
    }

    /// The card's agent failed (see `Board.hasFailedAgent(_:)`).
    func hasFailedAgent(_ card: Card) -> Bool {
        board(card.boardID)?.hasFailedAgent(card) ?? false
    }

    /// The card waits on the user: its agent failed or needs input, or it's the user's turn.
    func needsUser(_ card: Card) -> Bool {
        hasFailedAgent(card) || card.agent?.needsInput == true || awaitsUser(card)
    }

    /// The card's agent is done and has an open PR waiting on review or merge: not working, not needing input,
    /// not settled, and the card isn't in a Done/Canceled column.
    func isToReview(_ card: Card) -> Bool { isToReview(card, on: board(card.boardID)) }

    /// `isToReview` with the card's board already looked up.
    func isToReview(_ card: Card, on board: Board?) -> Bool {
        guard let a = card.agent, a.hasOpenPR, !a.isWorking, !a.needsInput, !a.isSettled,
              let board else { return false }
        return !board.isClosedColumn(card.columnID)
    }

    /// Cards the sidebar lists under Agents: running, held by T3 for background work (a PR watch, an awaited
    /// session…), waiting on the user, or done with an open PR to review.
    var agentCardsInFlight: [Card] {
        cardsWithAgents.filter { $0.agent?.isWorking == true || needsUser($0) || isToReview($0)
            || $0.agent?.hasUnreadFinish() == true }
    }

    /// What an in-flight agent is up to, in the order the sidebar groups them (most urgent first).
    enum AgentGroup: Int, CaseIterable, Identifiable {
        case failed, needsInput, yourTurn, toReview, running, background, recentlyFinished
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .failed: "Failed"
            case .needsInput: "Needs Input"
            case .yourTurn: "Your Turn"
            case .toReview: "To Review"
            case .running: "Running"
            case .background: "Waiting in Background"
            case .recentlyFinished: "Recently Finished"
            }
        }
    }

    func agentGroup(_ card: Card) -> AgentGroup? { agentGroup(card, on: board(card.boardID)) }

    /// `agentGroup` with the card's board already looked up.
    func agentGroup(_ card: Card, on board: Board?) -> AgentGroup? {
        guard let a = card.agent else { return nil }
        if board?.hasFailedAgent(card) ?? false { return .failed }
        if a.needsInput { return .needsInput }
        if board?.awaitsUser(card) ?? false { return .yourTurn }
        if isToReview(card, on: board) { return .toReview }
        if a.status.isActive { return .running }
        if a.isBackgroundWorking { return .background }
        if a.hasUnreadFinish() { return .recentlyFinished }
        return nil
    }

    /// Mark the agent's latest finish as seen (its sidebar row was clicked, or Mark as Read).
    func markFinishRead(cardID: UUID) {
        guard var agent = card(cardID)?.agent else { return }
        agent.finishAckedAt = .now
        setAgent(agent, for: cardID)
    }

    /// Mark every card in Recently Finished as seen ("Clear All" in the sidebar). Returns how many it cleared.
    @discardableResult
    func markAllFinishesRead() -> Int {
        let ids = cardsWithAgents.filter { agentGroup($0) == .recentlyFinished }.map(\.id)
        batch { for id in ids { markFinishRead(cardID: id) } }
        return ids.count
    }

    /// T3's latest finish and visit times for each agent card; saves only when something changed.
    /// One batch: every poll diffs the cards once, not twice per changed card.
    func applyT3Visits(_ visits: [String: T3Visits.Visit]) {
        let changed = batch { () -> Bool in
            var changed = false
            for i in live.cards.indices {
                guard var a = live.cards[i].agent, let v = visits[a.threadID] else { continue }
                if a.lastFinishedAt != v.finishedAt || a.lastVisitedAt != v.visitedAt {
                    a.lastFinishedAt = v.finishedAt
                    a.lastVisitedAt = v.visitedAt
                    live.cards[i].agent = a
                    changed = true
                }
            }
            return changed
        }
        if changed { save() }
    }

    /// `agentCardsInFlight` by group, empty groups left out.
    var agentCardsByGroup: [(group: AgentGroup, cards: [Card])] {
        let cards = agentCardsInFlight
        return AgentGroup.allCases.compactMap { g in
            let these = cards.filter { agentGroup($0) == g }
            return these.isEmpty ? nil : (g, these)
        }
    }

    /// Every card waiting on the user across boards: failed, needs input, then "your turn".
    var cardsNeedingUser: [Card] {
        let failed = cardsWithAgents.filter { hasFailedAgent($0) }
        let input = cardsNeedingInput.filter { !hasFailedAgent($0) }
        return failed + input + cardsWithAgents.filter { awaitsUser($0) }
    }

    // MARK: Boards

    @discardableResult
    func addBoard(_ board: Board) -> Board {
        var b = board
        b.sortOrder = (live.boards.map(\.sortOrder).max() ?? -1) + 1
        live.boards.append(b)
        selectedBoardID = b.id
        save()
        return b
    }

    /// The board built from the tickets due on `day`, if there is one.
    func dueTodayBoard(day: String) -> Board? {
        live.boards.first { $0.dueToday?.day == day }
    }

    /// Adds a board without selecting it (the daily board appears on its own, without taking the user's place).
    @discardableResult
    func addBoardQuietly(_ board: Board) -> Board {
        var b = board
        b.sortOrder = (live.boards.map(\.sortOrder).max() ?? -1) + 1
        live.boards.append(b)
        save()
        return b
    }

    /// Adds the issues that aren't on the board yet as cards in its To Do column, most urgent first, without
    /// selecting any. Returns the cards added.
    @discardableResult
    /// Tickets the user deleted from the board are skipped, unless `includeDismissed` (a resync the user chose),
    /// which also takes them off the deleted list.
    func addDueIssues(_ issues: [LinearIssueDetail], boardID: UUID, includeDismissed: Bool = false) -> [Card] {
        guard let board = board(boardID) else { return [] }
        let have = Set(live.cards.filter { $0.boardID == boardID }.compactMap { $0.linearIssue?.issueID })
        let dismissed = Set(board.dueToday?.dismissedIssueIDs ?? [])
        func rank(_ p: Int) -> Int { p == 0 ? 5 : p } // Linear: 1 urgent … 4 low, 0 none
        let fresh = issues.filter { !have.contains($0.id) && (includeDismissed || !dismissed.contains($0.id)) }
            .sorted { (rank($0.priority), $0.identifier) < (rank($1.priority), $1.identifier) }
        var added: [Card] = []
        batch {
            for issue in fresh {
                let order = (live.cards.filter { $0.boardID == boardID }.map(\.sortOrder).max() ?? -1) + 1
                guard let card = try? LinearImport.card(from: issue, board: board, columnID: DueToday.column(for: issue, in: board), sortOrder: order) else { continue }
                live.cards.append(card)
                added.append(card)
            }
        }
        if includeDismissed, !dismissed.isEmpty, let bi = live.boards.firstIndex(where: { $0.id == boardID }) {
            let back = Set(added.compactMap { $0.linearIssue?.issueID })
            let rest = (live.boards[bi].dueToday?.dismissedIssueIDs ?? []).filter { !back.contains($0) }
            live.boards[bi].dueToday?.dismissedIssueIDs = rest.isEmpty ? nil : rest
        }
        if !added.isEmpty { save() }
        return added
    }

    func updateBoard(_ board: Board) {
        guard let i = live.boards.firstIndex(where: { $0.id == board.id }) else { return }
        let oldIcon = live.boards[i].icon
        live.boards[i] = board
        removeIconFile(replaced: oldIcon, by: board.icon)
        save()
    }

    /// A name typed in a one-line field: pasted line breaks become spaces. Nil if nothing is left.
    private static func cleanName(_ raw: String) -> String? {
        let name = raw.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// Renames a board in Clawban only: a linked Linear project or team keeps its name. An empty name is ignored.
    func renameBoard(_ id: UUID, to name: String) {
        guard let name = Self.cleanName(name), let i = live.boards.firstIndex(where: { $0.id == id }),
              live.boards[i].name != name else { return }
        live.boards[i].name = name
        save()
    }

    /// Renames a column; its role (what agents and auto-move go by) stays. Not on a Linear board, whose columns are
    /// the team's workflow states: the next sync would undo it.
    func renameColumn(_ columnID: UUID, boardID: UUID, to name: String) {
        guard let name = Self.cleanName(name), let i = live.boards.firstIndex(where: { $0.id == boardID }),
              !live.boards[i].isLinear, let c = live.boards[i].columns.firstIndex(where: { $0.id == columnID }),
              live.boards[i].columns[c].name != name else { return }
        live.boards[i].columns[c].name = name
        save()
    }

    /// Changes a board's watched PRs; saves only when they changed.
    func updatePRWatches(boardID: UUID, _ change: (inout [PRWatch]) -> Void) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        var list = live.boards[i].watchedPRs ?? []
        change(&list)
        let new: [PRWatch]? = list.isEmpty ? nil : list
        guard new != live.boards[i].watchedPRs else { return }
        live.boards[i].watchedPRs = new
        save()
    }

    /// Change a board's missions. Saves only when something changed.
    func updateMissions(boardID: UUID, _ change: (inout [Mission]) -> Void) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        var list = live.boards[i].missions ?? []
        let before = list
        change(&list)
        guard list != before else { return }
        live.boards[i].missions = list.isEmpty ? nil : list
        save()
        // A mission mirrored to a Linear milestone changed what Linear shows (or whether it syncs yet): push soon.
        if live.boards[i].linear?.projectID != nil, list.contains(where: { m in
            guard m.syncToLinear else { return false }
            guard let old = before.first(where: { $0.id == m.id }) else { return true }
            return old.title != m.title || old.goal != m.goal || old.phase != m.phase
        }) {
            onLocalLinearChange?()
        }
        // A done or cancelled mission stops filtering the board.
        let open = Missions.filterable(list)
        updateMatePanel(for: boardID) { $0.dropFilter(unlessIn: open) }
    }

    /// Opt a mission in or out of mirroring to a Linear milestone (docs/missions.md, "Linear"). Turning it on clears
    /// the note on why it stopped and asks for a sync soon; turning it off leaves the milestone in Linear as it is.
    func setMissionLinearSync(boardID: UUID, missionID: UUID, on: Bool) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              let mi = live.boards[i].missions?.firstIndex(where: { $0.id == missionID }) else { return }
        var m = live.boards[i].missions![mi]
        guard m.syncToLinear != on || (on && m.linearNote != nil) else { return }
        m.syncToLinear = on
        if on { m.linearNote = nil }
        live.boards[i].missions![mi] = m
        save()
        if on, live.boards[i].linear?.projectID != nil { onLocalLinearChange?() }
    }

    /// Make `missionID` the board's live mission (nil: none).
    func setLiveMission(_ missionID: UUID?, boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), live.boards[i].liveMissionID != missionID else { return }
        live.boards[i].liveMissionID = missionID
        save()
    }

    /// Set or clear a board's icon. A replaced image file is deleted.
    func setIcon(_ icon: BoardIcon?, for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        let oldIcon = live.boards[i].icon
        live.boards[i].icon = icon
        removeIconFile(replaced: oldIcon, by: icon)
        save()
    }

    /// Write a validated image into the icons folder and make it the board's icon.
    func setIconImage(_ image: IconImage, for boardID: UUID) throws {
        guard board(boardID) != nil else { return }
        let name = try BoardIcons.write(image, boardID: boardID, to: iconsDirectory)
        setIcon(.image(fileName: name), for: boardID)
    }

    private func removeIconFile(replaced old: BoardIcon?, by new: BoardIcon?) {
        guard let name = old?.imageFileName, name != new?.imageFileName else { return }
        BoardIcons.remove(fileName: name, in: iconsDirectory)
    }

    /// Set the labels for agent PRs (empty clears them). A change clears the last labelling error.
    func setPRLabels(_ labels: [String], for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        let new = labels.isEmpty ? nil : labels
        guard live.boards[i].prLabels != new else { return }
        live.boards[i].prLabels = new
        live.boards[i].prLabelError = nil
        save()
    }

    /// Link a canvas to the board. One already linked keeps its place and takes a new title when one is given.
    /// Returns the canvas as stored.
    @discardableResult
    func linkCanvas(id: String, title: String?, to boardID: UUID) -> LinkedCanvas? {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return nil }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var list = live.boards[i].linkedCanvases
        if let j = list.firstIndex(where: { $0.id == id }) {
            if !name.isEmpty && list[j].title != name { list[j].title = name }
        } else {
            list.append(LinkedCanvas(id: id, title: name.isEmpty ? "Canvas" : name))
        }
        live.boards[i].canvases = list
        save()
        return list.first { $0.id == id }
    }

    func unlinkCanvas(id: String, from boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              live.boards[i].linkedCanvases.contains(where: { $0.id == id }) else { return }
        let list = live.boards[i].linkedCanvases.filter { $0.id != id }
        live.boards[i].canvases = list.isEmpty ? nil : list
        save()
    }

    // MARK: Board canvases (HTML the mate draws)

    static let canvasHTMLLimit = 2_000_000

    /// Create a canvas on the board (`id` nil), or replace one's HTML and bump its version. Returns it as stored.
    /// `summary` and `favorite` left nil keep what the canvas had; an empty summary clears it.
    @discardableResult
    func publishCanvas(boardID: UUID, id: String?, title: String?, html: String,
                       queries: [String: CanvasQuery]?, summary: String? = nil, favorite: Bool? = nil) throws -> MateCanvas {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { throw CanvasError.noBoard }
        guard html.utf8.count <= Self.canvasHTMLLimit else { throw CanvasError.tooLarge }
        var list = live.boards[i].boardCanvases
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var canvas: MateCanvas
        let existing = id.flatMap { id in list.firstIndex { $0.id == id } }
        if let id, existing == nil, !MateCanvas.isValidID(id) { throw CanvasError.badID }
        if let existing {
            canvas = list[existing]
            canvas.version += 1
            canvas.updatedAt = .now
            if !name.isEmpty { canvas.title = name }
            canvas.queries = queries?.isEmpty == true ? nil : queries
        } else {
            canvas = MateCanvas(id: id ?? MateCanvas.newID(), title: name.isEmpty ? "Canvas" : name,
                                 queries: queries?.isEmpty == true ? nil : queries)
        }
        if let summary { canvas.summary = MateCanvas.cleanSummary(summary) }
        if let favorite { canvas.favorite = favorite ? true : nil }
        try FileManager.default.createDirectory(at: canvasesDirectory, withIntermediateDirectories: true)
        try Data(html.utf8).write(to: canvasesDirectory.appendingPathComponent("\(canvas.id).html"), options: .atomic)
        if let existing { list[existing] = canvas } else { list.append(canvas) }
        live.boards[i].localCanvases = list
        save()
        return canvas
    }

    /// Mark a canvas as one of the board's main canvases, or not. Its version and update time stay.
    func setCanvasFavorite(_ favorite: Bool, id: String, boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              let c = live.boards[i].boardCanvases.firstIndex(where: { $0.id == id }),
              live.boards[i].boardCanvases[c].isFavorite != favorite else { return }
        var list = live.boards[i].boardCanvases
        list[c].favorite = favorite ? true : nil
        live.boards[i].localCanvases = list
        save()
    }

    func canvasHTML(id: String) -> String? {
        guard MateCanvas.isValidID(id) else { return nil }
        return try? String(contentsOf: canvasesDirectory.appendingPathComponent("\(id).html"), encoding: .utf8)
    }

    /// Makes `canvasID` the mission's canvas (nil unlinks it).
    func setMissionCanvas(_ canvasID: String?, missionID: UUID, boardID: UUID) {
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }), list[i].canvasID != canvasID else { return }
            list[i].canvasID = canvasID
            list[i].updatedAt = .now
        }
    }

    func deleteCanvas(id: String, from boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              live.boards[i].boardCanvases.contains(where: { $0.id == id }) else { return }
        let list = live.boards[i].boardCanvases.filter { $0.id != id }
        live.boards[i].localCanvases = list.isEmpty ? nil : list
        try? FileManager.default.removeItem(at: canvasesDirectory.appendingPathComponent("\(id).html"))
        save()
    }

    func setPRLabelError(_ error: String?, for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), live.boards[i].prLabelError != error else { return }
        live.boards[i].prLabelError = error
        save()
    }

    /// Set a card's PR labels: nil uses the board's, empty means none. Replaces any legacy extra labels.
    func setPRLabelOverride(_ labels: [String]?, cardID: UUID) {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else { return }
        let new = labels.map(PRLabelLogic.normalize)
        guard live.cards[i].prLabelOverride != new || live.cards[i].prLabels != nil else { return }
        writeCard(at: i) { $0.prLabelOverride = new; $0.prLabels = nil }
        save()
    }

    /// Remember that a card's PR got its labels.
    func markPRLabelled(_ url: String, cardID: UUID) {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else { return }
        var list = live.cards[i].labelledPRs ?? []
        guard !list.contains(url) else { return }
        list.append(url)
        writeCard(at: i) { $0.labelledPRs = list }
        save()
    }

    func setMate(_ mate: MateLink?, for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        live.boards[i].mate = Self.keepingVersion(mate, of: live.boards[i].mate)
        save()
    }

    func setMinion(_ minion: MateLink?, for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        live.boards[i].minion = Self.keepingVersion(minion, of: live.boards[i].minion)
        save()
    }

    /// A link rebuilt for the same thread (e.g. its T3 link refreshed) keeps the instructions version it had, so the
    /// thread isn't sent `MateUpdates` again.
    static func keepingVersion(_ new: MateLink?, of old: MateLink?) -> MateLink? {
        guard var new, let old, new.threadID == old.threadID, new.instructionsVersion == nil else { return new }
        new.instructionsVersion = old.instructionsVersion
        return new
    }

    /// Records that the board's mate or minion `threadID` has been told about instructions up to `version`.
    /// Does nothing when the thread is no longer the board's mate or minion.
    func setInstructionsVersion(_ version: Int, threadID: String, boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        var changed = false
        if live.boards[i].mate?.threadID == threadID { live.boards[i].mate?.instructionsVersion = version; changed = true }
        if live.boards[i].minion?.threadID == threadID { live.boards[i].minion?.instructionsVersion = version; changed = true }
        if changed { save() }
    }

    // MARK: Inbox

    /// Resolved inbox items a board keeps; older ones are dropped.
    static let resolvedInboxLimit = 50

    /// Adds an item to the board's inbox.
    func addInboxItem(_ item: InboxItem, to boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        live.boards[i].inbox = (live.boards[i].inbox ?? []) + [item]
        save()
    }

    /// The inbox item with this id, and its board.
    func inboxItem(_ itemID: String) -> (board: Board, item: InboxItem)? {
        let id = itemID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for b in storage.boards {
            if let item = b.inbox?.first(where: { $0.id == id }) { return (b, item) }
        }
        return nil
    }

    /// Resolves an open item with what happened (the answer, or "Dismissed"), keeping at most
    /// `resolvedInboxLimit` resolved items on the board (the oldest go). Does nothing for a resolved or missing item.
    func resolveInboxItem(_ itemID: String, boardID: UUID, resolution: String, at date: Date = .now) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              var items = live.boards[i].inbox,
              let j = items.firstIndex(where: { $0.id == itemID && $0.isOpen }) else { return }
        items[j].resolvedAt = date
        items[j].resolution = resolution
        let resolved = items.filter { !$0.isOpen }
        if resolved.count > Self.resolvedInboxLimit {
            let dropped = Set(resolved.sorted { ($0.resolvedAt ?? .distantPast) < ($1.resolvedAt ?? .distantPast) }
                .prefix(resolved.count - Self.resolvedInboxLimit).map(\.id))
            items.removeAll { dropped.contains($0.id) }
        }
        live.boards[i].inbox = items
        save()
    }

    /// Moves an open item to (or back from) "with the mate": still open, but out of the user's count and notifications.
    func holdInboxItem(_ itemID: String, boardID: UUID, held: Bool = true, at date: Date = .now) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }),
              var items = live.boards[i].inbox,
              let j = items.firstIndex(where: { $0.id == itemID && $0.isOpen }),
              (items[j].discussedAt != nil) != held else { return }
        items[j].discussedAt = held ? date : nil
        live.boards[i].inbox = items
        save()
    }

    /// Records that these items went out in a digest to the mate.
    func markInboxDigested(_ itemIDs: Set<String>, boardID: UUID, at date: Date = .now) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), var items = live.boards[i].inbox else { return }
        var changed = false
        for j in items.indices where itemIDs.contains(items[j].id) && items[j].digestedAt == nil {
            items[j].digestedAt = date
            changed = true
        }
        guard changed else { return }
        live.boards[i].inbox = items
        save()
    }

    func markInboxNotified(_ itemIDs: Set<String>, boardID: UUID, at date: Date = .now) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), var items = live.boards[i].inbox else { return }
        var changed = false
        for j in items.indices where itemIDs.contains(items[j].id) && items[j].notifiedAt == nil {
            items[j].notifiedAt = date
            changed = true
        }
        guard changed else { return }
        live.boards[i].inbox = items
        save()
    }

    func deleteBoard(_ id: UUID) {
        if let name = board(id)?.icon?.imageFileName { BoardIcons.remove(fileName: name, in: iconsDirectory) }
        batch {
            live.boards.removeAll { $0.id == id }
            live.cards.removeAll { $0.boardID == id }
        }
        if selectedBoardID == id { selectedBoardID = boards.first?.id }
        if matePanels[id] != nil {
            matePanels[id] = nil
            if let panelDefaults { MatePanelStates.save(matePanels, to: panelDefaults) }
        }
        save()
    }

    func moveBoards(from source: IndexSet, to destination: Int) {
        var ordered = boards
        ordered.move(fromOffsets: source, toOffset: destination)
        batch {
            for (i, b) in ordered.enumerated() {
                if let j = live.boards.firstIndex(where: { $0.id == b.id }) { live.boards[j].sortOrder = Double(i) }
            }
        }
        save()
    }

    // MARK: Columns (order is local; never marks cards dirty or pushes to Linear)

    /// Move a column `offset` places among the shown columns: past `visible` ones if given, else past
    /// columns that aren't hidden. Other columns keep their places. Returns false if it can't move.
    @discardableResult
    func moveColumn(boardID: UUID, columnID: UUID, by offset: Int, among visible: Set<UUID>? = nil) -> Bool {
        guard canMoveColumn(boardID: boardID, columnID: columnID, by: offset, among: visible),
              let columns = board(boardID)?.columns,
              let from = Self.shownColumnIDs(columns, among: visible).firstIndex(of: columnID) else { return false }
        return moveColumn(boardID: boardID, columnID: columnID, toShownIndex: from + offset, among: visible)
    }

    /// Put a column at `index` among the shown columns (see `ColumnOrder.moveOffsets`).
    @discardableResult
    func moveColumn(boardID: UUID, columnID: UUID, toShownIndex index: Int, among visible: Set<UUID>? = nil) -> Bool {
        guard let columns = board(boardID)?.columns,
              let move = ColumnOrder.moveOffsets(all: columns.map(\.id), shown: Self.shownColumnIDs(columns, among: visible),
                                                 moving: columnID, to: index) else { return false }
        moveColumns(boardID: boardID, from: [move.from], to: move.to)
        return true
    }

    /// Whether `moveColumn` with this offset would move the column.
    func canMoveColumn(boardID: UUID, columnID: UUID, by offset: Int, among visible: Set<UUID>? = nil) -> Bool {
        guard let columns = board(boardID)?.columns else { return false }
        let shown = Self.shownColumnIDs(columns, among: visible)
        guard offset != 0, let from = shown.firstIndex(of: columnID) else { return false }
        return shown.indices.contains(from + offset)
    }

    private static func shownColumnIDs(_ columns: [BoardColumn], among visible: Set<UUID>?) -> [UUID] {
        columns.filter { visible?.contains($0.id) ?? !$0.hidden }.map(\.id)
    }

    /// Reorder a board's columns by index into `Board.columns` (hidden ones included).
    func moveColumns(boardID: UUID, from source: IndexSet, to destination: Int) {
        guard let bi = live.boards.firstIndex(where: { $0.id == boardID }) else { return }
        var columns = live.boards[bi].columns
        columns.move(fromOffsets: source, toOffset: destination)
        guard columns != live.boards[bi].columns else { return }
        live.boards[bi].columns = columns
        save()
    }

    // MARK: Cards

    /// Add a card. On a Linear board it becomes an issue on the next sync, unless `localOnly` (then it never syncs;
    /// `localOnly` is ignored on personal boards, where nothing syncs anyway).
    @discardableResult
    func addCard(title: String, boardID: UUID, columnID: UUID, notes: String = "", priority: Priority = .none,
                 localOnly: Bool = false) -> Card? {
        guard let board = board(boardID) else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let maxOrder = cards(in: boardID, column: columnID).map(\.sortOrder).max() ?? -1
        var card = Card(boardID: boardID, columnID: columnID, title: trimmed, notes: notes,
                        priority: priority, sortOrder: maxOrder + 1)
        if board.isLinear && localOnly { card.localOnly = true }
        card.dirty = Self.syncs(card, board)
        live.cards.append(card)
        touched(board, syncing: card.dirty)
        return card
    }

    /// The card is kept in step with Linear: it's on a Linear board and not local-only.
    nonisolated static func syncs(_ card: Card, _ board: Board?) -> Bool {
        board?.isLinear == true && !card.isLocalOnly
    }

    /// "Create Linear Ticket": turn a local-only card on a Linear board into a synced one (one way). The next sync
    /// creates its issue. Returns false if the card isn't local-only on a Linear board.
    @discardableResult
    func createLinearTicket(for cardID: UUID) -> Bool {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }), live.cards[i].isLocalOnly,
              live.cards[i].linear == nil, !live.cards[i].pendingArchive,
              let b = board(live.cards[i].boardID), b.isLinear else { return false }
        live.cards[i].localOnly = nil
        live.cards[i].dirty = true
        live.cards[i].updatedAt = .now
        touched(b)
        return true
    }

    /// "Link Linear Ticket…": attach an existing Linear issue to a card that has none (`Card.canLinkLinearIssue`).
    /// Nothing is pushed to Linear in any case.
    ///
    /// - On a Linear board (typically a local-only card from a session started with "Create Linear ticket" off):
    ///   the card syncs with the issue from then on. See `LinearImport.linked` for what it takes from the issue; it's
    ///   left not dirty. Refuses, rather than merging, when another card on any board already syncs the issue (sync
    ///   matches cards by issue across boards).
    /// - On a personal board, with `moveTo` nil: the issue is attached as a reference, like an imported copy
    ///   (`LinearImport.referenced`); nothing syncs. Refuses only when another card on the same board already
    ///   refers to the issue; copies on other boards don't block.
    /// - With `moveTo` a Linear board (from a personal board): the card moves there (keeping its agent, see `moved`)
    ///   and links as on a Linear board. A personal copy of the issue elsewhere doesn't block; a synced one does.
    func linkLinearIssue(cardID: UUID, issue: LinearIssueDetail, useTicketTitle: Bool, moveTo targetID: UUID? = nil) throws {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }), !live.cards[i].pendingArchive else {
            throw LinearError(message: "That card no longer exists.")
        }
        guard let current = board(live.cards[i].boardID) else { throw LinearError(message: "That board no longer exists.") }
        var board = current
        if let targetID, targetID != current.id {
            guard let target = self.board(targetID) else { throw LinearError(message: "That board no longer exists.") }
            guard target.isLinear else {
                throw LinearError(message: "\"\(target.name)\" isn't a Linear board, so the card can't sync there.")
            }
            board = target
        }
        if live.cards.contains(where: { $0.id != cardID && $0.pendingArchive && $0.linear?.issueID == issue.id }) {
            throw LinearError(message: "\(issue.identifier) was just deleted here and is still being archived in Linear. "
                              + "Try again after the next sync.")
        }
        guard board.isLinear else {
            let referenced = try LinearImport.referenced(live.cards[i], to: issue, useTicketTitle: useTicketTitle)
            if let other = live.cards.first(where: { $0.id != cardID && $0.boardID == board.id && !$0.pendingArchive
                                                     && $0.linearIssue?.issueID == issue.id }) {
                throw LinearError(message: "\(issue.identifier) is already on this board (card \"\(other.title)\").")
            }
            live.cards[i] = referenced
            save()
            return
        }
        let moving = board.id == current.id ? live.cards[i]
            : try Self.moved(live.cards[i], from: current, to: board, cards: live.cards)
        let linked = try LinearImport.linked(moving, to: issue, board: board, useTicketTitle: useTicketTitle) {
            column in Self.topSortOrder(live.cards, boardID: board.id, columnID: column, excluding: cardID)
        }
        if let other = live.cards.first(where: { $0.id != cardID && $0.linear?.issueID == issue.id }) {
            if other.boardID == board.id {
                let here = board.id == current.id ? "this board" : "\"\(board.name)\""
                throw LinearError(message: "\(issue.identifier) is already on \(here) (card \"\(other.title)\").")
            }
            let name = self.board(other.boardID)?.name ?? "another board"
            throw LinearError(message: "\(issue.identifier) already syncs on \"\(name)\" (card \"\(other.title)\").")
        }
        live.cards[i] = linked
        save()
    }

    /// The Linear board that would sync `issue`: one of its team, and of its project when the board is limited to
    /// one. A board limited to the issue's project wins over a team-wide one; otherwise the first in `boards` order.
    nonisolated static func syncingBoard(for issue: LinearIssueDetail, in boards: [Board]) -> Board? {
        let matching = boards.filter { b in b.linear.map { LinearImport.scopeProblem(issue, $0) == nil } ?? false }
        return matching.first { $0.linear?.projectID != nil } ?? matching.first
    }

    func syncingBoard(for issue: LinearIssueDetail) -> Board? { Self.syncingBoard(for: issue, in: boards) }

    /// A card (other than `except`) that syncs with the Linear issue `issueID`.
    func cardSyncing(issueID: String, except: UUID? = nil) -> Card? {
        live.cards.first { $0.id != except && $0.linear?.issueID == issueID }
    }

    /// `card` moved from board `from` to board `to`, into the column with the same role (else To Do, else the first
    /// shown), at its top. Everything else stays: agent, notes, labels, PR labels, auto-move and so on. Its agent
    /// keeps working in the T3 project it was started in: a card that used the old board's project gets that
    /// project as its own. On a Linear board it arrives local-only and not dirty, so the move alone never creates an
    /// issue (linking clears that). Refuses a card that syncs with an issue (sync owns it) or is being deleted.
    nonisolated static func moved(_ card: Card, from: Board, to: Board, cards: [Card]) throws -> Card {
        guard card.boardID == from.id, from.id != to.id else { return card }
        if card.pendingArchive { throw LinearError(message: "That card is being deleted.") }
        if let l = card.linear {
            throw LinearError(message: "This card syncs with \(l.identifier) on \"\(from.name)\", so it can't move to another board.")
        }
        let role = from.columns.first { $0.id == card.columnID }?.role
        let shown = to.columns.filter { !$0.hidden }
        guard let column = (role.flatMap { r in shown.first { $0.role == r } } ?? to.column(for: .todo)
                            ?? shown.first ?? to.columns.first)?.id else {
            throw LinearError(message: "Board \"\(to.name)\" has no columns yet.")
        }
        var c = card
        if c.agent?.effectiveRuntime == .rex {
            if c.rex == nil, let old = from.rex, old.repoPath != to.rex?.repoPath { c.rex = old }
        } else if c.t3 == nil, c.agent != nil, let old = from.t3, old.projectID != to.t3?.projectID {
            c.t3 = old
        }
        c.sortOrder = topSortOrder(cards, boardID: to.id, columnID: column, excluding: card.id)
        c.boardID = to.id
        c.columnID = column
        // Missions belong to a board: the card leaves the old board's mission.
        c.missionID = nil
        c.localOnly = to.isLinear ? true : nil
        c.dirty = false
        c.updatedAt = .now
        return c
    }

    /// "Move to Board": `card` moved from board `from` to board `to` (placement and what stays as in `moved`), and its
    /// Linear side follows:
    /// - To a Linear board, a card with an issue (synced, or only referenced) takes the issue along: it becomes a
    ///   synced card and the next push moves the issue to the board's team and project (`Card.rehome`). A card without
    ///   one gets a new ticket there: the next push creates it, in the board's team and project.
    /// - To a personal board, a synced card keeps its issue as a reference (`importedFrom`) and stops syncing; the
    ///   issue itself stays where it is in Linear.
    /// Refuses a card whose issue another card already syncs, and a card that is being deleted.
    nonisolated static func movedToBoard(_ card: Card, from: Board, to: Board, cards: [Card]) throws -> Card {
        guard card.boardID == from.id, from.id != to.id else { return card }
        let issue = card.linear ?? card.importedFrom
        if let issue, to.isLinear,
           let other = cards.first(where: { $0.id != card.id && $0.linear?.issueID == issue.issueID }) {
            throw LinearError(message: "\(issue.identifier) already syncs on another board (card \"\(other.title)\").")
        }
        var base = card
        base.linear = nil
        var c = try moved(base, from: from, to: to, cards: cards)
        c.parentCardID = nil
        guard to.isLinear else {
            c.importedFrom = issue
            c.rehome = nil
            return c
        }
        c.localOnly = nil
        c.dirty = true
        guard let issue else { return c }
        c.linear = issue
        // The old board's milestone isn't this board's: forget it (the next pull reads what Linear says).
        c.linear?.milestoneID = nil
        c.importedFrom = nil
        // The issue changes team when the boards' teams differ; then the old project can't stay unless the new board has one.
        let teamChanges = from.linear.map { $0.teamID != to.linear?.teamID } ?? false
        c.rehome = CardRehome(fromBoardID: card.rehome?.fromBoardID ?? from.id,
                              fromColumnID: card.rehome?.fromColumnID ?? card.columnID,
                              clearProject: teamChanges && to.linear?.projectID == nil)
        return c
    }

    /// Moves a card to another board (see `movedToBoard`). Throws a user-facing message when it can't.
    func moveCard(_ cardID: UUID, toBoard targetID: UUID) throws {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else {
            throw LinearError(message: "That card no longer exists.")
        }
        guard let from = board(live.cards[i].boardID), let to = board(targetID) else {
            throw LinearError(message: "That board no longer exists.")
        }
        guard from.id != to.id else { return }
        live.cards[i] = try Self.movedToBoard(live.cards[i], from: from, to: to, cards: live.cards)
        touched(to, syncing: live.cards[i].dirty)
    }

    /// Remember the New T3 Session / Import T3 Session "Create Linear ticket" choice for a Linear board.
    func setCreateTicketForSessions(_ on: Bool, for boardID: UUID) {
        guard let i = live.boards.firstIndex(where: { $0.id == boardID }), live.boards[i].isLinear,
              live.boards[i].createsTicketsForSessions != on else { return }
        live.boards[i].createTicketForSessions = on ? nil : false
        save()
    }

    /// Replace a card with an edited copy (from the detail view).
    func updateCard(_ card: Card) {
        guard let i = live.cards.firstIndex(where: { $0.id == card.id }) else { return }
        let old = live.cards[i]
        var c = card
        // Only addCard and createLinearTicket set this: a stale copy must not make a synced card local again.
        c.localOnly = old.localOnly
        let contentChanged = old.title != c.title || old.notes != c.notes || old.priority != c.priority
            || old.dueDate != c.dueDate || old.columnID != c.columnID
        if old.columnID != c.columnID {
            c.sortOrder = Self.topSortOrder(live.cards, boardID: c.boardID, columnID: c.columnID, excluding: c.id)
        }
        if contentChanged {
            c.updatedAt = .now
            if Self.syncs(c, board(c.boardID)) { c.dirty = true }
        }
        writeCard(at: i) { $0 = c }
        if contentChanged, let b = board(c.boardID) { touched(b, syncing: c.dirty) } else { save() }
    }

    /// Sets a card's title from a one-line field: pasted line breaks become spaces, and an empty title is ignored.
    func renameCard(_ id: UUID, to title: String) {
        guard let title = Self.cleanName(title), var c = card(id), c.title != title else { return }
        c.title = title
        updateCard(c)
    }

    /// Move a card to a column. A card entering a different column goes to its top (the latest arrival first),
    /// unless `dropped`: a drag and drop places it before `beforeCardID` (or at the end), where the user dropped it.
    /// Within the same column it's always placed before `beforeCardID` (or at the end).
    /// `byUser`: the user moved it by hand (drag and drop, "Move to", the card panel's status). Taking a card with
    /// an agent out of Done/Canceled that way turns its auto-move off, so the agent doesn't pull it back to Done.
    /// Auto-moves, Linear pulls and MCP moves leave that alone.
    func moveCard(_ cardID: UUID, toColumn columnID: UUID, before beforeCardID: UUID? = nil,
                  byUser: Bool = false, dropped: Bool = false, by: String? = nil) {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else { return }
        let boardID = live.cards[i].boardID
        let fromColumn = live.cards[i].columnID
        let cardBoard = self.board(boardID)
        // Only this card and, when it's placed among them, its new column's cards change: published as such
        // (`writeCards`), not by diffing every card.
        let placing = fromColumn == columnID || dropped
        var indices: Set<Int> = [i]
        if placing {
            for (j, c) in storage.cards.enumerated()
            where c.boardID == boardID && c.columnID == columnID && !c.pendingArchive { indices.insert(j) }
        }
        var syncs = false
        writeCards(at: indices) { cards in
            if !placing {
                cards[i].sortOrder = Self.topSortOrder(cards, boardID: boardID, columnID: columnID, excluding: cardID)
            } else {
                var siblings = indices.filter { $0 != i }.sorted().map { cards[$0] }.sorted { $0.sortOrder < $1.sortOrder }
                let insertAt = beforeCardID.flatMap { id in siblings.firstIndex { $0.id == id } } ?? siblings.count
                siblings.insert(cards[i], at: insertAt)
                for (n, s) in siblings.enumerated() {
                    if let j = indices.first(where: { cards[$0].id == s.id }) { cards[j].sortOrder = Double(n) }
                }
            }
            guard fromColumn != columnID else { return }
            cards[i].columnID = columnID
            cards[i].updatedAt = .now
            if let b = cardBoard {
                Self.noteMove(&cards[i], from: fromColumn, board: b, by: by ?? (byUser ? "you" : "Clawban"))
            }
            // The move is pushed to Linear, so Linear will agree with the card again.
            cards[i].linear?.pinnedStateID = nil
            if byUser, let b = cardBoard { Self.stopAutoMoveIfReopened(&cards[i], from: fromColumn, board: b) }
            syncs = Self.syncs(cards[i], cardBoard)
            if syncs { cards[i].dirty = true }
        }
        guard fromColumn != columnID else { save(); return }
        if let b = cardBoard { touched(b, syncing: syncs) }
        if !syncs, let b = cardBoard, !b.isLinear, live.cards[i].linear == nil, let ref = live.cards[i].importedFrom,
           let column = b.columns.first(where: { $0.id == columnID }) {
            onReferencedIssueMoved?(ref, column.role, column.name)
        }
    }

    /// A sortOrder that puts a card at the top of `columnID` (cards sort ascending).
    nonisolated static func topSortOrder(_ cards: [Card], boardID: UUID, columnID: UUID, excluding: UUID? = nil) -> Double {
        let orders = cards.lazy.filter { $0.boardID == boardID && $0.columnID == columnID && $0.id != excluding }.map(\.sortOrder)
        return (orders.min() ?? 1) - 1
    }

    /// The user took a card with an agent out of Done/Canceled into an open column: stop auto-moving it.
    nonisolated static func stopAutoMoveIfReopened(_ card: inout Card, from oldColumn: UUID, board: Board) {
        guard card.agent != nil, card.movesWithAgent, board.isClosedColumn(oldColumn),
              !board.isClosedColumn(card.columnID) else { return }
        card.autoMove = false
        card.autoMoveOffByMove = true
    }

    /// A card reopened out of Done (its thread was unsettled): auto-move turns off, so only the user puts it back in Done.
    func stopAutoMoveAfterReopen(cardID: UUID) {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else { return }
        writeCard(at: i) { $0.autoMove = false; $0.autoMoveOffByMove = true }
        save()
    }

    /// The card's "Auto-move with agent" toggle. On follows the board again.
    func setAutoMove(_ on: Bool, cardID: UUID) {
        guard let i = live.cards.firstIndex(where: { $0.id == cardID }) else { return }
        live.cards[i].autoMove = on ? nil : false
        live.cards[i].autoMoveOffByMove = nil
        // Turned back on: follow Linear again, catching up with a status change made while pinned.
        if on, let stateID = live.cards[i].linear?.pinnedStateID {
            live.cards[i].linear?.pinnedStateID = nil
            let card = live.cards[i]
            if let col = board(card.boardID)?.columns.first(where: { $0.linearStateID == stateID }), col.id != card.columnID {
                save()
                moveCard(cardID, toColumn: col.id, by: "turning auto-move back on (follows Linear)")
                return
            }
        }
        save()
    }

    /// The column Linear has a pinned card in, when that differs from where the card sits.
    func pinnedLinearColumn(_ card: Card) -> BoardColumn? { Self.pinnedLinearColumn(card, board(card.boardID)) }

    nonisolated static func pinnedLinearColumn(_ card: Card, _ board: Board?) -> BoardColumn? {
        guard card.autoMove == false, let stateID = card.linear?.pinnedStateID,
              let col = board?.columns.first(where: { $0.linearStateID == stateID }),
              col.id != card.columnID else { return nil }
        return col
    }

    func moveCard(_ cardID: UUID, toRole role: ColumnRole, by: String? = nil) {
        guard let c = card(cardID), let b = board(c.boardID), let col = b.column(for: role),
              col.id != c.columnID else { return }
        moveCard(cardID, toColumn: col.id, by: by)
    }

    /// Record `card`'s move from `oldColumn` to its current column, on the card and in moves.log.
    nonisolated static func noteMove(_ card: inout Card, from oldColumn: UUID, board: Board, by: String) {
        guard oldColumn != card.columnID else { return }
        func name(_ id: UUID) -> String { board.columns.first { $0.id == id }?.name ?? "?" }
        let move = CardMove(from: name(oldColumn), to: name(card.columnID), by: by)
        card.lastMove = move
        let label = card.linear?.identifier ?? "“\(card.title.prefix(60))”"
        LinearSync.log("\(board.name): \(label) \(move.from) → \(move.to) by \(by)", file: "moves.log")
    }

    func deleteCard(_ id: UUID) {
        guard let i = live.cards.firstIndex(where: { $0.id == id }) else { return }
        // A ticket the user removes from a Due Today board stays off it when new tickets are topped up.
        if let issueID = live.cards[i].linearIssue?.issueID,
           let bi = live.boards.firstIndex(where: { $0.id == live.cards[i].boardID }), live.boards[bi].dueToday != nil {
            var ids = live.boards[bi].dueToday?.dismissedIssueIDs ?? []
            if !ids.contains(issueID) { ids.append(issueID); live.boards[bi].dueToday?.dismissedIssueIDs = ids }
        }
        if live.cards[i].linear != nil && !live.cards[i].isLocalOnly {
            // Keep a tombstone until the sync engine archives the issue in Linear.
            live.cards[i].pendingArchive = true
            onLocalLinearChange?()
        } else {
            live.cards.remove(at: i)
        }
        if selectedCardID == id { selectedCardID = nil }
        save()
    }

    /// Add a fetched Linear issue as a card on `boardID` (in `columnID`, else To Do; on a Linear board, the issue
    /// state's column) and select it. If the issue is already on the board, selects that card instead.
    /// Not marked dirty: the card matches Linear as fetched.
    @discardableResult
    func importLinearIssue(_ issue: LinearIssueDetail, boardID: UUID, columnID: UUID? = nil) throws -> LinearImport.Outcome {
        guard let board = board(boardID) else { throw LinearError(message: "That board no longer exists.") }
        if let existing = live.cards.first(where: { $0.boardID == boardID && !$0.pendingArchive
                                                    && $0.linearIssue?.issueID == issue.id }) {
            selectedCardID = existing.id
            return .existing(existing)
        }
        if live.cards.contains(where: { $0.pendingArchive && $0.linear?.issueID == issue.id }) {
            throw LinearError(message: "\(issue.identifier) was just deleted here and is still being archived in Linear. "
                              + "Try again after the next sync.")
        }
        if board.isLinear, let other = live.cards.first(where: { $0.linear?.issueID == issue.id }) {
            // Sync matches synced cards by issue across boards, so a second synced copy would fight the first.
            let name = self.board(other.boardID)?.name ?? "another board"
            throw LinearError(message: "\(issue.identifier) already syncs on \"\(name)\". Import it onto a personal board instead.")
        }
        let target = columnID ?? board.column(for: .todo)?.id
        let order = target.map { cards(in: boardID, column: $0).map(\.sortOrder).max() ?? -1 } ?? -1
        var card = try LinearImport.card(from: issue, board: board, columnID: columnID, sortOrder: order + 1)
        if card.columnID != target {
            // Landed in another column (the issue state's): put it at the end of that one.
            card.sortOrder = (cards(in: boardID, column: card.columnID).map(\.sortOrder).max() ?? -1) + 1
        }
        live.cards.append(card)
        selectedCardID = card.id
        save()
        return .added(card)
    }

    // MARK: Agent projects

    /// The T3 project a card's agent runs in: the card's own, else the board's.
    nonisolated static func effectiveT3(_ card: Card, _ board: Board?) -> T3Link? { card.t3 ?? board?.t3 }

    func t3(for card: Card) -> T3Link? { Self.effectiveT3(card, board(card.boardID)) }

    /// The Rex workspace a card's agent runs in: the card's own, else the board's.
    nonisolated static func effectiveRex(_ card: Card, _ board: Board?) -> RexWorkspaceLink? { card.rex ?? board?.rex }

    func rex(for card: Card) -> RexWorkspaceLink? { Self.effectiveRex(card, board(card.boardID)) }

    /// The git/workspace root for a card across both T3 and Rex runtimes.
    nonisolated static func effectiveWorkspaceRoot(_ card: Card, _ board: Board?) -> String? {
        let runtime = card.agent?.effectiveRuntime ?? card.effectiveRuntime ?? board?.effectiveRuntime ?? .t3
        switch runtime {
        case .rex:
            return effectiveRex(card, board)?.repoPath ?? effectiveT3(card, board)?.workspaceRoot
        case .t3:
            return effectiveT3(card, board)?.workspaceRoot ?? effectiveRex(card, board)?.repoPath
        }
    }

    func effectiveWorkspaceRoot(for card: Card) -> String? { Self.effectiveWorkspaceRoot(card, board(card.boardID)) }

    /// Whether auto-move with agent progress is enabled for this card's active workspace (T3 or Rex).
    nonisolated static func effectiveAutoMoveCards(_ card: Card, _ board: Board?) -> Bool {
        let runtime = card.agent?.effectiveRuntime ?? card.effectiveRuntime ?? board?.effectiveRuntime ?? .t3
        switch runtime {
        case .rex: return effectiveRex(card, board)?.autoMoveCards ?? false
        case .t3: return effectiveT3(card, board)?.autoMoveCards ?? false
        }
    }

    func effectiveAutoMoveCards(for card: Card) -> Bool { Self.effectiveAutoMoveCards(card, board(card.boardID)) }

    /// Whether clean finish without a PR moves the card to In Review (T3 or Rex).
    nonisolated static func effectiveMovesToReviewOnFinish(_ card: Card, _ board: Board?) -> Bool {
        let runtime = card.agent?.effectiveRuntime ?? card.effectiveRuntime ?? board?.effectiveRuntime ?? .t3
        switch runtime {
        case .rex:
            return effectiveRex(card, board)?.movesToReviewOnFinish == true
                || board?.rex?.movesToReviewOnFinish == true
        case .t3:
            return effectiveT3(card, board)?.movesToReviewOnFinish == true
                || board?.t3?.movesToReviewOnFinish == true
        }
    }

    func effectiveMovesToReviewOnFinish(for card: Card) -> Bool {
        Self.effectiveMovesToReviewOnFinish(card, board(card.boardID))
    }

    /// A quick task's card title: the prompt's first non-empty line, cut to `limit` characters.
    nonisolated static func quickTaskTitle(_ prompt: String, limit: Int = 80) -> String {
        let lines = prompt.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // A pasted block opens with a bare ``` fence: that would show as three dots, so title from the first real line.
        let line = lines.first { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) } ?? lines.first ?? ""
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The project a new quick task defaults to: the board's last one, else the board's, else the first.
    nonisolated static func quickTaskProjectID(board: Board, projects: [T3Project]) -> String? {
        let ids = Set(projects.map(\.id))
        return [board.lastTaskProjectID, board.t3?.projectID].compactMap { $0 }.first(where: ids.contains)
            ?? projects.first?.id
    }

    /// Add a one-off agent card for `prompt` to `columnID`, else the board's In Progress column (else its first
    /// To Do column). Its title follows the thread's title in T3.
    /// Doesn't start the agent. Remembers the project as the board's last quick-task project.
    /// On a Linear board the card becomes an issue unless `createLinearIssue` is false (nil: the board's
    /// remembered choice, see `Board.createsTicketsForSessions`); without one it's local-only.
    @discardableResult
    func addQuickTask(prompt: String, boardID: UUID, t3: T3Link, handsOff: Bool, columnID: UUID? = nil,
                      createLinearIssue: Bool? = nil) -> Card? {
        let trimmedNotes = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let b = board(boardID),
              let column = b.columns.first(where: { $0.id == columnID })
                ?? b.column(for: .inProgress) ?? b.column(for: .todo) ?? b.columns.first,
              var card = addCard(title: Self.quickTaskTitle(prompt), boardID: boardID, columnID: column.id,
                                 notes: trimmedNotes,
                                 localOnly: !(createLinearIssue ?? b.createsTicketsForSessions)) else { return nil }
        card.t3 = t3
        card.mateHandsOff = handsOff ? true : nil
        card.titleFollowsThread = true
        if trimmedNotes.hasPrefix("/") { card.allowSlashPassthrough = true }
        updateCard(card)
        if let i = live.boards.firstIndex(where: { $0.id == boardID }) { live.boards[i].lastTaskProjectID = t3.projectID }
        save()
        return card
    }

    /// Add a one-off Rex agent card for `prompt`. Always sets `allowSlashPassthrough = true` on local creation
    /// so user-typed `/` skills pass through to the launched CLI.
    @discardableResult
    func addQuickTask(prompt: String, boardID: UUID, rex: RexWorkspaceLink, handsOff: Bool, columnID: UUID? = nil,
                      createLinearIssue: Bool? = nil) -> Card? {
        let trimmedNotes = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let b = board(boardID),
              let column = b.columns.first(where: { $0.id == columnID })
                ?? b.column(for: .inProgress) ?? b.column(for: .todo) ?? b.columns.first,
              var card = addCard(title: Self.quickTaskTitle(prompt), boardID: boardID, columnID: column.id,
                                 notes: trimmedNotes,
                                 localOnly: !(createLinearIssue ?? b.createsTicketsForSessions)) else { return nil }
        card.rex = rex
        card.mateHandsOff = handsOff ? true : nil
        card.allowSlashPassthrough = true
        updateCard(card)
        if let i = live.boards.firstIndex(where: { $0.id == boardID }) { live.boards[i].lastTaskProjectID = rex.repoPath }
        save()
        return card
    }

    /// Imports an active Rex session/pane as a hands-off card. When `boardID` is nil (e.g. 0-board onboarding),
    /// creates or reuses a `"Rex Sessions"` personal board automatically.
    @discardableResult
    func importRexSession(
        sessionID: String,
        windowID: String,
        blockID: String,
        title: String,
        repoPath: String?,
        cli: RexCLIProvider = .claude,
        boardID: UUID? = nil,
        columnID: UUID? = nil,
        createLinearIssue: Bool? = nil
    ) throws -> Card {
        guard RexClient.isValidSessionID(sessionID) else {
            throw RexClient.ClientError.invalidRexID(sessionID)
        }
        guard RexClient.isValidWindowID(windowID) else {
            throw RexClient.ClientError.invalidRexID(windowID)
        }
        guard RexClient.isValidBlockID(blockID) else {
            throw RexClient.ClientError.invalidRexID(blockID)
        }
        let normalizedRepoPath: String?
        if let rawRepo = repoPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRepo.isEmpty {
            guard RexClient.isSafeAbsolutePath(rawRepo) else {
                throw T3Error(message: "Repository path must be a valid absolute path.")
            }
            normalizedRepoPath = rawRepo
        } else {
            normalizedRepoPath = nil
        }

        // Deduplicate by (sessionID, blockID) across existing cards and board coordinators.
        if let existing = live.cards.first(where: { $0.agent?.rex?.sessionID == sessionID && $0.agent?.rex?.blockID == blockID }) {
            let bName = board(existing.boardID)?.name ?? "a board"
            throw T3Error(message: "That Rex pane is already on \"\(bName)\" (card \"\(existing.title)\").")
        }
        if let mateBoard = live.boards.first(where: {
            ($0.mate?.rex?.sessionID == sessionID && $0.mate?.rex?.blockID == blockID)
                || ($0.minion?.rex?.sessionID == sessionID && $0.minion?.rex?.blockID == blockID)
        }) {
            throw T3Error(message: "That Rex pane is already the mate/minion of \"\(mateBoard.name)\".")
        }

        let targetBoard: Board
        if let boardID, let existingBoard = board(boardID) {
            targetBoard = existingBoard
        } else if let existingRexBoard = live.boards.first(where: { $0.name == "Rex Sessions" && !$0.isLinear }) {
            targetBoard = existingRexBoard
        } else {
            let created = addBoard(Board(name: "Rex Sessions", symbol: "terminal", columns: Board.personalColumns()))
            targetBoard = created
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cardTitle = cleanTitle.isEmpty ? "Rex session \(blockID)" : cleanTitle
        guard let column = targetBoard.columns.first(where: { $0.id == columnID })
                ?? targetBoard.column(for: .inProgress) ?? targetBoard.column(for: .todo) ?? targetBoard.columns.first,
              var card = addCard(title: cardTitle, boardID: targetBoard.id, columnID: column.id,
                                 localOnly: !(createLinearIssue ?? targetBoard.createsTicketsForSessions)) else {
            throw T3Error(message: "Board \"\(targetBoard.name)\" has no columns yet.")
        }

        if let normalizedRepoPath {
            let repoTitle = URL(fileURLWithPath: normalizedRepoPath).lastPathComponent
            card.rex = RexWorkspaceLink(repoPath: normalizedRepoPath, repoTitle: repoTitle)
        }
        let agentID = "cb_\(SecureFileIO.randomHex(byteCount: 16))"
        card.agent = CardAgent(
            threadID: "rex:\(blockID)",
            status: .running,
            worktreePath: normalizedRepoPath,
            runtime: .rex,
            rex: RexAgentRef(
                agentID: agentID,
                sessionID: sessionID,
                windowID: windowID,
                blockID: blockID,
                cli: cli,
                model: nil,
                worktreeKind: .none
            )
        )
        card.mateHandsOff = true
        updateCard(card)
        selectedBoardID = targetBoard.id
        selectedCardID = card.id
        return card
    }

    /// Add a card for a thread the user started in T3 Code and select it: in `columnID`, else the column its state
    /// suggests (see `T3Import.column`). The card is hands-off (the session is the user's) and its title follows the
    /// thread. The thread isn't renamed or messaged. On a Linear board the card is new local work, like a quick task,
    /// and becomes an issue on the next sync unless `createLinearIssue` is false (nil: the board's remembered
    /// choice); then it's local-only. Throws if the thread is a board's mate or already on a card.
    @discardableResult
    func importT3Thread(_ thread: T3ThreadSummary, t3: T3Link, boardID: UUID, columnID: UUID? = nil,
                        createLinearIssue: Bool? = nil, handsOff: Bool = true) throws -> Card {
        guard let b = board(boardID) else { throw T3Error(message: "That board no longer exists.") }
        switch T3Import.claims(live)[T3Import.key(thread.id)] {
        case .mate(_, let name):
            throw T3Error(message: "That thread is the mate of \"\(name)\", so it can't be a card.")
        case .card(let cardID, _, let name):
            let title = card(cardID)?.title ?? "a card"
            throw T3Error(message: "That thread is already on \"\(name)\" (card \"\(title)\").")
        case nil: break
        }
        guard let column = T3Import.column(for: thread, board: b, columnID: columnID),
              var card = addCard(title: T3Import.cardTitle(thread), boardID: boardID, columnID: column.id,
                             notes: T3Import.notes(thread),
                             localOnly: !(createLinearIssue ?? b.createsTicketsForSessions)) else {
            throw T3Error(message: "Board \"\(b.name)\" has no columns yet.")
        }
        card.t3 = t3
        card.agent = T3Import.agent(for: thread)
        card.mateHandsOff = handsOff ? true : nil
        card.titleFollowsThread = true
        updateCard(card)
        selectedCardID = card.id
        save()
        return card
    }

    func setAgent(_ agent: CardAgent?, for cardID: UUID) {
        guard let i = storage.cards.firstIndex(where: { $0.id == cardID }) else { return }
        writeCard(at: i) { card in
            if let old = card.agent, old.threadID != agent?.threadID, agent != nil {
                card.pastThreadIDs = ThreadSwitch.remember(old.threadID, in: card.pastThreadIDs, current: agent?.threadID)
            }
            card.agent = agent
        }
        save()
    }

    /// Save, and on a Linear board push soon (unless the change was to a local-only card: `syncing` false).
    private func touched(_ board: Board, syncing: Bool = true) {
        save()
        if board.isLinear && syncing { onLocalLinearChange?() }
    }

    // MARK: Sync engine access (no dirty marking)

    func syncMutate(_ body: (inout AppData) -> Void) {
        body(&live)
        save()
    }
}


enum CanvasError: LocalizedError {
    case noBoard, tooLarge, badID
    var errorDescription: String? {
        switch self {
        case .noBoard: "That board no longer exists."
        case .tooLarge: "The canvas HTML is over 2 MB. Make it smaller (no embedded images or fonts)."
        case .badID: "A canvas id is letters, digits and dashes only."
        }
    }
}
