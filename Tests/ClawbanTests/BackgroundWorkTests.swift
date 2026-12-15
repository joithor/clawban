import XCTest
@testable import Clawban

@MainActor
final class BackgroundWorkTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-bg-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: Reader (pure)

    private func thread(_ prs: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["id": "t-1", "pullRequests": prs])
        return String(decoding: data, as: UTF8.self)
    }

    private func pr(_ number: Int, state: String = "open", source: String = "created", watch: Bool = true) -> [String: Any] {
        var p: [String: Any] = ["host": "github.com", "repository": "o/r", "number": number, "source": source,
                                "snapshot": ["state": state, "checksState": "pending", "reviewDecision": "review-required"]]
        if watch { p["watch"] = ["startedAt": "2026-12-07T13:44:52.223Z", "headSha": "abc", "passed": true,
                                 "failedChecks": [], "owedChecks": ["Studio AI review"], "wakes": 0] }
        return p
    }

    private func provider(_ tasks: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["id": "pt-1", "status": "idle", "pendingBackgroundTasks": tasks])
        return String(decoding: data, as: UTF8.self)
    }

    func testWatchedPRIsALabel() {
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([pr(25292)]), providerPayloads: []),
                       "Watching PR #25292")
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([pr(1), pr(2, watch: false), pr(3)]),
                                                  providerPayloads: []), "Watching PRs #1, #3")
    }

    func testMergedDismissedOrUnwatchedPRsDontHold() {
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: thread([pr(1, state: "merged")]), providerPayloads: []))
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: thread([pr(1, source: "stack-dismissed")]), providerPayloads: []))
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: thread([pr(1, watch: false)]), providerPayloads: []))
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: thread([]), providerPayloads: []))
        let nullWatch = #"{"pullRequests":[{"number":4,"source":"created","snapshot":{"state":"open"},"watch":null}]}"#
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: nullWatch, providerPayloads: []))
    }

    func testMissingOrBrokenPayloadsAreNil() {
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: []))
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: "not json", providerPayloads: ["{", "[]"]))
        XCTAssertNil(T3BackgroundWork.label(threadID: "mcp:no-such-thread-\(UUID())"))
    }

    func testAwaitedTasksHoldPlainCommandsDont() {
        let plain = provider([["taskId": "a", "kind": "command", "description": "npm run dev"],
                              ["taskId": "b", "kind": "monitor", "description": "tail logs"]])
        XCTAssertNil(T3BackgroundWork.summarize(threadPayload: thread([]), providerPayloads: [plain]))

        let awaited = provider([["taskId": "a", "kind": "command", "description": "npm run dev"],
                                ["taskId": "b", "kind": "command", "description": "  Waiting for CI  ", "awaited": true]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([]), providerPayloads: [awaited]), "Waiting for CI")

        let noDescription = provider([["taskId": "c", "kind": "monitor", "awaited": true]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [noDescription]),
                       T3BackgroundWork.fallbackLabel)
    }

    func testSubagentAndBackgroundTasksHold() {
        let sub = provider([["taskId": "s", "kind": "subagent", "description": "Review the diff"]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [sub]), "Review the diff")
        let bare = provider([["taskId": "s", "kind": "subagent"]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [bare]), "Subagent running")
        let bg = provider([["taskId": "x", "kind": "background_task"]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [bg]), T3BackgroundWork.fallbackLabel)
        // A PR watch wins over a task.
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([pr(9)]), providerPayloads: [sub]), "Watching PR #9")
    }

    func testRunningSubagentsHold() {
        // T3 keeps these in its subagents table, not in pendingBackgroundTasks (which can be empty meanwhile).
        let two = ["Triage findings 11-20", "Triage findings 21-30"]
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([]), providerPayloads: [provider([])],
                                                  runningSubagents: two),
                       "2 subagents: Triage findings 11-20, Triage findings 21-30")
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [], runningSubagents: ["Review"]),
                       "Subagent: Review")
        XCTAssertEqual(T3BackgroundWork.subagentLabel([""]), "Subagent running")
        XCTAssertEqual(T3BackgroundWork.subagentLabel(["", " "]), "2 subagents running")
        XCTAssertNil(T3BackgroundWork.subagentLabel([]))
        // A PR watch still wins; subagents beat a provider task.
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: thread([pr(9)]), providerPayloads: [],
                                                  runningSubagents: two), "Watching PR #9")
        let task = provider([["taskId": "x", "kind": "background_task", "description": "Other"]])
        XCTAssertEqual(T3BackgroundWork.summarize(threadPayload: nil, providerPayloads: [task],
                                                  runningSubagents: ["Review"]), "Subagent: Review")
    }

    func testSubagentsBlockYourTurn() {
        var a = CardAgent(threadID: "t-1", status: .completed)
        XCTAssertTrue(a.finishedAwaitingUser)
        a.backgroundWork = T3BackgroundWork.subagentLabel(["Triage findings 21-30"])
        XCTAssertFalse(a.finishedAwaitingUser, "Still working: not the user's turn")
        XCTAssertTrue(a.isWorking)
    }

    func testLinkRequestCountsAsWaiting() {
        XCTAssertTrue(T3WaitingRequests.types.contains("link_request"))
        let w = T3WaitingRequests.summarize([#"{"type":"link_request","reason":"Open the staging link"}"#])
        XCTAssertEqual(w.title, "Open the staging link")
        XCTAssertEqual(T3WaitingRequests.summarize([#"{"type":"link_request","reason":""}"#]).title, "Link needed")
    }

    // MARK: Model

    func testOldCardAgentJSONWithoutBackgroundWorkDecodes() throws {
        let json = #"{"threadID":"t-1","status":"completed","pendingRequestCount":0,"pullRequests":[],"startedAt":0}"#
        let agent = try JSONDecoder().decode(CardAgent.self, from: Data(json.utf8))
        XCTAssertNil(agent.backgroundWork)
        XCTAssertFalse(agent.isBackgroundWorking)
        XCTAssertEqual(agent.displayState, "Finished")
    }

    func testDisplayStateShowsBackgroundWork() {
        let open = PullRequestRef(number: 7, url: "https://github.com/o/r/pull/7", state: "open")
        var a = CardAgent(threadID: "t", status: .completed, pullRequests: [open])
        XCTAssertEqual(a.displayState, "PR open")
        a.backgroundWork = "Watching PR #7"
        XCTAssertTrue(a.isBackgroundWorking)
        XCTAssertTrue(a.isWorking)
        XCTAssertEqual(a.displayState, "Watching PR #7")
        a.waitingRequest = "Approve?"
        XCTAssertEqual(a.displayState, "Needs input")
        a.waitingRequest = nil
        a.status = .running
        XCTAssertFalse(a.isBackgroundWorking)
        XCTAssertEqual(a.displayState, "Running")
    }

    // MARK: AgentMonitor

    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
    private let openPR = PullRequestRef(number: 25292, url: "https://github.com/o/r/pull/25292", state: "open")

    private func setUp(column: ColumnRole, agent: CardAgent) throws -> (AppStore, AgentMonitor, FakeThread, Card) {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.t3 = project
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: column))
        let card = try XCTUnwrap(store.addCard(title: "Shard handoff", boardID: board.id, columnID: col.id))
        store.setAgent(agent, for: card.id)
        let monitor = AgentMonitor(store: store)
        let fake = FakeThread()
        monitor.showThread = { id in fake.show(id) }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in fake.background }
        monitor.postNotification = { title, _, _, _, _ in fake.notified(title) }
        monitor.sendToThread = { _, _ in }
        return (store, monitor, fake, card)
    }

    private func role(_ store: AppStore, _ card: Card) -> ColumnRole? {
        guard let c = store.card(card.id), let b = store.board(c.boardID) else { return nil }
        return b.columns.first { $0.id == c.columnID }?.role
    }

    func testWatchingPRHoldsCardOutOfReviewUntilDone() async throws {
        let (store, monitor, fake, card) = try setUp(
            column: .inProgress, agent: CardAgent(threadID: "t-1", status: .running, pullRequests: [openPR]))
        fake.status = .running
        fake.prs = [openPR]
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .inProgress)

        // The run ends but T3 keeps watching the PR: not done yet.
        fake.status = .completed
        fake.background = "Watching PR #25292"
        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .inProgress)
        XCTAssertEqual(store.card(card.id)?.agent?.backgroundWork, "Watching PR #25292")
        XCTAssertEqual(store.card(card.id)?.agent?.displayState, "Watching PR #25292")
        XCTAssertEqual(fake.notifications, [], "Finishing never notifies")

        // The watch ends: on to review, with nothing more to say.
        fake.background = nil
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .review)
        XCTAssertEqual(store.card(card.id)?.agent?.displayState, "PR open")
        XCTAssertEqual(fake.notifications, [])
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(fake.notifications.count, 0)
    }

    func testPROpenedMidRunWaitsForTheRunToEnd() async throws {
        let (store, monitor, fake, card) = try setUp(
            column: .inProgress, agent: CardAgent(threadID: "t-1", status: .running, pullRequests: [openPR]))
        fake.status = .running
        fake.prs = [openPR]
        // Recorded as if the PR had just appeared mid-run: still running, so the card stays.
        var noPR = try XCTUnwrap(store.card(card.id)?.agent)
        noPR.pullRequests = []
        store.setAgent(noPR, for: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .inProgress)
        fake.status = .completed
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .review)
        XCTAssertEqual(fake.notifications, [])
    }

    func testCardInReviewStaysWhenWatchingAgain() async throws {
        let (store, monitor, fake, card) = try setUp(
            column: .review, agent: CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]))
        fake.status = .completed
        fake.prs = [openPR]
        fake.background = "Watching PR #25292"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .review)
        XCTAssertEqual(store.card(card.id)?.agent?.displayState, "Watching PR #25292")
        XCTAssertEqual(fake.notifications, [])
    }

    func testMergeWhileHoldingMovesToDoneOnceDone() async throws {
        let (store, monitor, fake, card) = try setUp(
            column: .inProgress, agent: CardAgent(threadID: "t-1", status: .running, pullRequests: [openPR]))
        fake.status = .running
        fake.prs = [openPR]
        await monitor.refresh(cardID: card.id) // the first look is the baseline
        var merged = openPR
        merged.state = "merged"
        fake.status = .completed
        fake.prs = [merged]
        fake.background = "Waiting for deploy"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .inProgress)
        XCTAssertEqual(fake.notifications, [], "A merge doesn't notify")

        fake.background = nil
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(role(store, card), .done)
        XCTAssertEqual(fake.notifications, [])
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(fake.notifications.count, 0)
    }

    // MARK: Mate notifications

    func testMateHearsFinishedAtRunEndAndHoldsPROpenedWhileWatching() {
        var n = MateNotifications()
        let card = UUID()
        var a = CardAgent(threadID: "t", status: .running)
        _ = n.observe(cardID: card, agent: a) // baseline

        a.status = .completed
        a.lastMessage = "PR is up."
        a.pullRequests = [openPR]
        a.backgroundWork = "Watching PR #25292"
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.completed(lastMessage: "PR is up.")],
                       "The run ended: finished is told now; the PR waits for the watch")
        XCTAssertEqual(n.observe(cardID: card, agent: a), [])

        a.backgroundWork = nil
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.prOpened(openPR)], "The watch ending doesn't finish again")
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "Once")

        // Watching again (e.g. after a wake) and done again: the same events aren't repeated.
        a.backgroundWork = "Watching PR #25292"
        XCTAssertEqual(n.observe(cardID: card, agent: a), [])
        a.backgroundWork = nil
        XCTAssertEqual(n.observe(cardID: card, agent: a), [])
    }
}

private final class FakeThread: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: AgentStatus = .running
    private var _prs: [PullRequestRef] = []
    private var _background: String?
    private var _notifications: [String] = []

    var status: AgentStatus { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var prs: [PullRequestRef] { get { lock.withLock { _prs } } set { lock.withLock { _prs = newValue } } }
    var background: String? { get { lock.withLock { _background } } set { lock.withLock { _background = newValue } } }
    var notifications: [String] { lock.withLock { _notifications } }

    func notified(_ title: String) { lock.withLock { _notifications.append(title) } }

    func show(_ id: String) -> T3ThreadSnapshot {
        lock.withLock {
            T3ThreadSnapshot(threadID: id, status: _status, pendingRequestCount: 0, pullRequests: _prs)
        }
    }
}
