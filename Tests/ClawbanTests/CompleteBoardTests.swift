import XCTest
@testable import Clawban

/// Complete Board and Reopen Board. Fakes only: no real T3.
@MainActor
final class CompleteBoardTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-complete-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _list: [String] = []
        var list: [String] { lock.withLock { _list } }
        func add(_ s: String) { lock.withLock { _list.append(s) } }
    }

    private struct Rig {
        let store: AppStore
        let monitor: AgentMonitor
        let calls: Calls
        let boardID: UUID
        var cards: [String: UUID] = [:]
    }

    private func pr(_ n: Int, _ state: String?) -> PullRequestRef {
        PullRequestRef(number: n, url: "https://github.com/o/r/pull/\(n)", state: state)
    }

    /// A board with a mate and minion, and one card per agent kind, keyed by thread id.
    private func rig() throws -> Rig {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "Eng", columns: Board.projectColumns()))
        store.setMate(MateLink(threadID: "m-1"), for: board.id)
        store.setMinion(MateLink(threadID: "n-1"), for: board.id)
        let col = try XCTUnwrap(board.column(for: .review)).id
        let agents: [CardAgent] = [
            CardAgent(threadID: "t-done", status: .completed),
            CardAgent(threadID: "t-idle", status: .idle),
            CardAgent(threadID: "t-merged", status: .completed, pullRequests: [pr(1, "merged"), pr(2, "closed")]),
            CardAgent(threadID: "t-run", status: .running),
            CardAgent(threadID: "t-open", status: .completed, pullRequests: [pr(3, "merged"), pr(4, "open")]),
            CardAgent(threadID: "t-wait", status: .waiting),
            CardAgent(threadID: "t-watch", status: .completed, backgroundWork: "Watching PR #5"),
            CardAgent(threadID: "t-settled", status: .completed, settled: true),
        ]
        let monitor = AgentMonitor(store: store)
        let calls = Calls()
        monitor.settleThread = { id, on in calls.add(on ? id : "unsettle:\(id)") }
        monitor.canSettle = { true }
        monitor.sendToThread = { _, _ in }
        monitor.postNotification = { _, _, _, _, _ in }
        var r = Rig(store: store, monitor: monitor, calls: calls, boardID: board.id)
        for a in agents {
            let card = try XCTUnwrap(store.addCard(title: a.threadID, boardID: board.id, columnID: col))
            store.setAgent(a, for: card.id)
            r.cards[a.threadID] = card.id
        }
        return r
    }

    func testPlanSettlesFinishedAgentsAndSkipsLiveOnes() throws {
        let r = try rig()
        let board = try XCTUnwrap(r.store.board(r.boardID))
        let plan = BoardCompletion.plan(board: board, cards: r.store.cards(in: r.boardID))
        XCTAssertEqual(plan.coordinatorThreads, ["m-1", "n-1"])
        XCTAssertEqual(Set(plan.cardIDs), Set(["t-done", "t-idle", "t-merged"].compactMap { r.cards[$0] }))
        XCTAssertEqual(plan.skipped, 4, "Running, open PR, waiting, background work; the settled one isn't counted")
        let text = BoardCompletion.completeMessage(plan)
        XCTAssertTrue(text.contains("Settles 5 T3 threads (the mate and minion and 3 finished agents)"), text)
        XCTAssertTrue(text.contains("Skips 4 agents"), text)
    }

    func testCompleteSettlesThreadsAndMarksBoard() async throws {
        let r = try rig()
        let error = await r.monitor.completeBoard(r.boardID)
        XCTAssertNil(error)
        XCTAssertEqual(Array(r.calls.list.prefix(2)), ["m-1", "n-1"])
        XCTAssertEqual(Set(r.calls.list), ["m-1", "n-1", "t-done", "t-idle", "t-merged"])
        XCTAssertEqual(r.store.board(r.boardID)?.isCompleted, true)
        for id in ["t-done", "t-idle", "t-merged"] {
            XCTAssertEqual(r.store.card(try XCTUnwrap(r.cards[id]))?.agent?.isSettled, true, id)
        }
        for id in ["t-run", "t-open", "t-wait", "t-watch"] {
            XCTAssertEqual(r.store.card(try XCTUnwrap(r.cards[id]))?.agent?.isSettled, false, id)
        }

        // Survives a reload from disk.
        r.store.saveNow()
        XCTAssertEqual(AppStore(fileURL: fileURL).board(r.boardID)?.isCompleted, true)
    }

    func testFailedSettleKeepsBoardCompleted() async throws {
        let r = try rig()
        r.monitor.settleThread = { id, _ in if id == "m-1" { throw T3Error(message: "T3 refused") } }
        let error = await r.monitor.completeBoard(r.boardID)
        XCTAssertEqual(error, "Couldn't settle 1 thread(s): T3 refused")
        XCTAssertEqual(r.store.board(r.boardID)?.isCompleted, true)
    }

    /// The reported bug: T3 was reachable, but Clawban had no token, so every settle failed.
    func testCompleteConnectsToT3FirstWhenItNeverWas() async throws {
        let r = try rig()
        let calls = r.calls
        r.monitor.canSettle = { calls.list.contains("connect") }
        r.monitor.issueT3Token = { calls.add("connect") }
        r.monitor.checkT3Control = { .connected }
        let error = await r.monitor.completeBoard(r.boardID)
        XCTAssertNil(error)
        XCTAssertEqual(calls.list.first, "connect")
        XCTAssertEqual(calls.list.filter { $0 == "connect" }.count, 1)
        XCTAssertEqual(Set(calls.list), ["connect", "m-1", "n-1", "t-done", "t-idle", "t-merged"])
        XCTAssertEqual(r.monitor.t3Control, .connected)
    }

    func testCompleteSaysSoOnceWhenItCantConnect() async throws {
        let r = try rig()
        r.monitor.canSettle = { false }
        r.monitor.issueT3Token = { throw T3Error(message: "no CLI") }
        let error = await r.monitor.completeBoard(r.boardID)
        XCTAssertEqual(error, "Couldn't settle 5 thread(s): no CLI")
        XCTAssertEqual(r.calls.list, [])
    }

    /// Only the user's own click may give Clawban a T3 session, not an agent's tool call.
    func testAgentSettleDoesNotConnect() async throws {
        let r = try rig()
        let calls = r.calls
        r.monitor.canSettle = { false }
        r.monitor.issueT3Token = { calls.add("connect") }
        r.monitor.settleThread = { _, _ in throw T3Error(message: "not connected") }
        let error = await r.monitor.setSettled(true, cardID: try XCTUnwrap(r.cards["t-done"]), byUser: false)
        XCTAssertEqual(error, "not connected")
        XCTAssertEqual(calls.list, [])
    }

    func testReopenClearsFlagAndUnsettlesCoordinatorsOnly() async throws {
        let r = try rig()
        await r.monitor.completeBoard(r.boardID)
        let before = r.calls.list.count
        let error = await r.monitor.reopenBoard(r.boardID)
        XCTAssertNil(error)
        XCTAssertEqual(Array(r.calls.list.dropFirst(before)), ["unsettle:m-1", "unsettle:n-1"])
        XCTAssertEqual(r.store.board(r.boardID)?.isCompleted, false)
        XCTAssertNil(r.store.board(r.boardID)?.completedAt)
        XCTAssertEqual(r.store.card(try XCTUnwrap(r.cards["t-done"]))?.agent?.isSettled, true, "Card threads stay settled")
    }

    func testOldBoardJSONWithoutFlagDecodes() throws {
        var board = Board(name: "Old", columns: Board.personalColumns())
        board.completedAt = .now
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as? [String: Any])
        XCTAssertNotNil(dict["completedAt"])
        dict["completedAt"] = nil
        let decoded = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertFalse(decoded.isCompleted)
        XCTAssertEqual(decoded.name, "Old")
    }

    func testCompletedBoardGetsNoMateNotifications() throws {
        var board = Board(name: "Eng", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m-1")
        board.minion = MateLink(threadID: "n-1")
        let card = Card(boardID: board.id, columnID: board.columns[0].id, title: "Work")
        let agent = CardAgent(threadID: "t-1", status: .completed)
        XCTAssertEqual(MateNotifications.mateThread(for: card, board: board, agent: agent), "n-1")
        board.completedAt = .now
        XCTAssertNil(MateNotifications.mateThread(for: card, board: board, agent: agent))
    }

    func testCompletedBoardGetsNoInstructionUpdatesUntilReopened() async throws {
        let store = AppStore(fileURL: fileURL)
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "m-1"), for: b.id)
        store.setCompleted(true, boardID: b.id)
        let monitor = AgentMonitor(store: store)
        var clock = Date(timeIntervalSince1970: 2_000_000)
        monitor.now = { clock }
        monitor.canMessageThreads = { true }
        let sent = Calls()
        monitor.sendToThread = { id, _ in sent.add(id) }
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sent.list, [])

        store.setCompleted(false, boardID: b.id)
        clock += AgentMonitor.instructionCheckInterval + 1
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sent.list, ["m-1"], "Told once the board is reopened")
    }

    func testSidebarIconShowsCheckWhileCompleted() {
        var board = Board(name: "Eng", columns: Board.personalColumns())
        board.icon = .emoji("🚀")
        XCTAssertEqual(BoardCompletion.sidebarIcon(for: board), .emoji("🚀"))
        board.completedAt = .now
        XCTAssertEqual(BoardCompletion.sidebarIcon(for: board), .emoji("✅"))
        XCTAssertEqual(board.icon, .emoji("🚀"), "The board's own icon is kept")
        board.completedAt = nil
        XCTAssertEqual(BoardCompletion.sidebarIcon(for: board), .emoji("🚀"))
        board.icon = nil
        XCTAssertNil(BoardCompletion.sidebarIcon(for: board))
    }

    func testCompletedBoardsLeaveTheirSidebarGroup() {
        let store = AppStore(fileURL: fileURL)
        let a = store.addBoard(Board(name: "A", columns: Board.personalColumns()))
        let b = store.addBoard(Board(name: "B", columns: Board.personalColumns()))
        let section = store.addSection(name: "Work")
        store.setSection(section.id, forBoard: b.id)
        XCTAssertEqual(store.completedBoardIDs, [])

        let changed = expectation(description: "The sidebar hears about the completion")
        withObservationTracking { _ = store.boardIDs(linked: false) } onChange: { changed.fulfill() }
        store.setCompleted(true, boardID: a.id)
        wait(for: [changed], timeout: 1)
        store.setCompleted(true, boardID: b.id)
        XCTAssertFalse(store.boardIDs(linked: false).contains(a.id))
        XCTAssertEqual(store.boardIDs(inSection: section.id), [])
        XCTAssertEqual(store.completedBoardIDs, [b.id, a.id], "Latest completed first")

        store.setCompleted(false, boardID: b.id)
        XCTAssertEqual(store.boardIDs(inSection: section.id), [b.id], "Back in its section once reopened")
        XCTAssertEqual(store.completedBoardIDs, [a.id])
    }

    func testMCPBoardInfoShowsCompleted() throws {
        let store = AppStore(fileURL: fileURL)
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        let router = ToolRouter(store: store, linear: nil, agents: nil)
        XCTAssertNil(router.boardInfo(b)["completed"])
        store.setCompleted(true, boardID: b.id)
        XCTAssertEqual(router.boardInfo(try XCTUnwrap(store.board(b.id)))["completed"] as? Bool, true)
    }
}
