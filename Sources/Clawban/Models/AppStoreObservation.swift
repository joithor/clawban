import Foundation
import Observation

/// A change token. A view's body calls `track()`; the store `bump()`s it when what it stands for changed.
/// Small and separate so a view depends on exactly the pieces of the store it reads.
@Observable
final class StoreSignal {
    private var version = 0
    func track() { _ = version }
    func bump() { version &+= 1 }
}

/// What the board chrome (sidebar row, next bar, toolbar) needs from a board's cards. Every field is assigned only
/// when its value changed, so a card's agent updating re-evaluates only the views whose summary value moved.
@Observable
final class BoardSummary {
    struct PRRef: Equatable {
        let cardID: UUID
        let ref: PullRequestRef
    }

    /// Plain values of the summary: what `BoardSummary.apply` compares field by field.
    struct Values: Equatable {
        var openCount = 0
        var cardIDs: Set<UUID> = []
        var needingUserIDs: [UUID] = []
        var activeIDs: Set<UUID> = []
        var hasAgentOrT3 = false
        var firstLinearURL: String?
        var prRefs: [PRRef] = []
        var relations: [UUID: CardRelations] = [:]

        /// `cards` are the board's cards that aren't pending archive, in store order.
        init(board: Board, cards: [Card]) {
            let closed = Set(board.columns.filter { $0.role == .done || $0.role == .canceled }.map(\.id))
            openCount = cards.filter { !closed.contains($0.columnID) }.count
            cardIDs = Set(cards.map(\.id))
            needingUserIDs = board.cardsNeedingUser(cards).map(\.id)
            activeIDs = Set(cards.filter { $0.agent?.status.isActive == true }.map(\.id))
            hasAgentOrT3 = cards.contains { $0.agent != nil || $0.t3 != nil || $0.rex != nil }
            firstLinearURL = cards.compactMap(\.linear).first?.url
            prRefs = cards.flatMap { c in (c.agent?.pullRequests ?? []).map { PRRef(cardID: c.id, ref: $0) } }
            // Most boards have no subtasks: skip the lookup tables then.
            if cards.contains(where: { $0.parentIdentifier != nil || $0.parentCardID != nil }) {
                relations = Subtasks.relations(cards: cards, board: board)
            }
        }
    }

    /// Cards not in a Done/Canceled column.
    private(set) var openCount: Int
    /// Cards on the board (not pending archive).
    private(set) var cardIDs: Set<UUID>
    /// Cards waiting on the user, failed first, then needing input, then "your turn" (`Board.cardsNeedingUser`).
    private(set) var needingUserIDs: [UUID]
    /// Cards whose agent is running (`AgentStatus.isActive`).
    private(set) var activeIDs: Set<UUID>
    /// Some card has an agent or its own T3 project (the toolbar's PR button).
    private(set) var hasAgentOrT3: Bool
    /// The first card's Linear issue URL (the toolbar's "Open in Linear").
    private(set) var firstLinearURL: String?
    /// Every PR of the board's agents, by card.
    private(set) var prRefs: [PRRef]
    /// Parent and subtask links of the board's cards, by card id (only cards that have either).
    private(set) var relations: [UUID: CardRelations]

    init(_ v: Values) {
        openCount = v.openCount
        cardIDs = v.cardIDs
        needingUserIDs = v.needingUserIDs
        activeIDs = v.activeIDs
        hasAgentOrT3 = v.hasAgentOrT3
        firstLinearURL = v.firstLinearURL
        prRefs = v.prRefs
        relations = v.relations
    }

    func apply(_ v: Values) {
        if openCount != v.openCount { openCount = v.openCount }
        if cardIDs != v.cardIDs { cardIDs = v.cardIDs }
        if needingUserIDs != v.needingUserIDs { needingUserIDs = v.needingUserIDs }
        if activeIDs != v.activeIDs { activeIDs = v.activeIDs }
        if hasAgentOrT3 != v.hasAgentOrT3 { hasAgentOrT3 = v.hasAgentOrT3 }
        if firstLinearURL != v.firstLinearURL { firstLinearURL = v.firstLinearURL }
        if prRefs != v.prRefs { prRefs = v.prRefs }
        if relations != v.relations { relations = v.relations }
    }
}

extension AppStore {
    /// One group of the sidebar's Agents section: the ids of its cards in store order.
    struct AgentGroupEntry: Equatable, Identifiable {
        let group: AgentGroup
        let ids: [UUID]
        var id: Int { group.rawValue }
    }

    // MARK: Signals

    func cardSignal(_ id: UUID) -> StoreSignal {
        if let s = cardSignals[id] { return s }
        let s = StoreSignal()
        cardSignals[id] = s
        return s
    }

