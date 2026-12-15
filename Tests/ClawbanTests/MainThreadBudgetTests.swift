import XCTest
@testable import Clawban

/// Times main-actor paths against a large store (many boards, thousands of cards, hundreds of PRs), to catch work
/// that grows with the user's data and stalls the main thread on a slower Mac.
@MainActor
final class MainThreadBudgetTests: XCTestCase {
    struct Big {
        var store: AppStore
        var fileURL: URL
        var agentCardIDs: [UUID]
        var prURLs: [String]
    }

    /// 40 boards × 75 cards (3,000), two thirds with agents, ~500 PR refs, a mate and minion per board and a
    /// long inbox history on each.
    static func bigStore(boards nBoards: Int = 40, cardsPerBoard: Int = 75) -> Big {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("budget-\(UUID().uuidString).json")
        let store = AppStore(fileURL: url)
        var boards: [Board] = []
        var cards: [Card] = []
        var agentIDs: [UUID] = []
        var prs: [String] = []
        let statuses: [AgentStatus] = [.running, .waiting, .completed, .failed, .completed, .completed]
        for b in 0..<nBoards {
            var board = Board(name: "Board \(b)", columns: Board.projectColumns())
            board.t3 = T3Link(projectID: "p-\(b)", projectTitle: "p\(b)", workspaceRoot: "/tmp/p\(b)", baseBranch: "main")
            board.mate = MateLink(threadID: "mate-\(b)", instructionsVersion: MateUpdates.currentVersion)
            board.minion = MateLink(threadID: "minion-\(b)", instructionsVersion: MateUpdates.currentVersion)
            board.sortOrder = Double(b)
            var inbox: [InboxItem] = []
            for i in 0..<60 {
                let created: Date = Date.now.addingTimeInterval(Double(-i * 600))
                let resolved: Date? = i > 5 ? Date.now.addingTimeInterval(Double(-i * 300)) : nil
                let detail = String(repeating: "detail ", count: 30)
                inbox.append(InboxItem(kind: .fyi, summary: "Item \(i) on board \(b)", detail: detail,
                                       createdAt: created, resolvedAt: resolved))
            }
            board.inbox = inbox
            for i in 0..<cardsPerBoard {
                let col = board.columns[i % board.columns.count].id
                var agent: CardAgent?
                if i % 3 != 0 {
                    let n = b * 1000 + i
                    let refs = i % 2 == 0
                        ? [PullRequestRef(number: n, url: "https://github.com/acme/repo\(b % 5)/pull/\(n)", state: i % 4 == 0 ? "merged" : "open")]
                        : []
                    prs += refs.map(\.url)
                    agent = CardAgent(threadID: "t-\(b)-\(i)", link: "t3://thread/\(b)-\(i)", status: statuses[i % statuses.count],
                                      branch: "clawban/x-\(i)", pullRequests: refs,
                                      lastMessage: String(repeating: "Did the thing. ", count: 20),
                                      startedAt: .now.addingTimeInterval(-3600), updatedAt: .now.addingTimeInterval(-60))
                }
                let card = Card(boardID: board.id, columnID: col, title: "Card \(b)-\(i) with a reasonably long title",
                                notes: String(repeating: "Notes line. ", count: 40), labels: ["a", "b"],
                                sortOrder: Double(i), agent: agent)
                if agent != nil { agentIDs.append(card.id) }
                cards.append(card)
            }
            boards.append(board)
        }
        store.syncMutate { data in
            data.boards = boards
            data.cards = cards
        }
        store.saveNow()
        return Big(store: store, fileURL: url, agentCardIDs: agentIDs, prURLs: prs)
    }

    private func time(_ label: String, _ body: () -> Void) -> TimeInterval {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        let t = CFAbsoluteTimeGetCurrent() - start
        print(String(format: "BUDGET %@: %.1f ms", label, t * 1000))
        return t
    }

    private func timeAsync(_ label: String, _ body: () async -> Void) async -> TimeInterval {
        let start = CFAbsoluteTimeGetCurrent()
        await body()
        let t = CFAbsoluteTimeGetCurrent() - start
        print(String(format: "BUDGET %@: %.1f ms", label, t * 1000))
        return t
    }

