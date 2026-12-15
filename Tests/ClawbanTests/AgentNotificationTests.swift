import XCTest
@testable import Clawban

/// macOS notifications about card agents: on observed transitions only, hands-off cards included.
@MainActor
final class AgentNotificationTests: XCTestCase {
    private var fileURL: URL!
    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
    private let openPR = PullRequestRef(number: 42, url: "https://github.com/o/r/pull/42", state: "open")

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-notify-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private final class Recorder {
        var posted: [(title: String, body: String, cardID: UUID)] = []
        var titles: [String] { posted.map(\.title) }
        var mateMessages = 0
        var mateTexts: [String] = []
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
    }

    private final class Thread: @unchecked Sendable {
        private let lock = NSLock()
        private var _snap = T3ThreadSnapshot(threadID: "t-1", status: .running, pendingRequestCount: 0, pullRequests: [])
        var snap: T3ThreadSnapshot { get { lock.withLock { _snap } } set { lock.withLock { _snap = newValue } } }
    }

    private func setUp(handsOff: Bool, status: AgentStatus = .running)
        throws -> (AppStore, AgentMonitor, Thread, Recorder, Card) {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Work", columns: Board.projectColumns())
        b.t3 = project
        b.mate = MateLink(threadID: "mate-1")
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: .inProgress))
        var card = try XCTUnwrap(store.addCard(title: "Fix the export", boardID: board.id, columnID: col.id))
        card.mateHandsOff = handsOff ? true : nil
        store.updateCard(card)
        store.setAgent(CardAgent(threadID: "t-1", status: status), for: card.id)

        let monitor = AgentMonitor(store: store)
        let thread = Thread()
        thread.snap.status = status
        let rec = Recorder()
        monitor.showThread = { _ in thread.snap }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.failureDetail = { _ in nil }
        monitor.canRetitle = { false }
        monitor.mateBatchDelay = .milliseconds(1)
        monitor.postNotification = { title, body, _, cardID, _ in rec.posted.append((title, body, cardID)) }
        monitor.sendToThread = { _, text in await MainActor.run { rec.mateMessages += 1; rec.mateTexts.append(text) } }
        return (store, monitor, thread, rec, try XCTUnwrap(store.card(card.id)))
    }

    func testFinishNotifiesOnce() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: false)
        await monitor.refresh(cardID: card.id) // baseline
        XCTAssertEqual(rec.titles, [])

        thread.snap.status = .completed
        thread.snap.lastAssistantMessage = "Done — have a look."
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "A finish alone never notifies; only an explicit request for input does")

        thread.snap.status = .running
        await monitor.refresh(cardID: card.id)
        thread.snap.status = .waiting
        thread.snap.lastAssistantMessage = "Which table?"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "A waiting run status alone (subagents, background work) isn't a request for the user")

        thread.snap.status = .running
        await monitor.refresh(cardID: card.id)
        monitor.waitingRequests = { _ in .init(count: 1, title: "Which schema?") }
        thread.snap.status = .waiting
        thread.snap.lastAssistantMessage = "Which schema?"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, ["Agent needs your input"])
        XCTAssertEqual(rec.posted.first?.body, "Fix the export — Which schema?", "Says what the agent asked")
        XCTAssertEqual(rec.posted.first?.cardID, card.id, "Clicking opens the card")

        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, ["Agent needs your input"], "Once")
    }

    // MARK: PR ready / failing

    private func details(checks: PRChecks, draft: Bool = false, review: PRReview = .reviewRequired,
                         state: String = "open") -> PRDetails {
        PRDetails(url: openPR.url, number: 42, title: "Fix export", state: state, isDraft: draft, review: review, checks: checks)
    }

    func testPRTransitions() {
        let pending = details(checks: .pending), green = details(checks: .passing), red = details(checks: .failing)
        XCTAssertEqual(PRTransition.between(old: pending, new: green, baseline: false), .ready)
        XCTAssertEqual(PRTransition.between(old: nil, new: green, baseline: false), .ready, "A PR new to us")
        XCTAssertNil(PRTransition.between(old: nil, new: green, baseline: true), "Already green before launch")
        XCTAssertNil(PRTransition.between(old: green, new: details(checks: .passing, review: .approved), baseline: false),
                     "Still ready")
        XCTAssertNil(PRTransition.between(old: pending, new: details(checks: .passing, draft: true), baseline: false))
        XCTAssertNil(PRTransition.between(old: pending, new: details(checks: .passing, review: .changesRequested),
                                          baseline: false))
        XCTAssertNil(PRTransition.between(old: pending, new: details(checks: .passing, review: .approved), baseline: false),
                     "Already reviewed: not waiting for review")
        XCTAssertNil(PRTransition.between(old: green, new: details(checks: .passing, state: "merged"), baseline: false))
        XCTAssertEqual(PRTransition.between(old: green, new: red, baseline: false), .checksFailing)
        XCTAssertNil(PRTransition.between(old: red, new: red, baseline: false))
        XCTAssertEqual(PRTransition.between(old: red, new: green, baseline: false), .ready, "Fixed, green again")
        XCTAssertNil(PRTransition.between(old: nil, new: red, baseline: true))
    }

    func testGreenPRNotifiesTheUserAndTheMate() async throws {
        let (store, monitor, _, rec, card) = try setUp(handsOff: false)
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]), for: card.id)
        monitor.readySettle = 0
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        monitor.prs.seed([details(checks: .passing)])
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, ["PR ready for review"])
        XCTAssertEqual(rec.posted.first?.body, "Fix the export — #42 Fix export")
        XCTAssertEqual(rec.posted.first?.cardID, card.id)
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.mateMessages, 1)
        XCTAssertTrue(rec.mateTexts[0].contains("PR #42 \"Fix export\" is green and ready for review"), rec.mateTexts[0])
        XCTAssertTrue(rec.mateTexts[0].contains("don't notify them about it again"))
    }

    func testGreenPRWhileTheAgentIsStillWorkingWaitsForItToStop() async throws {
        let (store, monitor, thread, rec, card) = try setUp(handsOff: false)
        monitor.readySettle = 0
        store.setAgent(CardAgent(threadID: "t-1", status: .running, pullRequests: [openPR]), for: card.id)
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        monitor.prs.seed([details(checks: .passing)])
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, [], "The agent is still working")
        await monitor.refresh(cardID: card.id) // baseline
        thread.snap.status = .completed
        thread.snap.pullRequests = [openPR]
        await monitor.refresh(cardID: card.id)
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, ["PR ready for review"], "Told once it stopped")
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, ["PR ready for review"], "Once")
    }

    func testGreenPRMustStayGreenBeforeItIsAnnounced() async throws {
        // Right after a push GitHub briefly shows only the first checks, all green, before the rest register.
        let (store, monitor, _, rec, card) = try setUp(handsOff: false)
        let clock = Box(Date(timeIntervalSince1970: 1_000))
        monitor.now = { clock.value }
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]), for: card.id)
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        monitor.prs.seed([details(checks: .passing)])
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, [], "Too soon")
        clock.value += 60
        monitor.prDetailsChanged(old: details(checks: .passing), new: details(checks: .pending))
        monitor.prs.seed([details(checks: .pending)])
        clock.value += 200
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, [], "More checks registered: not ready")
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        monitor.prs.seed([details(checks: .passing)])
        clock.value += 130
        monitor.announceSettledReady()
        XCTAssertEqual(rec.titles, ["PR ready for review"])
    }

    func testHandsOffGreenPRNotifiesOnlyTheUser() async throws {
        let (store, monitor, _, rec, card) = try setUp(handsOff: true)
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]), for: card.id)
        monitor.readySettle = 0
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        monitor.prs.seed([details(checks: .passing)])
        monitor.announceSettledReady()
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.titles, ["PR ready for review"])
        XCTAssertEqual(rec.mateMessages, 0)
    }

    func testFailingChecksTellOnlyTheMate() async throws {
        let (store, monitor, _, rec, card) = try setUp(handsOff: false)
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [openPR]), for: card.id)
        monitor.prDetailsChanged(old: details(checks: .passing), new: details(checks: .failing))
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.titles, [], "Failures stay off the user's notifications")
        XCTAssertEqual(rec.mateMessages, 1)
        XCTAssertTrue(rec.mateTexts[0].contains("has failing checks"), rec.mateTexts[0])
    }

    func testPRNotOnAnyCardIsIgnored() async throws {
        let (_, monitor, _, rec, _) = try setUp(handsOff: false)
        monitor.prDetailsChanged(old: details(checks: .pending), new: details(checks: .passing))
        XCTAssertEqual(rec.titles, [])
    }

    func testHandsOffFinishNotifiesTheUserNotTheMate() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: true)
        await monitor.refresh(cardID: card.id)
        thread.snap.pullRequests = [openPR] // opened mid-run: told when the run ends
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [])

        thread.snap.status = .completed
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "A finish never notifies")
        // A refresh that sees a new PR must never reach gh or GitHub: fetching and labelling are off in tests.
        XCTAssertFalse(monitor.prs.isLive)
        XCTAssertEqual(monitor.prs.requestCount, 0)
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.mateMessages, 0, "Hands-off: the mate hears nothing")
    }

    func testFinishWhileWatchingNotifiesWhenTheRunEndsNotWhenTheWatchEnds() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: false)
        let watching = Box<String?>("Watching PR #42")
        monitor.backgroundWork = { _ in watching.value }
        await monitor.refresh(cardID: card.id) // baseline: running

        thread.snap.status = .completed
        thread.snap.pullRequests = [openPR]
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [])

        await monitor.refresh(cardID: card.id)
        watching.value = nil // T3 stops watching
        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles.count, 0, "The watch ending isn't a notification")

        var merged = openPR
        merged.state = "merged"
        thread.snap.pullRequests = [merged]
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "A merge doesn't notify")
    }

    func testSeenAtLaunchWhileWatchingIsSilentWhenTheWatchEnds() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: false, status: .completed)
        let watching = Box<String?>("Watching PR #42")
        monitor.backgroundWork = { _ in watching.value }
        thread.snap.status = .completed
        await monitor.refresh(cardID: card.id) // baseline: already watching
        watching.value = nil
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [])
    }

    func testHandsOffNeedsInputAndMergeNotify() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: true)
        await monitor.refresh(cardID: card.id)
        monitor.waitingRequests = { _ in .init(count: 1, title: "Which table?") }
        thread.snap.status = .waiting
        thread.snap.lastAssistantMessage = "Which table?"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, ["Agent needs your input"])
        monitor.waitingRequests = { _ in nil }

        thread.snap.status = .completed
        thread.snap.pullRequests = [openPR]
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, ["Agent needs your input"], "Answered in T3 and finished: not a run ending we saw")

        var merged = openPR
        merged.state = "merged"
        thread.snap.pullRequests = [merged]
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, ["Agent needs your input"], "A merge doesn't notify")
    }

    func testNothingChangedOrAlreadyFinishedAtLaunchIsSilent() async throws {
        // The store still says running (the app was quit mid-run); T3 says it finished meanwhile.
        let (_, monitor, thread, rec, card) = try setUp(handsOff: false)
        thread.snap.status = .completed
        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "The first look after launch is only the baseline")

        let (_, quiet, _, rec2, card2) = try setUp(handsOff: true, status: .running)
        await quiet.refresh(cardID: card2.id)
        await quiet.refresh(cardID: card2.id)
        await quiet.refresh(cardID: card2.id)
        XCTAssertEqual(rec2.titles, [], "Still running")
    }

    func testFailedNotifiesCancelledDoesNot() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: true)
        await monitor.refresh(cardID: card.id)
        thread.snap.status = .cancelled
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "Stopped by the user")

        thread.snap.status = .running
        thread.snap.lastAssistantMessage = "retrying"
        await monitor.refresh(cardID: card.id)
        thread.snap.status = .failed
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(rec.titles, [], "Failures stay on the board")
    }

    func testApprovalRequestIsNamedOnTheCardAndInTheNotification() async throws {
        let (store, monitor, thread, rec, card) = try setUp(handsOff: false)
        await monitor.refresh(cardID: card.id) // baseline
        monitor.waitingRequests = { _ in .init(count: 1, title: "Approve: rm -rf build", kind: .approval) }
        thread.snap.status = .waiting
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.waitingKind, .approval)
        XCTAssertEqual(store.card(card.id)?.agent?.waitingRequest, "Approve: rm -rf build")
        XCTAssertEqual(rec.titles, ["Agent needs your approval"])
        XCTAssertEqual(rec.posted.first?.body, "Fix the export — Approve: rm -rf build")

        monitor.waitingRequests = { _ in nil }
        thread.snap.status = .running
        await monitor.refresh(cardID: card.id)
        XCTAssertNil(store.card(card.id)?.agent?.waitingKind, "Cleared once answered")
    }

    func testOneNotificationPerFinish() {
        let merged = PullRequestRef(number: 7, url: "u7", state: "merged")
        let done = CardAgent(threadID: "t", status: .completed, pullRequests: [merged])
        let titles = { (events: [MateEvent], agent: CardAgent) in
            MateNotifications.userNotifications(for: events, agent: agent).map(\.title)
        }
        XCTAssertEqual(titles([.prMerged(merged), .completed(lastMessage: nil)], done), [])
        XCTAssertEqual(titles([.completed(lastMessage: nil)], done), [])
        XCTAssertEqual(titles([.failed(message: "boom", fix: "x")], done), [])
        var asking = done
        asking.waitingRequest = "Which table?"
        XCTAssertEqual(titles([.needsInput(lastMessage: "Which table?")], asking), ["Agent needs your input"])
        XCTAssertEqual(titles([.needsInput(lastMessage: "Which table?")], done), [], "No open request: not for the user")
        XCTAssertEqual(titles([.stopped(.interrupted)], CardAgent(threadID: "t", status: .interrupted)), [])
        XCTAssertEqual(titles([.stopped(.missing)], CardAgent(threadID: "t", status: .missing)), [])
        XCTAssertEqual(titles([], done), [])
    }

    // MARK: Failures

    private let branchExists = "Workspace preparation failed during provision worktree: Git command failed in "
        + "GitVcsDriver.createWorktree.createBranch (/repo): git worktree add failed (branch_already_exists)"

    private func failure(at seconds: TimeInterval) -> T3Failures.Failure {
        T3Failures.Failure(title: "Workspace preparation failed", message: branchExists,
                           code: "workspace_preparation_failed", errorClass: "validation_error",
                           failedAt: Date(timeIntervalSince1970: seconds))
    }

    func testFailureIsRecordedAndToldOnceWithTheErrorAndAFix() async throws {
        let (store, monitor, thread, rec, card) = try setUp(handsOff: false)
        let detail = Box<T3Failures.Failure?>(failure(at: 1000))
        monitor.failureDetail = { _ in detail.value }
        await monitor.refresh(cardID: card.id) // baseline: running
        thread.snap.status = .failed
        await monitor.refresh(cardID: card.id)

        let agent = try XCTUnwrap(store.card(card.id)?.agent)
        XCTAssertEqual(agent.failure, branchExists)
        XCTAssertEqual(agent.failedAt, Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(rec.titles, [], "Failures reach the mate and the board, not a macOS notification")
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.mateMessages, 1)
        let text = try XCTUnwrap(rec.mateTexts.first)
        XCTAssertTrue(text.contains("agent failed"), text)
        XCTAssertTrue(text.contains("(branch_already_exists)"), text)
        XCTAssertTrue(text.contains("Suggested fix: A git branch with this name already exists"), text)
        XCTAssertTrue(text.contains("Retry in T3"), text)
        let board = try XCTUnwrap(store.board(card.boardID))
        let failedCard = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(store.agentGroup(failedCard), .failed)
        XCTAssertEqual(board.cardsNeedingUser(store.cards(in: board.id)).map(\.id), [card.id])

        // Repeated polls don't tell it again.
        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.titles, [])
        XCTAssertEqual(rec.mateMessages, 1)

        // A later failure (retried in T3 between polls) is new.
        detail.value = failure(at: 2000)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.failedAt, Date(timeIntervalSince1970: 2000))

        // Recovery clears it.
        thread.snap.status = .running
        await monitor.refresh(cardID: card.id)
        XCTAssertNil(store.card(card.id)?.agent?.failure)
        XCTAssertNil(store.card(card.id)?.agent?.failedAt)
        XCTAssertNotEqual(store.agentGroup(try XCTUnwrap(store.card(card.id))), .failed)
    }

    func testFailureWithoutDetailsUsesAGenericMessage() async throws {
        let (store, monitor, thread, rec, card) = try setUp(handsOff: false)
        await monitor.refresh(cardID: card.id)
        thread.snap.status = .failed
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.failure, T3Failures.genericMessage)
        XCTAssertNotNil(store.card(card.id)?.agent?.failedAt)
        XCTAssertEqual(rec.titles, [])
    }

    func testStoredFailedStatusWithoutAFailureIsRecordedSilently() async throws {
        let (store, monitor, thread, rec, card) = try setUp(handsOff: false, status: .failed)
        let f = failure(at: 1000)
        monitor.failureDetail = { _ in f }
        thread.snap.status = .failed
        await monitor.refresh(cardID: card.id)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.failure, branchExists)
        XCTAssertEqual(rec.titles, [])
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.mateMessages, 0)
    }

    func testHandsOffFailureIsSilentForTheMate() async throws {
        let (_, monitor, thread, rec, card) = try setUp(handsOff: true)
        let f = failure(at: 1000)
        monitor.failureDetail = { _ in f }
        await monitor.refresh(cardID: card.id)
        thread.snap.status = .failed
        XCTAssertEqual(rec.titles, [])
        XCTAssertEqual(rec.titles, [])
        monitor.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rec.mateMessages, 0)
    }

    func testOldStoreAgentDecodesWithoutAFailure() throws {
        let json = #"{"threadID":"t","status":"failed","pendingRequestCount":0,"pullRequests":[],"startedAt":0}"#
        let agent = try JSONDecoder().decode(CardAgent.self, from: Data(json.utf8))
        XCTAssertEqual(agent.status, .failed)
        XCTAssertNil(agent.failure)
        XCTAssertNil(agent.failedAt)
    }

    func testFailureWording() {
        XCTAssertEqual(T3Failures.describe(failure(at: 0)), branchExists, "T3's title already heads the message")
        XCTAssertEqual(T3Failures.describe(T3Failures.Failure(title: "Provider error", message: "The provider could not start this turn.")),
                       "Provider error: The provider could not start this turn.")
        XCTAssertEqual(T3Failures.describe(nil), T3Failures.genericMessage)
        XCTAssertEqual(T3Failures.summary(branchExists), "Workspace setup failed: branch already exists")
        XCTAssertEqual(T3Failures.summary("Answer delivery not confirmed: T3 Code could not…"), "Answer delivery not confirmed")
        XCTAssertTrue(T3Failures.suggestedFix(branchExists).contains("already exists"))
        XCTAssertEqual(T3Failures.suggestedFix("Provider error: x"), "Check the error, then Retry in T3.")
    }

    // MARK: Duplicate starts

    func testStartIsRefusedWhileTheAgentIsLiveOrStarting() async throws {
        let (store, monitor, thread, _, card) = try setUp(handsOff: false)
        store.setAgent(nil, for: card.id)
        let starts = Box(0)
        monitor.startThread = { _ in
            starts.value += 1
            try await Task.sleep(for: .milliseconds(100))
            return ("t-1", nil)
        }
        thread.snap.status = .running
        let first = Task { await monitor.startAgent(cardID: card.id) }
        try await Task.sleep(for: .milliseconds(20))
        let inFlight = await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(inFlight, "This card's agent is already starting; open it in T3 once it's up.")
        let firstResult = await first.value
        XCTAssertNil(firstResult)
        XCTAssertEqual(starts.value, 1)

        let running = await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(running, "This card's agent is already running; open it in T3.")
        thread.snap.status = .waiting
        await monitor.refresh(cardID: card.id)
        let waiting = await monitor.startAgent(cardID: card.id)
        XCTAssertNotNil(waiting, "Needs input counts as live")
        XCTAssertEqual(starts.value, 1)

        for done in [AgentStatus.completed, .failed, .cancelled] {
            thread.snap.status = done
            await monitor.refresh(cardID: card.id)
            let again = await monitor.startAgent(cardID: card.id)
            XCTAssertNil(again, "\(done): a new start is allowed")
        }
        XCTAssertEqual(starts.value, 4)
    }
}