    func boardSignal(_ id: UUID) -> StoreSignal {
        if let s = boardSignals[id] { return s }
        let s = StoreSignal()
        boardSignals[id] = s
        return s
    }

    func layoutSignal(_ boardID: UUID) -> StoreSignal {
        if let s = layoutSignals[boardID] { return s }
        let s = StoreSignal()
        layoutSignals[boardID] = s
        return s
    }

    /// The board's summary (see `BoardSummary`), kept current by `publishChanges`. Reading a field registers
    /// only that field.
    func summary(for boardID: UUID) -> BoardSummary {
        if let s = summaries[boardID] { return s }
        let s = BoardSummary(summaryValues(boardID, in: storage) ?? BoardSummary.Values(board: Board(name: "", columns: []), cards: []))
        summaries[boardID] = s
        return s
    }

    /// Cards waiting on the user, across boards (the menu bar's count).
    var needingUserCount: Int { needingUserIDs.count }

    private func summaryValues(_ boardID: UUID, in data: AppData) -> BoardSummary.Values? {
        guard let board = data.boards.first(where: { $0.id == boardID }) else { return nil }
        return BoardSummary.Values(board: board, cards: data.cards.filter { $0.boardID == boardID && !$0.pendingArchive })
    }

    // MARK: Publishing