    private func monitor(for store: AppStore) -> AgentMonitor {
        let monitor = AgentMonitor(store: store)
        monitor.showThread = { id in
            T3ThreadSnapshot(threadID: id, link: nil, status: .completed, pendingRequestCount: 0, branch: nil,
                             worktreePath: nil, pullRequests: [], lastAssistantMessage: "msg \(UUID())", updatedAt: .now)
        }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.postNotification = { _, _, _, _, _ in }
        monitor.sendToThread = { _, _ in }
        monitor.settleThread = { _, _ in }
        monitor.canSettle = { false }
        monitor.canRetitle = { false }
        monitor.canMessageThreads = { false }
        monitor.userMessages = { _ in [:] }
        monitor.visits = { [:] }
        monitor.unsettledThreads = { [] }
        monitor.runSignatures = { [:] }
        monitor.failureDetail = { _ in nil }
        monitor.latestRun = { _ in nil }
        monitor.isAppActive = { true }
        return monitor
    }

    // MARK: Budgets

    /// One agent's update used to diff every card and rebuild every board's summary: ~37 ms (debug) per write at
    /// 3,000 cards, so a poll that updated a few hundred agents held the main thread for many seconds.
    func testSingleCardWritesStayCheapOnABigStore() {
        let big = Self.bigStore()
        let store = big.store
        for id in store.allBoardIDs { _ = store.summary(for: id) }

        let writes = time("200 setAgent at 3,000 cards") {
            for (n, id) in big.agentCardIDs.prefix(200).enumerated() {
                var a = store.card(id)!.agent!
                a.lastMessage = "update \(n)"
                store.setAgent(a, for: id)
            }
        }
        // The old way: every write diffed every card and rebuilt every summary (~7.4 s here in a debug build).
        let full = time("200 full diffs at 3,000 cards") {
            for _ in 0..<200 { store.publishChanges(from: store.storage) }
        }
        // Optimized, a targeted write costs ~7% of a full diff; in a debug build the aggregates pass makes it ~45%.
        // Before, a write cost more than a full diff.
        XCTAssertLessThan(writes, full / 1.5, "Single-card writes should publish only that card's board")

        let board = store.boards[0]
        let ids = store.cards(in: board.id).map(\.id)
        let moves = time("100 moveCard at 3,000 cards") {
            for (n, id) in ids.prefix(100).enumerated() {
                let col = board.columns[n % board.columns.count].id
                store.moveCard(id, toColumn: col, dropped: n % 2 == 0)
            }
        }
        XCTAssertLessThan(moves * 2, full / 1.5, "A move should publish only that board's cards (100 moves vs 200 full diffs)")
    }

    /// The agent poll's store work for a few hundred agent cards (every agent is refreshed after a launch).
    func testPollOfManyAgentsStaysCheap() async {
        let big = Self.bigStore(boards: 10, cardsPerBoard: 60)
        for id in big.store.allBoardIDs { _ = big.store.summary(for: id) }
        let monitor = monitor(for: big.store)
        let t = await timeAsync("pollOnce, \(big.agentCardIDs.count) agents refreshed") { await monitor.pollOnce() }
        XCTAssertLessThan(t, 15, "One poll after launch")
    }

    // MARK: Same result as a full recompute

