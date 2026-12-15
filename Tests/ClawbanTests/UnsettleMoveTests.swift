import SQLite3
import XCTest
@testable import Clawban

/// A thread unsettled in T3 moves its card back to In Progress ("Doing"). Fakes only: no real T3, no live Linear.
@MainActor
final class UnsettleMoveTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-unsettle-\(UUID()).json")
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
        let thread: UnsettleFake
        let board: Board
        let card: Card
    }

    private func rig(column: ColumnRole, agent: CardAgent, columns: [BoardColumn] = Board.personalColumns(),
                     configure: (inout Board) -> Void = { _ in }) throws -> Rig {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Mine", columns: columns)
        b.t3 = project
        configure(&b)
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: column))
        let card = try XCTUnwrap(store.addCard(title: "Fix login", boardID: board.id, columnID: col.id))
        store.setAgent(agent, for: card.id)
        let monitor = AgentMonitor(store: store)
        let thread = UnsettleFake()
        monitor.showThread = { id in thread.show(id) }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.visits = { [:] }
        monitor.unsettledThreads = { [] }
        monitor.postNotification = { _, _, _, _, _ in }
        monitor.sendToThread = { _, _ in }
        monitor.settleThread = { _, _ in }
        monitor.canSettle = { false }
        monitor.issueT3Token = {}
        monitor.checkT3Control = { .connected }
        return Rig(store: store, monitor: monitor, thread: thread, board: board, card: card)
    }

    private func settledAgent(prs: [PullRequestRef] = []) -> CardAgent {
        var a = CardAgent(threadID: "t-1", status: .completed, pullRequests: prs)
        a.settled = true
        return a
    }

    private func role(_ r: Rig) -> ColumnRole? {
        guard let c = r.store.card(r.card.id) else { return nil }
        return r.store.board(c.boardID)?.columns.first { $0.id == c.columnID }?.role
    }

    func testUnsettledInT3MovesCardBackToDoing() async throws {
        var agent = settledAgent()
        agent.doneSettleHandled = true
        let r = try rig(column: .done, agent: agent)
        r.thread.settled = true
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .done, "Still settled")

        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        let card = try XCTUnwrap(r.store.card(r.card.id))
        XCTAssertNil(card.agent?.settled)
        XCTAssertEqual(card.lastMove?.from, "Done")
        XCTAssertEqual(card.lastMove?.to, "Doing")
        XCTAssertEqual(card.lastMove?.by, "auto-move: its thread was unsettled in T3")
        XCTAssertEqual(card.autoMove, false, "Reopened: only the user puts it back in Done")
        XCTAssertEqual(card.autoMoveOffByMove, true)
        XCTAssertFalse(card.movesWithAgent)

        // Out of Done: re-armed, so Clawban settles it again next time it lands in Done.
        await r.monitor.settleDoneCards()
        XCTAssertNil(r.store.card(r.card.id)?.agent?.doneSettleHandled)
    }

    func testUnsettleMovesBackFromReview() async throws {
        let r = try rig(column: .review, agent: settledAgent(), columns: Board.projectColumns())
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertEqual(r.store.card(r.card.id)?.lastMove?.to, "In Progress")
    }

    func testAlreadyInProgressStays() async throws {
        let r = try rig(column: .inProgress, agent: settledAgent())
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertNil(r.store.card(r.card.id)?.lastMove, "No move recorded")
    }

    func testUnsettleReopensEvenWithCardAutoMoveOff() async throws {
        let r = try rig(column: .done, agent: settledAgent())
        r.store.setAutoMove(false, cardID: r.card.id)
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress, "An unsettle is the user's signal")
        XCTAssertNil(r.store.card(r.card.id)?.agent?.settled, "Settled state still follows T3")
    }

    func testBoardAutoMoveOffStays() async throws {
        let r = try rig(column: .done, agent: settledAgent()) { $0.t3?.autoMoveCards = false }
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .done)
    }

    func testFirstLookWithoutSettledStateDoesNothing() async throws {
        // Never known as settled (e.g. right after launch or import): an unsettled thread isn't a transition.
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed))
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .done)
        r.thread.settled = nil
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .done)
    }

    func testSettlingDoesNotMove() async throws {
        let r = try rig(column: .inProgress, agent: CardAgent(threadID: "t-1", status: .completed))
        r.thread.settled = true
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertEqual(r.store.card(r.card.id)?.agent?.settled, true)
    }

    func testLinearBoardMoveIsPushed() async throws {
        let r = try rig(column: .done, agent: settledAgent(), columns: Board.projectColumns()) {
            $0.linear = LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")
        }
        r.store.syncMutate { data in
            for i in data.cards.indices { data.cards[i].dirty = false }
        }
        r.thread.settled = false
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertEqual(r.store.card(r.card.id)?.dirty, true, "Marked for the next Linear push")
    }

    // MARK: Unsettle from Clawban

    func testUnsettleFromClawbanMovesOnceAndPollLeavesItAlone() async throws {
        let r = try rig(column: .done, agent: settledAgent(prs: [mergedPR]))
        r.thread.prs = [mergedPR]
        let error = await r.monitor.setSettled(false, cardID: r.card.id)
        XCTAssertNil(error)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertEqual(r.store.card(r.card.id)?.lastMove?.by, "auto-move: you unsettled its thread")
        XCTAssertEqual(r.store.card(r.card.id)?.autoMove, false, "Back to Done only by hand")

        // The user puts it back in Done; polls of the (unsettled) thread don't move it again.
        r.store.moveCard(r.card.id, toColumn: try XCTUnwrap(r.board.column(for: .done)).id, byUser: true)
        r.thread.settled = false
        r.monitor.unsettledThreads = { ["t-1"] }
        await r.monitor.refresh(cardID: r.card.id)
        await r.monitor.pollOnce()
        XCTAssertEqual(role(r), .done)
        XCTAssertEqual(r.store.card(r.card.id)?.lastMove?.by, "you")
    }

    func testPollDuringClawbanUnsettleDoesNotMoveIt() async throws {
        let r = try rig(column: .done, agent: settledAgent())
        let monitor = r.monitor, thread = r.thread, cardID = r.card.id
        // A poll lands while the unsettle request is in flight and already sees it unsettled.
        monitor.settleThread = { _, on in
            thread.settled = on
            await monitor.refresh(cardID: cardID)
        }
        await monitor.setSettled(false, cardID: cardID)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertEqual(r.store.card(cardID)?.lastMove?.by, "auto-move: you unsettled its thread", "Moved once, by the unsettle")
        XCTAssertNil(r.store.card(cardID)?.agent?.settled)
    }

    func testUnsettleFromClawbanIgnoresCardAutoMoveButNotBoards() async throws {
        let r = try rig(column: .done, agent: settledAgent())
        r.store.setAutoMove(false, cardID: r.card.id)
        await r.monitor.setSettled(false, cardID: r.card.id)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertNil(r.store.card(r.card.id)?.agent?.settled)

        let b = try rig(column: .done, agent: settledAgent()) { $0.t3?.autoMoveCards = false }
        await b.monitor.setSettled(false, cardID: b.card.id)
        XCTAssertEqual(role(b), .done)
    }

    func testFailedOrSettleFromClawbanDoesNotMove() async throws {
        let r = try rig(column: .done, agent: settledAgent())
        r.monitor.settleThread = { _, _ in throw T3Error(message: "T3 refused") }
        let error = await r.monitor.setSettled(false, cardID: r.card.id)
        XCTAssertEqual(error, "T3 refused")
        XCTAssertEqual(role(r), .done)

        let s = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed), columns: Board.projectColumns())
        await s.monitor.setSettled(true, cardID: s.card.id)
        XCTAssertEqual(role(s), .review)
        XCTAssertEqual(s.store.card(s.card.id)?.agent?.settled, true)
    }

    // MARK: Merged cards (not polled otherwise)

    func testPollChecksSettledMergedCardOnlyWhenT3ShowsItUnsettled() async throws {
        let r = try rig(column: .done, agent: settledAgent(prs: [mergedPR]))
        r.thread.prs = [mergedPR]
        r.thread.settled = false
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 0, "Merged and settled: not polled")
        XCTAssertEqual(role(r), .done)

        r.monitor.unsettledThreads = { ["t-1"] }
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertNil(r.store.card(r.card.id)?.agent?.settled)
    }

    // MARK: Merged, unsettled cards: re-checked for new PRs

    private let openPR = PullRequestRef(number: 8, url: "https://github.com/o/r/pull/8", state: "open")

    func testMergedCardRecheckedWhenThreadFinishesAgainAndMovesToReview() async throws {
        let mergedAgent = CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR])
        let r = try rig(column: .done, agent: mergedAgent, columns: Board.projectColumns())
        var clock = Date(timeIntervalSince1970: 1_000_000)
        r.monitor.now = { clock }
        r.thread.prs = [mergedPR]

        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1, "Checked once after launch")
        clock += 60
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1, "Nothing new, backstop not due")

        // The thread runs again and opens another PR; T3 records the finish.
        r.thread.prs = [mergedPR, openPR]
        r.monitor.visits = { ["t-1": T3Visits.Visit(finishedAt: clock - 5, visitedAt: nil)] }
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1, "The finish is read after this poll's checks")
        clock += 5
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 2, "Finished after the last check: re-checked")
        XCTAssertEqual(role(r), .review)
        let card = try XCTUnwrap(r.store.card(r.card.id))
        XCTAssertEqual(card.lastMove?.by, "auto-move: its agent opened another PR after its work merged")
        XCTAssertTrue(card.movesWithAgent, "Still moves on to Done when the new PR merges")

        // The new PR is labelled with the card's own labels, not the board's.
        r.store.setPRLabelOverride(["ci-improvements"], cardID: r.card.id)
        let latest = try XCTUnwrap(r.store.card(r.card.id))
        XCTAssertEqual(PRLabelLogic.prsToLabel(card: latest, boardLabels: ["board-label"], candidates: [openPR.url]).map(\.url),
                       [openPR.url])
        XCTAssertEqual(PRLabelLogic.effective(board: ["board-label"], card: latest), ["ci-improvements"])
    }

    func testMergedCardBackstopRecheck() async throws {
        let r = try rig(column: .inProgress, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]),
                        columns: Board.projectColumns())
        var clock = Date(timeIntervalSince1970: 1_000_000)
        r.monitor.now = { clock }
        r.thread.prs = [mergedPR]
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1)

        r.thread.prs = [mergedPR, openPR]
        clock += AgentMonitor.mergedRecheckInterval - 1
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1)
        clock += 1
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 2, "Backstop: found without a finish time from T3")
        XCTAssertEqual(role(r), .review, "In Progress moves forward to Review as usual")
    }

    func testMergedCardWithAutoMoveOffStaysInDone() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]),
                        columns: Board.projectColumns())
        r.store.setAutoMove(false, cardID: r.card.id)
        r.thread.prs = [mergedPR, openPR]
        await r.monitor.pollOnce()
        XCTAssertEqual(r.thread.shows, 1)
        XCTAssertEqual(r.store.card(r.card.id)?.agent?.hasOpenPR, true, "The PR is still picked up")
        XCTAssertEqual(role(r), .done)
    }

    func testRecheckMergedRule() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(AgentMonitor.recheckMerged(lastRefresh: nil, finishedAt: nil, now: t))
        XCTAssertFalse(AgentMonitor.recheckMerged(lastRefresh: t, finishedAt: t - 1, now: t + 60))
        XCTAssertTrue(AgentMonitor.recheckMerged(lastRefresh: t, finishedAt: t + 1, now: t + 60))
        XCTAssertTrue(AgentMonitor.recheckMerged(lastRefresh: t, finishedAt: nil, now: t + AgentMonitor.mergedRecheckInterval))
    }

    // MARK: Reading T3's state database

    func testUnsettledThreadIDsFromStateDB() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("claw-t3-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, deleted_at TEXT, payload_json TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads VALUES
              ('unsettled', NULL, '{"settledAt":null,"unsettledAt":"2026-12-01T10:00:00.000Z"}'),
              ('resettled', NULL, '{"settledAt":"2026-12-02T10:00:00.000Z","unsettledAt":"2026-12-01T10:00:00.000Z"}'),
              ('unsettled-after', NULL, '{"settledAt":"2026-12-01T10:00:00.000Z","unsettledAt":"2026-12-02T10:00:00.000Z"}'),
              ('settled', NULL, '{"settledOverride":"settled","settledAt":"2026-12-01T10:00:00.000Z","unsettledAt":null}'),
              ('never', NULL, '{"title":"x"}'),
              ('deleted', '2026-12-03T10:00:00.000Z', '{"unsettledAt":"2026-12-01T10:00:00.000Z"}');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertEqual(T3Unsettled.threadIDs(dbPath: path), ["unsettled", "unsettled-after"])
        XCTAssertEqual(T3Unsettled.threadIDs(dbPath: path + "-missing"), [])
    }
}

private final class UnsettleFake: @unchecked Sendable {
    private let lock = NSLock()
    private var _settled: Bool?
    private var _prs: [PullRequestRef] = []
    private var _shows = 0

    var settled: Bool? { get { lock.withLock { _settled } } set { lock.withLock { _settled = newValue } } }
    var prs: [PullRequestRef] { get { lock.withLock { _prs } } set { lock.withLock { _prs = newValue } } }
    var shows: Int { lock.withLock { _shows } }

    func show(_ id: String) -> T3ThreadSnapshot {
        lock.withLock {
            _shows += 1
            return T3ThreadSnapshot(threadID: id, status: .completed, pendingRequestCount: 0, pullRequests: _prs,
                                    settled: _settled)
        }
    }
}