    /// Diff the store against `old` (the state before a mutation) and notify only what changed: the signal of
    /// each card/board that differs, the board list and the board's card layout when those moved, then the
    /// derived summaries and aggregates, each only if its value changed.
    ///
    /// The aggregates are recomputed on every write, so the time-based `CardAgent.hasUnreadFinish()` (recently
    /// finished) is as fresh as it was. A board's summary depends only on the board and its cards (nothing in it is
    /// time-based), so only the summaries of boards whose cards or settings changed are rebuilt.
    func publishChanges(from old: AppData) {
        HangWatchdog.mark("AppStore.publishChanges")
        let new = storage
        var layoutDirty = Set<UUID>()
        var summaryDirty = Set<UUID>()
        var cardSetChanged = false
        var relocated: [(old: Card, new: Card)] = []

        func noteCard(old: Card?, new: Card?) {
            guard old != new, let id = (new ?? old)?.id else { return }
            cardSignals[id]?.bump()
            if let b = old?.boardID { summaryDirty.insert(b) }
            if let b = new?.boardID { summaryDirty.insert(b) }
            if let old, let new {
                if old.boardID != new.boardID || old.columnID != new.columnID || old.sortOrder != new.sortOrder
                    || old.pendingArchive != new.pendingArchive || old.missionID != new.missionID {
                    layoutDirty.insert(old.boardID)
                    layoutDirty.insert(new.boardID)
                }
                if old.columnID != new.columnID { relocated.append((old, new)) }
            } else {
                cardSetChanged = true
                layoutDirty.insert((old ?? new)!.boardID)
                if new == nil { cardSignals[id] = nil }
            }
        }

        if old.cards.count == new.cards.count, zip(old.cards, new.cards).allSatisfy({ $0.id == $1.id }) {
            for (o, n) in zip(old.cards, new.cards) { noteCard(old: o, new: n) }
        } else {
            let oldByID = Dictionary(old.cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let newByID = Dictionary(new.cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for (id, o) in oldByID { noteCard(old: o, new: newByID[id]) }
            for (id, n) in newByID where oldByID[id] == nil { noteCard(old: nil, new: n) }
        }
        if cardSetChanged { cardSetSignal.bump() }

        func noteBoard(old: Board?, new: Board?) {
            guard old != new, let id = (new ?? old)?.id else { return }
            boardSignals[id]?.bump()
            summaryDirty.insert(id)
            if new == nil {
                boardSignals[id] = nil
                summaries[id] = nil
            }
        }
        if old.boards.count == new.boards.count, zip(old.boards, new.boards).allSatisfy({ $0.id == $1.id }) {
            for (o, n) in zip(old.boards, new.boards) { noteBoard(old: o, new: n) }
        } else {
            let oldByID = Dictionary(old.boards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let newByID = Dictionary(new.boards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for (id, o) in oldByID { noteBoard(old: o, new: newByID[id]) }
            for (id, n) in newByID where oldByID[id] == nil { noteBoard(old: nil, new: n) }
        }
        func listKey(_ d: AppData) -> [BoardListEntry] {
            d.boards.sorted { $0.sortOrder < $1.sortOrder }
                .map { BoardListEntry(id: $0.id, isLinear: $0.isLinear, sectionID: $0.sectionID,
                                      completedAt: $0.completedAt) }
        }
        if listKey(old) != listKey(new) || (old.sections ?? []) != (new.sections ?? []) { boardListSignal.bump() }

        let liveBoardIDs = Set(new.boards.map(\.id))
        for id in layoutDirty {
            layoutSignals[id]?.bump()
            if !liveBoardIDs.contains(id) { layoutSignals[id] = nil }
        }

        refreshSummaries(of: summaryDirty, in: new)
        refreshAggregates()
        tellMoveObservers(relocated)
    }

    /// Tells the boards on either end of each move (see `cardMoveObservers`).
    private func tellMoveObservers(_ changes: [(old: Card, new: Card)]) {
        guard !changes.isEmpty else { return }
        for (boardID, observer) in cardMoveObservers {
            let here = changes.filter { $0.old.boardID == boardID || $0.new.boardID == boardID }
            guard !here.isEmpty else { continue }
            observer(here.map { old, new in
                CardRelocation(old: old, new: new, following: Set(storage.cards.lazy.filter {
                    $0.boardID == old.boardID && $0.columnID == old.columnID && $0.sortOrder >= old.sortOrder
                }.map(\.id)))
            })
        }
    }

    /// Rebuilds the summaries of `boardIDs` (those that exist) from `data`.
    private func refreshSummaries(of boardIDs: Set<UUID>, in data: AppData) {
        let ids = boardIDs.filter { summaries[$0] != nil }
        guard !ids.isEmpty else { return }
        // Each board's cards gathered in one pass (store order), not one scan of every card per summary.
        let boardsByID = Dictionary(data.boards.filter { ids.contains($0.id) }.map { ($0.id, $0) },
                                    uniquingKeysWith: { a, _ in a })
        var cardsByBoard: [UUID: [Card]] = [:]
        for c in data.cards where !c.pendingArchive && ids.contains(c.boardID) { cardsByBoard[c.boardID, default: []].append(c) }
        for id in ids {
            guard let board = boardsByID[id], let summary = summaries[id] else { continue }
            summary.apply(BoardSummary.Values(board: board, cards: cardsByBoard[id] ?? []))
        }
    }

    /// `publishChanges` for a write that changed only the given cards, in place (`writeCard`, `writeCards`): the
    /// same signals and values, without diffing every card. Only those cards' boards can have a different summary.
    func publishCardChanges(_ changes: [(old: Card, new: Card)]) {
        var boards = Set<UUID>()
        for (old, new) in changes where old != new {
            cardSignals[new.id]?.bump()
            if old.boardID != new.boardID || old.columnID != new.columnID || old.sortOrder != new.sortOrder
                || old.pendingArchive != new.pendingArchive || old.missionID != new.missionID {
                layoutSignals[old.boardID]?.bump()
                layoutSignals[new.boardID]?.bump()
            }
            boards.insert(old.boardID)
            boards.insert(new.boardID)
        }
        guard !boards.isEmpty else { return }
        refreshSummaries(of: boards, in: storage)
        refreshAggregates()
        tellMoveObservers(changes.filter { $0.old.columnID != $0.new.columnID })
    }

    private struct BoardListEntry: Equatable {
        let id: UUID
        let isLinear: Bool
        let sectionID: UUID?
        let completedAt: Date?
    }

    /// The sidebar's agent groups and the menu bar's waiting list, from the cards as they are now.
    ///
    /// The same as `agentCardsByGroup` and `cardsNeedingUser`, in one pass over the cards with each card's board
    /// looked up once in a dictionary (those look a card's board up by a linear search, several times per card).
    func refreshAggregates() {
        let boardsByID = Dictionary(storage.boards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var idsByGroup: [AgentGroup: [UUID]] = [:]
        var failed: [UUID] = [], input: [UUID] = [], turn: [UUID] = []
        for card in storage.cards where !card.pendingArchive {
            guard let agent = card.agent else { continue }
            let board = boardsByID[card.boardID]
            let hasFailed = board?.hasFailedAgent(card) ?? false
            let awaits = board?.awaitsUser(card) ?? false
            if hasFailed { failed.append(card.id) } else if agent.needsInput { input.append(card.id) }
            if awaits { turn.append(card.id) }
            // `agentCardsInFlight`'s test, then `agentGroup`.
            let inFlight = agent.isWorking || hasFailed || agent.needsInput || awaits
                || isToReview(card, on: board) || agent.hasUnreadFinish()
            if inFlight, let g = agentGroup(card, on: board) { idsByGroup[g, default: []].append(card.id) }
        }
        let groups = AgentGroup.allCases.compactMap { g in idsByGroup[g].map { AgentGroupEntry(group: g, ids: $0) } }
        if groups != agentGroups { agentGroups = groups }
        let waiting = failed + input + turn
        if waiting != needingUserIDs { needingUserIDs = waiting }
    }
}