    /// The targeted publish (`writeCard`, `writeCards`) leaves every summary, signal and aggregate as a full diff
    /// would.
    func testTargetedPublishMatchesAFullRecompute() throws {
        let big = Self.bigStore(boards: 4, cardsPerBoard: 30)
        let store = big.store
        for id in store.allBoardIDs { _ = store.summary(for: id) }
        let boards = store.boards

        let first = try XCTUnwrap(big.agentCardIDs.first)
        let signal = store.cardSignal(first)
        let layout = store.layoutSignal(boards[0].id)
        let otherLayout = store.layoutSignal(boards[1].id)
        func version(_ s: StoreSignal) -> Int { Mirror(reflecting: s).descendant("_version") as? Int ?? -1 }
        let (v0, l0, o0) = (version(signal), version(layout), version(otherLayout))

        // An agent that needs input, one that failed, one that finished: the waiting list and groups change.
        var a = try XCTUnwrap(store.card(first)?.agent)
        a.status = a.status == .waiting ? .running : .waiting
        store.setAgent(a, for: first)
        XCTAssertGreaterThan(version(signal), v0, "The card's own signal is bumped")
        XCTAssertEqual(version(layout), l0, "An agent change doesn't move cards")
        for (n, id) in big.agentCardIDs.dropFirst().prefix(12).enumerated() {
            var a = try XCTUnwrap(store.card(id)?.agent)
            a.status = n % 3 == 0 ? .failed : n % 3 == 1 ? .running : .completed
            a.lastFinishedAt = .now
            store.setAgent(a, for: id)
        }
        // Moves within and across columns, and an edit.
        let cards0 = store.cards(in: boards[0].id)
        store.moveCard(cards0[0].id, toColumn: boards[0].columns[4].id)
        XCTAssertGreaterThan(version(layout), l0, "A move bumps its board's layout")
        XCTAssertEqual(version(otherLayout), o0, "…and not another board's")
        store.moveCard(cards0[1].id, toColumn: cards0[2].columnID, before: cards0[2].id, dropped: true)
        var edited = cards0[3]
        edited.title = "Renamed"
        edited.columnID = boards[0].columns[0].id
        store.updateCard(edited)

        for b in store.storage.boards {
            let cards = store.storage.cards.filter { $0.boardID == b.id && !$0.pendingArchive }
            let fresh = BoardSummary.Values(board: b, cards: cards)
            let s = store.summary(for: b.id)
            XCTAssertEqual(s.openCount, fresh.openCount, b.name)
            XCTAssertEqual(s.cardIDs, fresh.cardIDs, b.name)
            XCTAssertEqual(s.needingUserIDs, fresh.needingUserIDs, b.name)
            XCTAssertEqual(s.activeIDs, fresh.activeIDs, b.name)
            XCTAssertEqual(s.prRefs, fresh.prRefs, b.name)
        }
        let groups = store.agentGroups, waiting = store.needingUserIDs
        store.refreshAggregates()
        XCTAssertEqual(store.agentGroups, groups)
        XCTAssertEqual(store.needingUserIDs, waiting)

        // Sort orders in the dropped-into column are dense and the dropped card sits before its target.
        let column = store.cards(in: boards[0].id, column: cards0[2].columnID)
        XCTAssertEqual(column.map(\.sortOrder), (0..<column.count).map(Double.init))
        let order = column.map(\.id)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: cards0[1].id)), try XCTUnwrap(order.firstIndex(of: cards0[2].id)))
    }

    func testUnchangedWriteNotifiesNothing() throws {
        let big = Self.bigStore(boards: 2, cardsPerBoard: 10)
        let id = try XCTUnwrap(big.agentCardIDs.first)
        let signal = big.store.cardSignal(id)
        func version(_ s: StoreSignal) -> Int { Mirror(reflecting: s).descendant("_version") as? Int ?? -1 }
        let v0 = version(signal)
        big.store.setAgent(big.store.card(id)?.agent, for: id)
        XCTAssertEqual(version(signal), v0)
    }

    /// The store saves off the main thread, the latest state last, however fast the writes come.
    func testSaveWritesTheLatestState() async throws {
        let big = Self.bigStore(boards: 3, cardsPerBoard: 20)
        let id = try XCTUnwrap(big.agentCardIDs.first)
        for n in 0..<20 {
            var a = try XCTUnwrap(big.store.card(id)?.agent)
            a.lastMessage = "write \(n)"
            big.store.setAgent(a, for: id)
        }
        try await Task.sleep(for: .seconds(1.5))
        let reloaded = AppStore(fileURL: big.fileURL)
        XCTAssertEqual(reloaded.card(id)?.agent?.lastMessage, "write 19")
    }
}
