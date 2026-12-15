import XCTest
@testable import Clawban

/// `[Clawban]` events from outside the agents' own runs: PR changes no agent is watching, and messages the user
/// typed to an agent themselves. Both go to the board's minion (else its mate).
@MainActor
final class BoardSignalsTests: XCTestCase {
    private var fileURL: URL!
    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
    private let pr = PullRequestRef(number: 42, url: "https://github.com/o/r/pull/42", state: "open")

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-signals-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [(thread: String, text: String)] = []
        var items: [(thread: String, text: String)] { lock.withLock { _items } }
        func add(_ thread: String, _ text: String) { lock.withLock { _items.append((thread, text)) } }
    }

    private final class Messages: @unchecked Sendable {
        private let lock = NSLock()
        private var _latest: [String: T3UserMessages.Message] = [:]
        var latest: [String: T3UserMessages.Message] { get { lock.withLock { _latest } } set { lock.withLock { _latest = newValue } } }
    }

    private func setUp(minion: Bool = true, handsOff: Bool = false, backgroundWork: String? = nil)
        throws -> (AppStore, AgentMonitor, Sent, Messages, Card) {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.t3 = project
        b.mate = MateLink(threadID: "mate-1")
        if minion { b.minion = MateLink(threadID: "minion-1") }
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: .review))
        var card = try XCTUnwrap(store.addCard(title: "Fix the export", boardID: board.id, columnID: col.id))
        card.mateHandsOff = handsOff ? true : nil
        store.updateCard(card)
        var agent = CardAgent(threadID: "t-1", status: .completed, pullRequests: [pr])
        agent.backgroundWork = backgroundWork
        store.setAgent(agent, for: card.id)

        let monitor = AgentMonitor(store: store)
        let sent = Sent(), messages = Messages()
        monitor.mateBatchDelay = .milliseconds(1)
        monitor.postNotification = { _, _, _, _, _ in }
        monitor.sendToThread = { thread, text in sent.add(thread, text) }
        monitor.userMessages = { ids in messages.latest.filter { ids.contains($0.key) } }
        monitor.now = { Date(timeIntervalSince1970: 1_000_000) }
        return (store, monitor, sent, messages, try XCTUnwrap(store.card(card.id)))
    }

    private func details(review: PRReview = .reviewRequired, state: String = "open", queued: Bool = false) -> PRDetails {
        var d = PRDetails(url: pr.url, number: 42, title: "Fix export", state: state, isDraft: false, review: review, checks: .passing)
        d.inMergeQueue = queued
        return d
    }

    private func flush(_ monitor: AgentMonitor) async throws {
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
    }

    // MARK: PR changes

    func testPRChangeKinds() {
        let open = details()
        XCTAssertEqual(PRChange.between(old: nil, new: details(review: .approved)), PRChangeSet(), "First sighting isn't news")
        XCTAssertEqual(PRChange.between(old: open, new: details(review: .approved)).changes, [.approved])
        XCTAssertEqual(PRChange.between(old: details(review: .approved), new: details(review: .approved)), PRChangeSet())
        XCTAssertEqual(PRChange.between(old: open, new: details(review: .changesRequested)).changes, [.changesRequested])
        XCTAssertEqual(PRChange.between(old: open, new: details(queued: true)).changes, [.queued])
        XCTAssertEqual(PRChange.between(old: open, new: details(state: "merged")), PRChangeSet(merged: true))
        XCTAssertEqual(PRChange.between(old: details(state: "merged"), new: details(state: "merged")), PRChangeSet())
        XCTAssertEqual(PRChange.between(old: open, new: details(state: "closed")).changes, [.closed])
        XCTAssertEqual(PRChange.between(old: details(state: "closed"), new: details(state: "closed")), PRChangeSet())
    }

    func testWatchedMatchesTheExactPR() {
        var agent = CardAgent(threadID: "t", status: .completed)
        XCTAssertFalse(PRChange.isWatched(42, by: agent))
        agent.backgroundWork = "Watching PR #42"
        XCTAssertTrue(PRChange.isWatched(42, by: agent))
        XCTAssertFalse(PRChange.isWatched(4, by: agent), "#4 isn't #42")
        agent.backgroundWork = "Watching PRs #7, #42"
        XCTAssertTrue(PRChange.isWatched(42, by: agent))
        agent.backgroundWork = "Waiting on 2 subagents"
        XCTAssertFalse(PRChange.isWatched(42, by: agent))
    }

    func testApprovalGoesToTheMinionWhenNoAgentWatches() async throws {
        let (_, monitor, sent, _, _) = try setUp()
        monitor.prDetailsChanged(old: details(), new: details(review: .approved))
        try await flush(monitor)
        XCTAssertEqual(sent.items.map(\.thread), ["minion-1"])
        XCTAssertTrue(sent.items[0].text.contains("PR #42 \"Fix export\" was approved"), sent.items[0].text)
        XCTAssertTrue(sent.items[0].text.contains("isn't watching"))
    }

    func testChangesRequestedGoToTheMateWithoutAMinion() async throws {
        let (_, monitor, sent, _, _) = try setUp(minion: false)
        monitor.prDetailsChanged(old: details(), new: details(review: .changesRequested))
        try await flush(monitor)
        XCTAssertEqual(sent.items.map(\.thread), ["mate-1"])
        XCTAssertTrue(sent.items[0].text.contains("requested changes on PR #42"), sent.items[0].text)
    }

    func testWatchedPRReviewIsLeftToTheAgent() async throws {
        let (_, monitor, sent, _, _) = try setUp(backgroundWork: "Watching PR #42")
        monitor.prDetailsChanged(old: details(), new: details(review: .approved))
        try await flush(monitor)
        XCTAssertTrue(sent.items.isEmpty)
    }

    func testMergeIsToldOnceEvenWhenWatchedAndT3ReportsItToo() async throws {
        let (_, monitor, sent, _, card) = try setUp(backgroundWork: "Watching PR #42")
        monitor.prDetailsChanged(old: details(), new: details(state: "merged"))
        try await flush(monitor)
        XCTAssertEqual(sent.items.count, 1)
        XCTAssertTrue(sent.items[0].text.contains("PR #42 was merged"), sent.items[0].text)

        // T3 then reports the same merge through the agent's PRs: not told again.
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.failureDetail = { _ in nil }
        monitor.canRetitle = { false }
        monitor.showThread = { [pr] _ in
            T3ThreadSnapshot(threadID: "t-1", status: .completed, pendingRequestCount: 0, pullRequests: [pr])
        }
        await monitor.refresh(cardID: card.id) // baseline
        monitor.showThread = { [pr] _ in
            T3ThreadSnapshot(threadID: "t-1", status: .completed, pendingRequestCount: 0,
                             pullRequests: [PullRequestRef(number: 42, url: pr.url, state: "merged")])
        }
        await monitor.refresh(cardID: card.id)
        try await flush(monitor)
        XCTAssertEqual(sent.items.count, 1, sent.items.map(\.text).joined(separator: "\n"))
    }

    func testHandsOffCardsKeepPRChangesFromTheMinion() async throws {
        let (_, monitor, sent, _, _) = try setUp(handsOff: true)
        monitor.prDetailsChanged(old: details(), new: details(review: .approved))
        try await flush(monitor)
        XCTAssertTrue(sent.items.isEmpty)
    }

    // MARK: The user's own messages

    func testNewMessagesSkipTheFirstLookAndRepeats() {
        var seen: [String: String] = [:]
        let a = T3UserMessages.Message(id: "i-1", text: "use the v2 API")
        XCTAssertTrue(T3UserMessages.newMessages(latest: ["t": a], seen: &seen).isEmpty, "Baseline")
        XCTAssertTrue(T3UserMessages.newMessages(latest: ["t": a], seen: &seen).isEmpty, "Same message")
        let b = T3UserMessages.Message(id: "i-2", text: "actually, skip the migration")
        XCTAssertEqual(T3UserMessages.newMessages(latest: ["t": b], seen: &seen), ["t": b])
        let blank = T3UserMessages.Message(id: "i-3", text: "  ")
        XCTAssertTrue(T3UserMessages.newMessages(latest: ["t": blank], seen: &seen).isEmpty, "Empty (attachments only)")
    }

    func testUserMessageInT3GoesToTheMinion() async throws {
        let (_, monitor, sent, messages, _) = try setUp()
        messages.latest = ["t-1": .init(id: "i-1", text: "old")]
        await monitor.reportUserMessages()
        messages.latest = ["t-1": .init(id: "i-2", text: "Skip the migration, the DB team owns it")]
        await monitor.reportUserMessages()
        await monitor.reportUserMessages()
        try await flush(monitor)
        XCTAssertEqual(sent.items.map(\.thread), ["minion-1"])
        let text = sent.items[0].text
        XCTAssertTrue(text.contains("the user messaged the agent directly (in T3"), text)
        XCTAssertTrue(text.contains("Skip the migration, the DB team owns it"), text)
    }

    func testMessagesInCoordinatorThreadsAreNotWatched() async throws {
        let (store, monitor, sent, messages, card) = try setUp()
        // A card whose agent is the minion itself.
        store.setAgent(CardAgent(threadID: "minion-1", status: .completed), for: card.id)
        messages.latest = ["minion-1": .init(id: "i-1", text: "a")]
        await monitor.reportUserMessages()
        messages.latest = ["minion-1": .init(id: "i-2", text: "b")]
        await monitor.reportUserMessages()
        try await flush(monitor)
        XCTAssertTrue(sent.items.isEmpty)
    }

    func testEventsPromptAndUpdateMentionTheNewSignals() throws {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.mate = MateLink(threadID: "m")
        b.minion = MateLink(threadID: "n")
        let board = store.addBoard(b)
        XCTAssertTrue(MateSession.prompt(for: board, role: .minion).contains(MateSession.outsideSignals))
        XCTAssertTrue(MateSession.prompt(for: board, role: .mate).contains(MateSession.outsideSignals))
        XCTAssertFalse(MateSession.prompt(for: board, role: .mateWithMinion).contains(MateSession.outsideSignals))
        XCTAssertTrue(MateUpdates.message(since: 1, board: board, role: .minion)?.contains("More `[Clawban]` events") == true)
        XCTAssertFalse(MateUpdates.message(since: 1, board: board, role: .mateWithMinion)?.contains("More `[Clawban]` events") ?? false,
                       "It doesn't get the events")
    }
}
