import XCTest
@testable import Clawban

/// Settling a card's T3 thread when the card lands in Done. Fakes only: no real T3.
@MainActor
final class AutoSettleTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-settle-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
    private let mergedPR = PullRequestRef(number: 7, url: "https://github.com/o/r/pull/7", state: "merged")

    private struct Rig {
        let store: AppStore
        let monitor: AgentMonitor
        let fake: SettleFake
        let board: Board
        let card: Card
    }

    private func rig(column: ColumnRole, agent: CardAgent, configure: (inout Board) -> Void = { _ in }) throws -> Rig {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.t3 = project
        configure(&b)
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: column))
        let card = try XCTUnwrap(store.addCard(title: "Ship it", boardID: board.id, columnID: col.id))
        store.setAgent(agent, for: card.id)
        let monitor = AgentMonitor(store: store)
        let fake = SettleFake()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        monitor.now = { clock }
        fake.advance = { clock = clock.addingTimeInterval($0) }
        monitor.showThread = { id in fake.show(id) }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.postNotification = { _, _, _, _, _ in }
        monitor.sendToThread = { _, _ in }
        monitor.settleThread = { id, on in try fake.settle(id, on) }
        monitor.canSettle = { fake.connected }
        return Rig(store: store, monitor: monitor, fake: fake, board: board, card: card)
    }

    private func agent(_ r: Rig) -> CardAgent? { r.store.card(r.card.id)?.agent }

    func testSettlesOnceWhenMovedToDone() async throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed))
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [], "Not in Done yet")

        r.store.moveCard(r.card.id, toRole: .done)
        await r.monitor.settleDoneCards()
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"], "Once")
        XCTAssertEqual(agent(r)?.isSettled, true)

        // The user unsettles it while it's in Done: left alone.
        var unsettled = try XCTUnwrap(agent(r))
        unsettled.settled = nil
        r.store.setAgent(unsettled, for: r.card.id)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"])

        // Out of Done doesn't unsettle; back into Done settles again.
        r.store.moveCard(r.card.id, toRole: .review)
        await r.monitor.settleDoneCards()
        XCTAssertNil(agent(r)?.doneSettleHandled)
        r.store.moveCard(r.card.id, toRole: .done)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1", "t-1"])
    }

    func testSettlesAfterAutoMoveToDone() async throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed,
                                                         pullRequests: [PullRequestRef(number: 7, url: mergedPR.url, state: "open")]))
        r.fake.prs = [mergedPR]
        await r.monitor.refresh(cardID: r.card.id)
        let card = try XCTUnwrap(r.store.card(r.card.id))
        XCTAssertEqual(r.store.board(card.boardID)?.columns.first { $0.id == card.columnID }?.role, .done)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"])
        XCTAssertEqual(agent(r)?.isSettled, true)
    }

    func testExistingDoneCardsSweptOnce() async throws {
        // A card already in Done from before this update (no handled flag), hands-off included.
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]))
        var c = try XCTUnwrap(r.store.card(r.card.id))
        c.mateHandsOff = true
        r.store.updateCard(c)
        let other = try XCTUnwrap(r.store.addCard(title: "Old", boardID: r.board.id,
                                                  columnID: try XCTUnwrap(r.board.column(for: .done)).id))
        r.store.setAgent(CardAgent(threadID: "t-2", status: .idle, settled: true), for: other.id)
        await r.monitor.settleDoneCards()
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"], "Already-settled threads aren't settled again")
        XCTAssertEqual(r.store.card(other.id)?.agent?.doneSettleHandled, true)

        // A new monitor (next launch) doesn't settle them again.
        let next = AgentMonitor(store: r.store)
        next.settleThread = { id, on in try r.fake.settle(id, on) }
        next.canSettle = { true }
        await next.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"])
    }

    func testNeverSettlesMateThread() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "mate-1", status: .completed)) {
            $0.mate = MateLink(threadID: "mate-1")
        }
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [])
    }

    func testWaitsForWorkingAgentThenSettles() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .running))
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [], "Not while running")

        var bg = try XCTUnwrap(agent(r))
        bg.status = .completed
        bg.backgroundWork = "Watching PR #7"
        r.store.setAgent(bg, for: r.card.id)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [], "Not while background work is pending")

        var asking = try XCTUnwrap(agent(r))
        asking.backgroundWork = nil
        asking.pendingRequestCount = 1
        r.store.setAgent(asking, for: r.card.id)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [], "Not while the agent waits on the user")

        r.fake.status = .completed
        await r.monitor.refresh(cardID: r.card.id)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"])
    }

    func testSkipsWhenDisconnectedThenSettlesOnConnect() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed))
        r.fake.connected = false
        await r.monitor.settleDoneCards()
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [])
        XCTAssertNil(agent(r)?.doneSettleHandled)
        r.fake.connected = true
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1"])
    }

    func testSettingOffSkips() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed)) {
            $0.autoSettleOnDone = false
        }
        XCTAssertFalse(r.board.settlesThreadsOnDone)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, [])
        XCTAssertTrue(Board(name: "x", columns: []).settlesThreadsOnDone, "Default on")
    }

    func testOldStoreDecodesWithSettingOn() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"B","symbol":"x","columns":[],"createdAt":0,"sortOrder":0}"#
        let b = try JSONDecoder().decode(Board.self, from: Data(json.utf8))
        XCTAssertNil(b.autoSettleOnDone)
        XCTAssertTrue(b.settlesThreadsOnDone)
    }

    func testRetriesWithBackoffThenGivesUp() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed))
        r.fake.failing = true
        await r.monitor.settleDoneCards()
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls.count, 1, "No retry in a tight loop")
        XCTAssertNil(agent(r)?.settled)

        r.fake.advance(AgentMonitor.autoSettleRetryInterval + 1)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls.count, 2)
        r.fake.advance(AgentMonitor.autoSettleRetryInterval + 1)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls.count, AgentMonitor.autoSettleMaxAttempts)
        r.fake.failing = false
        r.fake.advance(AgentMonitor.autoSettleRetryInterval * 10)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls.count, AgentMonitor.autoSettleMaxAttempts, "Gave up for this session")
    }

    func testRetrySucceeds() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed))
        r.fake.failing = true
        await r.monitor.settleDoneCards()
        r.fake.failing = false
        r.fake.advance(AgentMonitor.autoSettleRetryInterval + 1)
        await r.monitor.settleDoneCards()
        XCTAssertEqual(r.fake.calls, ["t-1", "t-1"])
        XCTAssertEqual(agent(r)?.isSettled, true)
    }
}

private final class SettleFake: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _failing = false
    private var _connected = true
    private var _status: AgentStatus = .completed
    private var _prs: [PullRequestRef] = []
    var advance: (TimeInterval) -> Void = { _ in }

    var calls: [String] { lock.withLock { _calls } }
    var failing: Bool { get { lock.withLock { _failing } } set { lock.withLock { _failing = newValue } } }
    var connected: Bool { get { lock.withLock { _connected } } set { lock.withLock { _connected = newValue } } }
    var status: AgentStatus { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var prs: [PullRequestRef] { get { lock.withLock { _prs } } set { lock.withLock { _prs = newValue } } }

    func settle(_ id: String, _ on: Bool) throws {
        try lock.withLock {
            _calls.append(on ? id : "unsettle:\(id)")
            if _failing { throw T3Error(message: "T3 refused") }
        }
    }

    func show(_ id: String) -> T3ThreadSnapshot {
        lock.withLock { T3ThreadSnapshot(threadID: id, status: _status, pendingRequestCount: 0, pullRequests: _prs) }
    }
}
