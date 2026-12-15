import XCTest
@testable import Clawban

/// Per-card auto-move, sticky manual moves out of Done, and cards entering a column going to its top.
/// Fakes only: no real T3, no live Linear.
@MainActor
final class AutoMoveTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-automove-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
    private let mergedPR = PullRequestRef(number: 7, url: "https://github.com/o/r/pull/7", state: "merged")
    private let openPR = PullRequestRef(number: 7, url: "https://github.com/o/r/pull/7", state: "open")

    private struct Rig {
        let store: AppStore
        let monitor: AgentMonitor
        let thread: ThreadFake
        let board: Board
        let card: Card
    }

    private func rig(column: ColumnRole, agent: CardAgent) throws -> Rig {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.t3 = project
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: column))
        let card = try XCTUnwrap(store.addCard(title: "CI speed", boardID: board.id, columnID: col.id))
        store.setAgent(agent, for: card.id)
        let monitor = AgentMonitor(store: store)
        let thread = ThreadFake()
        monitor.showThread = { id in thread.show(id) }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.postNotification = { _, _, _, _, _ in }
        monitor.sendToThread = { _, _ in }
        monitor.settleThread = { _, _ in }
        monitor.canSettle = { false }
        return Rig(store: store, monitor: monitor, thread: thread, board: board, card: card)
    }

    private func role(_ r: Rig, _ id: UUID? = nil) -> ColumnRole? {
        guard let c = r.store.card(id ?? r.card.id) else { return nil }
        return r.store.board(c.boardID)?.columns.first { $0.id == c.columnID }?.role
    }

    private func column(_ r: Rig, _ role: ColumnRole) throws -> UUID { try XCTUnwrap(r.board.column(for: role)).id }

    /// The user talks to the agent again: it runs, then stops with every PR still merged.
    private func talk(_ r: Rig) async {
        r.thread.status = .running
        await r.monitor.refresh(cardID: r.card.id)
        r.thread.status = .completed
        await r.monitor.refresh(cardID: r.card.id)
    }

    // MARK: Auto-move

    func testTransitionsSkipCardsWithAutoMoveOff() async throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]))
        r.store.setAutoMove(false, cardID: r.card.id)
        r.thread.prs = [mergedPR]
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .review, "Merged, but auto-move is off for this card")
        XCTAssertNil(r.store.card(r.card.id)?.autoMoveOffByMove)

        // Running doesn't pull it into In Progress either.
        r.store.moveCard(r.card.id, toColumn: try column(r, .todo), byUser: true)
        r.thread.status = .running
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .todo)
    }

    func testAutoMoveOnByDefault() async throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]))
        XCTAssertTrue(try XCTUnwrap(r.store.card(r.card.id)).movesWithAgent)
        r.thread.prs = [mergedPR]
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(role(r), .done)
    }

    func testUserMoveOutOfDoneSticks() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]))
        r.thread.prs = [mergedPR]
        r.store.moveCard(r.card.id, toColumn: try column(r, .inProgress), byUser: true)
        let card = try XCTUnwrap(r.store.card(r.card.id))
        XCTAssertEqual(card.autoMove, false)
        XCTAssertEqual(card.autoMoveOffByMove, true)

        await talk(r)
        XCTAssertEqual(role(r), .inProgress, "Not pulled back to Done")

        // Turning it back on resumes auto-move (and clears the hint).
        r.store.setAutoMove(true, cardID: r.card.id)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove)
        XCTAssertNil(r.store.card(r.card.id)?.autoMoveOffByMove)
        await talk(r)
        XCTAssertEqual(role(r), .done)
    }

    func testWithoutStickyFlagCardReturnsToDone() async throws {
        // Today's behaviour for non-user moves: the agent pulls it back to Done.
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]))
        r.thread.prs = [mergedPR]
        r.store.moveCard(r.card.id, toRole: .inProgress)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove)
        await talk(r)
        XCTAssertEqual(role(r), .done)
    }

    func testUserMovesThatDontLeaveDoneKeepAutoMove() throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]))
        r.store.moveCard(r.card.id, toColumn: try column(r, .inProgress), byUser: true)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove, "Only leaving Done/Canceled turns it off")
        r.store.moveCard(r.card.id, toColumn: try column(r, .done), byUser: true)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove)

        // A card without an agent: nothing to stop.
        let plain = try XCTUnwrap(r.store.addCard(title: "Plain", boardID: r.board.id, columnID: try column(r, .done)))
        r.store.moveCard(plain.id, toColumn: try column(r, .todo), byUser: true)
        XCTAssertNil(r.store.card(plain.id)?.autoMove)
    }

    func testMCPMoveOutOfDoneKeepsAutoMoveAndAutoMoveArg() async throws {
        let r = try rig(column: .done, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]))
        let router = ToolRouter(store: r.store, linear: nil, agents: nil)
        let moved = await router.call(name: "clawban_update_card", arguments: ["card": r.card.id.uuidString, "column": "In Progress"],
                                      context: ToolContext(t3ThreadID: nil))
        XCTAssertFalse(moved.isError, moved.text)
        XCTAssertEqual(role(r), .inProgress)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove, "MCP moves aren't the user's")
        XCTAssertEqual((moved.data as? [String: Any])?["auto_move"] as? Bool, true)

        let off = await router.call(name: "clawban_update_card", arguments: ["card": r.card.id.uuidString, "auto_move": false],
                                    context: ToolContext(t3ThreadID: nil))
        XCTAssertFalse(off.isError, off.text)
        XCTAssertEqual(r.store.card(r.card.id)?.autoMove, false)
        XCTAssertEqual((off.data as? [String: Any])?["auto_move"] as? Bool, false)

        let on = await router.call(name: "clawban_update_card", arguments: ["card": r.card.id.uuidString, "auto_move": true],
                                   context: ToolContext(t3ThreadID: nil))
        XCTAssertFalse(on.isError, on.text)
        XCTAssertNil(r.store.card(r.card.id)?.autoMove)
    }

    func testOldCardJSONDecodes() throws {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "B", columns: Board.projectColumns()))
        let card = try XCTUnwrap(store.addCard(title: "Old", boardID: board.id, columnID: board.columns[0].id))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(card)) as? [String: Any])
        XCTAssertNil(json["autoMove"])
        json.removeValue(forKey: "autoMoveOffByMove")
        let decoded = try AppStore.decoder.decode(Card.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.autoMove)
        XCTAssertTrue(decoded.movesWithAgent)
    }

    // MARK: Column order: entering a column goes to the top

    private func topTitle(_ store: AppStore, _ boardID: UUID, _ columnID: UUID) -> String? {
        store.cards(in: boardID, column: columnID).first?.title
    }

    func testUserMoveGoesToTopAndSameColumnReorderKeepsOrder() throws {
        let r = try rig(column: .todo, agent: CardAgent(threadID: "t-1", status: .completed))
        let review = try column(r, .review)
        let a = try XCTUnwrap(r.store.addCard(title: "A", boardID: r.board.id, columnID: review))
        let b = try XCTUnwrap(r.store.addCard(title: "B", boardID: r.board.id, columnID: review))
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["A", "B"])

        // Without a drop position (e.g. "Move to"), it lands on top: the latest arrival first.
        r.store.moveCard(r.card.id, toColumn: review, byUser: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["CI speed", "A", "B"])

        // Drag and drop into another column keeps the drop position.
        let todo = try column(r, .todo)
        r.store.moveCard(r.card.id, toColumn: todo, byUser: true)
        r.store.moveCard(r.card.id, toColumn: review, before: b.id, byUser: true, dropped: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["A", "CI speed", "B"])
        r.store.moveCard(r.card.id, toColumn: todo, byUser: true)
        r.store.moveCard(r.card.id, toColumn: review, before: nil, byUser: true, dropped: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["A", "B", "CI speed"])
        r.store.moveCard(r.card.id, toColumn: todo, byUser: true)
        r.store.moveCard(r.card.id, toColumn: review, byUser: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["CI speed", "A", "B"])

        // Reordering within the column keeps the manual order.
        r.store.moveCard(r.card.id, toColumn: review, before: nil, byUser: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["A", "B", "CI speed"])
        r.store.moveCard(b.id, toColumn: review, before: a.id, byUser: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["B", "A", "CI speed"])

        // Context-menu "Move to" (no position) and the card panel's status: top as well.
        r.store.moveCard(a.id, toColumn: try column(r, .done), byUser: true)
        r.store.moveCard(b.id, toColumn: try column(r, .done), byUser: true)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: try column(r, .done)).map(\.title), ["B", "A"])

        // A column change through updateCard goes to the top too.
        var c = try XCTUnwrap(r.store.card(r.card.id))
        c.columnID = try column(r, .done)
        r.store.updateCard(c)
        XCTAssertEqual(topTitle(r.store, r.board.id, try column(r, .done)), "CI speed")
    }

    func testAutoMoveGoesToTop() async throws {
        let r = try rig(column: .review, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]))
        let done = try column(r, .done)
        for t in ["Old 1", "Old 2"] { _ = r.store.addCard(title: t, boardID: r.board.id, columnID: done) }
        r.thread.prs = [mergedPR]
        await r.monitor.refresh(cardID: r.card.id)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: done).map(\.title), ["CI speed", "Old 1", "Old 2"])
    }

    func testMCPMoveGoesToTop() async throws {
        let r = try rig(column: .todo, agent: CardAgent(threadID: "t-1", status: .completed))
        let review = try column(r, .review)
        _ = r.store.addCard(title: "Old", boardID: r.board.id, columnID: review)
        let router = ToolRouter(store: r.store, linear: nil, agents: nil)
        let moved = await router.call(name: "clawban_update_card", arguments: ["card": r.card.id.uuidString, "column": "In Review"],
                                      context: ToolContext(t3ThreadID: nil))
        XCTAssertFalse(moved.isError, moved.text)
        XCTAssertEqual(r.store.cards(in: r.board.id, column: review).map(\.title), ["CI speed", "Old"])
    }

    // MARK: Linear pull

    private let states = [
        LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: "#aaaaaa"),
        LinearState(id: "s-prog", name: "In Progress", type: "started", position: 2, color: "#ffcc00"),
        LinearState(id: "s-done", name: "Done", type: "completed", position: 4, color: "#5e6ad2"),
    ]

    private func issue(_ id: String, state: String, updated: String, sortOrder: Double) -> LinearIssue {
        let json = """
        {"id":"\(id)","identifier":"ENG-\(id)","title":"Issue \(id)","description":null,"priority":0,
         "url":"https://linear.app/acme/issue/ENG-\(id)/x","updatedAt":"\(updated)","dueDate":null,
         "sortOrder":\(sortOrder),"archivedAt":null,"state":{"id":"\(state)"},"project":null,"labels":{"nodes":[]}}
        """
        return try! JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
    }

    func testLinearPullMovesToTopAndKeepsAutoMove() throws {
        let store = AppStore(fileURL: fileURL)
        let sync = LinearSync(store: store)
        let added = store.addBoard(Board(name: "Eng", columns: [],
                                         linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")))
        sync.reconcileColumns(boardID: added.id, states: states)
        let board = try XCTUnwrap(store.board(added.id))
        let prog = board.columns[1].id
        sync.pull(boardID: board.id, issues: [
            issue("1", state: "s-done", updated: "2026-12-01T10:00:00.000Z", sortOrder: -500),
            issue("2", state: "s-prog", updated: "2026-12-01T10:00:00.000Z", sortOrder: -1000),
            issue("3", state: "s-prog", updated: "2026-12-01T10:00:00.000Z", sortOrder: 50),
        ])
        let one = try XCTUnwrap(store.cards(in: board.id).first { $0.linear?.identifier == "ENG-1" })
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [mergedPR]), for: one.id)

        // Linear moves ENG-1 back to In Progress: top of the column, and auto-move stays on.
        sync.pull(boardID: board.id, issues: [
            issue("1", state: "s-prog", updated: "2026-12-02T10:00:00.000Z", sortOrder: 9999),
            issue("2", state: "s-prog", updated: "2026-12-01T10:00:00.000Z", sortOrder: -1000),
            issue("3", state: "s-prog", updated: "2026-12-01T10:00:00.000Z", sortOrder: 50),
        ])
        XCTAssertEqual(store.cards(in: board.id, column: prog).map { $0.linear?.identifier }, ["ENG-1", "ENG-2", "ENG-3"])
        XCTAssertNil(store.card(one.id)?.autoMove, "Linear pulls aren't the user's moves")
    }

    func testMoveToReviewOnFinishWithoutPR() async throws {
        // Default off: finishing without a PR leaves the card in In Progress.
        let off = try rig(column: .inProgress, agent: CardAgent(threadID: "t-1", status: .running))
        off.thread.status = .completed
        await off.monitor.refresh(cardID: off.card.id)
        XCTAssertEqual(role(off), .inProgress)

        // Opt-in on board: finishing cleanly without a PR advances In Progress -> In Review.
        let on = try rig(column: .inProgress, agent: CardAgent(threadID: "t-2", status: .running))
        var b = try XCTUnwrap(on.store.board(on.board.id))
        b.t3?.moveToReviewOnFinish = true
        on.store.updateBoard(b)
        on.thread.status = .completed
        await on.monitor.refresh(cardID: on.card.id)
        XCTAssertEqual(role(on), .review)

        // Failed runs stay in In Progress.
        let failed = try rig(column: .inProgress, agent: CardAgent(threadID: "t-3", status: .running))
        var fb = try XCTUnwrap(failed.store.board(failed.board.id))
        fb.t3?.moveToReviewOnFinish = true
        failed.store.updateBoard(fb)
        failed.thread.status = .failed
        await failed.monitor.refresh(cardID: failed.card.id)
        XCTAssertEqual(role(failed), .inProgress)
    }
}

private final class ThreadFake: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: AgentStatus = .completed
    private var _prs: [PullRequestRef] = []

    var status: AgentStatus { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var prs: [PullRequestRef] { get { lock.withLock { _prs } } set { lock.withLock { _prs = newValue } } }

    func show(_ id: String) -> T3ThreadSnapshot {
        lock.withLock { T3ThreadSnapshot(threadID: id, status: _status, pendingRequestCount: 0, pullRequests: _prs) }
    }
}
