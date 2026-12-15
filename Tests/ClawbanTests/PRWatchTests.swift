import XCTest
@testable import Clawban

/// PRs a board's mate or minion watches (`clawban_watch_pr`): which changes are news, when they're told, the message,
/// the tool, and delivery to the right thread.
@MainActor
final class PRWatchTests: XCTestCase {
    private var fileURL: URL!
    private let url = "https://github.com/o/r/pull/7"

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-prwatch-\(UUID())/store.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func snap(_ state: String = "open", review: PRReview = .reviewRequired, checks: PRChecks = .pending,
                      conflicting: Bool = false, draft: Bool = false, queued: Bool = false) -> PRWatchSnapshot {
        PRWatchSnapshot(state: state, isDraft: draft, review: review, checks: checks, conflicting: conflicting, inMergeQueue: queued)
    }

    private func details(_ state: String = "open", review: PRReview = .reviewRequired, checks: PRChecks = .pending,
                         mergeable: PRMergeable = .mergeable, url: String? = nil) -> PRDetails {
        var d = PRDetails(url: url ?? self.url, number: 7, title: "Mythos excludes", state: state, isDraft: false,
                          review: review, checks: checks)
        d.mergeable = mergeable
        return d
    }

    // MARK: What's news

    func testChanges() {
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap(review: .approved)), [.approved])
        XCTAssertEqual(PRWatches.changes(from: snap(review: .approved), to: snap(review: .approved, checks: .passing)),
                       [.checksPassing, .readyToMerge], "The review already passed; green checks make it mergeable")
        XCTAssertEqual(PRWatches.changes(from: snap(checks: .passing), to: snap(review: .approved, checks: .passing)),
                       [.approved, .readyToMerge], "The user's case: only the review was pending")
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap(checks: .failing)), [.checksFailing])
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap(review: .changesRequested)), [.changesRequested])
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap(conflicting: true)), [.conflicts])
        XCTAssertEqual(PRWatches.changes(from: snap(review: .approved, checks: .passing),
                                         to: snap(review: .approved, checks: .passing, queued: true)), [.queued])
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap("merged")), [.merged])
        XCTAssertEqual(PRWatches.changes(from: snap(), to: snap("closed")), [.closed])
        XCTAssertEqual(PRWatches.changes(from: snap("merged"), to: snap("merged")), [])
        XCTAssertEqual(PRWatches.changes(from: snap(checks: .passing), to: snap(checks: .pending)), [], "A new push isn't news")
        XCTAssertEqual(PRWatches.changes(from: snap(review: .approved, checks: .passing), to: snap(review: .approved, checks: .passing)), [])
    }

    func testFirstSightingTellsOnlyWhatNeedsActing() {
        XCTAssertEqual(PRWatches.changes(from: nil, to: snap()), [], "Still waiting isn't news")
        XCTAssertEqual(PRWatches.changes(from: nil, to: snap(review: .approved, checks: .passing)), [.readyToMerge])
        XCTAssertEqual(PRWatches.changes(from: nil, to: snap(checks: .failing, conflicting: true)), [.checksFailing, .conflicts])
        XCTAssertEqual(PRWatches.changes(from: nil, to: snap("merged")), [.merged])
    }

    func testReadyToMerge() {
        XCTAssertTrue(snap(review: .approved, checks: .passing).isReadyToMerge)
        XCTAssertTrue(snap(review: PRReview.none, checks: PRChecks.none).isReadyToMerge, "No review or checks required")
        XCTAssertFalse(snap(review: .reviewRequired, checks: .passing).isReadyToMerge)
        XCTAssertFalse(snap(review: .approved, checks: .pending).isReadyToMerge)
        XCTAssertFalse(snap(review: .approved, checks: .passing, conflicting: true).isReadyToMerge)
        XCTAssertFalse(snap(review: .approved, checks: .passing, draft: true).isReadyToMerge)
        XCTAssertFalse(snap(review: .approved, checks: .passing, queued: true).isReadyToMerge)
        XCTAssertEqual(PRWatchSnapshot(details(mergeable: .unknown)), PRWatchSnapshot(details(mergeable: .mergeable)),
                       "GitHub's lazy mergeability isn't a change")
    }

    func testCardPRReadyToMergeGoesToTheEventsThread() {
        let approvedPending = details(review: .approved, checks: .pending)
        XCTAssertEqual(PRChange.between(old: approvedPending, new: details(review: .approved, checks: .passing)).changes,
                       [.readyToMerge])
        XCTAssertEqual(PRChange.between(old: details(checks: .passing), new: details(review: .approved, checks: .passing)).changes,
                       [.readyToMerge], "Approved and green at once: one message, not two")
        XCTAssertEqual(PRChange.between(old: approvedPending, new: details(review: .approved, checks: .passing, mergeable: .unknown)).changes,
                       [], "Waits until GitHub knows it merges cleanly")
        let text = MateNotifications.describe(.prChanged(PullRequestRef(number: 7, url: url), title: "T", .readyToMerge))
        XCTAssertTrue(text.contains("ready to merge"), text)
    }

    // MARK: When

    func testIsDue() {
        let t = Date(timeIntervalSince1970: 10_000)
        XCTAssertFalse(PRWatches.isDue(final: false, changedAt: t.addingTimeInterval(-30), now: t, toMate: false, lull: true), "Settling")
        XCTAssertTrue(PRWatches.isDue(final: false, changedAt: t.addingTimeInterval(-100), now: t, toMate: false, lull: false),
                      "The minion doesn't wait for a lull")
        XCTAssertTrue(PRWatches.isDue(final: true, changedAt: t, now: t, toMate: false, lull: true), "A merge goes at once")
        XCTAssertFalse(PRWatches.isDue(final: true, changedAt: t, now: t, toMate: true, lull: false), "Not mid-conversation")
        XCTAssertTrue(PRWatches.isDue(final: false, changedAt: t.addingTimeInterval(-100), now: t, toMate: true, lull: true))
        XCTAssertTrue(PRWatches.isDue(final: false, changedAt: t.addingTimeInterval(-700), now: t, toMate: true, lull: false),
                      "Held at most maxHold")
    }

    // MARK: Message

    func testMessage() {
        let w = PRWatch(url: url, number: 7, threadID: "mate-1", since: .now, why: "tell the user when it's ready to merge")
        let line = PRWatches.line(w, title: "Mythos excludes", changes: [.approved, .readyToMerge],
                                  now: snap(review: .approved, checks: .passing))
        XCTAssertEqual(line, "PR #7 \"Mythos excludes\" (o/r): approved, ready to merge. Now: open · approved · checks passing · "
                       + "no conflicts. https://github.com/o/r/pull/7 (you're watching it to: tell the user when it's ready to merge)")
        let mate = PRWatches.message(lines: [line], toMate: true, anyFinal: false)
        XCTAssertTrue(mate.hasPrefix("[Clawban] Watched PR update: PR #7"), mate)
        XCTAssertTrue(mate.contains("tell them now"), mate)
        XCTAssertTrue(mate.contains("keeps watching"), mate)
        let minion = PRWatches.message(lines: [line, line], toMate: false, anyFinal: true)
        XCTAssertTrue(minion.hasPrefix("[Clawban] Watched PR updates:\n- PR #7"), minion)
        XCTAssertTrue(minion.contains("clawban_tell_mate"), minion)
        XCTAssertTrue(minion.contains("stopped watching"), minion)
    }

    func testCanonicalURL() {
        let known = ["https://github.com/a/b/pull/12", "https://github.com/a/c/pull/13", "https://github.com/a/d/pull/13"]
        XCTAssertEqual(PRWatches.canonicalURL("https://github.com/o/r/pull/7/files#diff", repo: nil, known: []), url)
        XCTAssertEqual(PRWatches.canonicalURL("o/r#7", repo: nil, known: []), url)
        XCTAssertEqual(PRWatches.canonicalURL("7", repo: "o/r", known: []), url)
        XCTAssertEqual(PRWatches.canonicalURL("#12", repo: nil, known: known), "https://github.com/a/b/pull/12")
        XCTAssertNil(PRWatches.canonicalURL("13", repo: nil, known: known), "Two repos have a #13")
        XCTAssertNil(PRWatches.canonicalURL("https://example.com/o/r/pull/7", repo: nil, known: []))
        XCTAssertNil(PRWatches.canonicalURL("soon", repo: nil, known: []))
    }

    // MARK: The tool

    private func board(minion: Bool) -> (AppStore, Board) {
        let store = AppStore(fileURL: fileURL)
        let b = store.addBoard(Board(name: "Security Audit", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "mate-1"), for: b.id)
        if minion { store.setMinion(MateLink(threadID: "minion-1"), for: b.id) }
        return (store, store.board(b.id)!)
    }

    func testWatchToolRegistersListsAndStops() async throws {
        let (store, b) = board(minion: true)
        let monitor = AgentMonitor(store: store)
        monitor.prs.seed([details(checks: .passing)])
        let r = ToolRouter(store: store, linear: nil, agents: monitor)
        let mate = ToolContext(t3ThreadID: "mate-1")

        let res = await r.call(name: "clawban_watch_pr", arguments: ["pr": url, "why": "tell the user when it's ready to merge"],
                               context: mate)
        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(res.text.contains("Watching PR #7"), res.text)
        XCTAssertTrue(res.text.contains("open · review pending · checks passing"), res.text)
        let w = try XCTUnwrap(store.board(b.id)?.prWatches.first)
        XCTAssertEqual(w.threadID, "mate-1", "The mate that asked hears about it, not the minion")
        XCTAssertEqual(w.lastReported, PRWatchSnapshot(details(checks: .passing)), "Today's state is the baseline")

        let list = await r.call(name: "clawban_watch_pr", arguments: [:], context: mate)
        XCTAssertTrue(list.text.contains("watching 1 PR"), list.text)
        let minionList = await r.call(name: "clawban_watch_pr", arguments: [:], context: ToolContext(t3ThreadID: "minion-1"))
        XCTAssertTrue(minionList.text.contains("aren't watching"), minionList.text)

        let stop = await r.call(name: "clawban_watch_pr", arguments: ["pr": "o/r#7", "stop": true], context: mate)
        XCTAssertTrue(stop.text.contains("Stopped watching PR #7"), stop.text)
        XCTAssertEqual(store.board(b.id)?.prWatches, [])
    }

    func testWatchToolRefusals() async {
        let (store, _) = board(minion: false)
        let monitor = AgentMonitor(store: store)
        monitor.prs.seed([details("merged")])
        let r = ToolRouter(store: store, linear: nil, agents: monitor)
        let agent = await r.call(name: "clawban_watch_pr", arguments: ["pr": url, "board": "Security Audit"],
                                 context: ToolContext(t3ThreadID: "some-card-agent"))
        XCTAssertTrue(agent.isError, "Only the mate or minion")
        let vague = await r.call(name: "clawban_watch_pr", arguments: ["pr": "99"], context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertTrue(vague.isError, vague.text)
        let merged = await r.call(name: "clawban_watch_pr", arguments: ["pr": url], context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertFalse(merged.isError, merged.text)
        XCTAssertTrue(merged.text.contains("already merged"), merged.text)
        XCTAssertEqual(store.board(store.boards[0].id)?.prWatches, [])
    }

    // MARK: Delivery

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [(String, String)] = []
        var sent: [(String, String)] { lock.withLock { _sent } }
        func add(_ t: String, _ m: String) { lock.withLock { _sent.append((t, m)) } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    }

    private func monitor(_ store: AppStore, sink: Sink, clock: Clock, mateBusy: @escaping @Sendable () -> Bool) -> AgentMonitor {
        let m = AgentMonitor(store: store)
        m.now = { clock.now }
        m.canMessageThreads = { true }
        m.sendToThread = { sink.add($0, $1) }
        m.latestRun = { _ in mateBusy() ? .init(active: true, endedAt: nil) : .init(active: false, endedAt: .distantPast) }
        return m
    }

    /// The user's case: the mate promised to say when the PR could merge; only the review was pending.
    func testMateHearsWhenItsWatchedPRIsReadyToMerge() async throws {
        let (store, b) = board(minion: true)
        let sink = Sink(), clock = Clock()
        let busy = Box(false)
        let m = monitor(store, sink: sink, clock: clock, mateBusy: { busy.value })
        let before = details(checks: .passing)
        store.updatePRWatches(boardID: b.id) {
            $0.append(PRWatch(url: url, number: 7, threadID: "mate-1", since: clock.now, why: nil, lastReported: PRWatchSnapshot(before)))
        }
        let after = details(review: .approved, checks: .passing)
        m.prs.seed([after])
        m.prDetailsChanged(old: before, new: after)

        await m.deliverWatchedPRs()
        XCTAssertTrue(sink.sent.isEmpty, "Settling first")

        clock.now += 100
        busy.value = true
        await m.deliverWatchedPRs()
        XCTAssertTrue(sink.sent.isEmpty, "The user is mid-conversation with the mate")

        busy.value = false
        await m.deliverWatchedPRs()
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(sink.sent.first?.0, "mate-1", "The mate that watches it, not the board's minion")
        let text = try XCTUnwrap(sink.sent.first?.1)
        XCTAssertTrue(text.contains("PR #7 \"Mythos excludes\" (o/r): approved, ready to merge"), text)
        XCTAssertEqual(store.board(b.id)?.prWatches.first?.lastReported, PRWatchSnapshot(after))

        await m.deliverWatchedPRs()
        XCTAssertEqual(sink.sent.count, 1, "Told once")

        let merged = details("merged", review: .approved, checks: .passing)
        m.prs.seed([merged])
        m.prDetailsChanged(old: after, new: merged)
        await m.deliverWatchedPRs()
        XCTAssertEqual(sink.sent.count, 2, "A merge goes at once")
        XCTAssertTrue(sink.sent[1].1.contains("PR #7 \"Mythos excludes\" (o/r): merged"), sink.sent[1].1)
        XCTAssertEqual(store.board(b.id)?.prWatches, [], "Done watching")
    }

    func testFlappingChecksAreNotTold() async {
        let (store, b) = board(minion: true)
        let sink = Sink(), clock = Clock()
        let m = monitor(store, sink: sink, clock: clock, mateBusy: { false })
        let pending = details(review: .approved, checks: .pending)
        store.updatePRWatches(boardID: b.id) {
            $0.append(PRWatch(url: url, number: 7, threadID: "minion-1", since: clock.now, lastReported: PRWatchSnapshot(pending)))
        }
        let green = details(review: .approved, checks: .passing)
        m.prs.seed([green])
        m.prDetailsChanged(old: pending, new: green)
        clock.now += 30
        await m.deliverWatchedPRs()
        m.prs.seed([pending])
        m.prDetailsChanged(old: green, new: pending)
        clock.now += 200
        await m.deliverWatchedPRs()
        XCTAssertTrue(sink.sent.isEmpty, "Back where it was when last told: nothing to say")
    }

    func testWatchesOfAnotherThreadOrAClosedBoardEnd() async {
        let (store, b) = board(minion: true)
        let sink = Sink(), clock = Clock()
        let m = monitor(store, sink: sink, clock: clock, mateBusy: { false })
        store.updatePRWatches(boardID: b.id) {
            $0.append(PRWatch(url: url, number: 7, threadID: "old-mate", since: clock.now))
            $0.append(PRWatch(url: url, number: 7, threadID: "minion-1", since: clock.now - PRWatches.expiry - 1))
        }
        m.prs.seed([details("merged")])
        await m.deliverWatchedPRs()
        XCTAssertTrue(sink.sent.isEmpty)
        XCTAssertEqual(store.board(b.id)?.prWatches, [], "A replaced mate's watch and an expired one are dropped")
    }

    func testCardEventsSkipTheThreadThatWatchesThePR() async throws {
        // No minion: the mate gets the card's events, and also watches its PR. It hears about the approval once.
        let (store, b) = board(minion: false)
        let col = try XCTUnwrap(b.column(for: .inProgress) ?? b.columns.first)
        let card = try XCTUnwrap(store.addCard(title: "Mythos", boardID: b.id, columnID: col.id))
        let ref = PullRequestRef(number: 7, url: url, state: "open")
        store.setAgent(CardAgent(threadID: "t-1", status: .completed, pullRequests: [ref]), for: card.id)
        let sink = Sink(), clock = Clock()
        let m = monitor(store, sink: sink, clock: clock, mateBusy: { false })
        m.mateBatchDelay = .milliseconds(1)
        m.postNotification = { _, _, _, _, _ in }

        m.prDetailsChanged(old: details(), new: details(review: .approved))
        m.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sink.sent.count, 1, "Unwatched: the card event goes to the mate")

        store.updatePRWatches(boardID: b.id) {
            $0.append(PRWatch(url: url, number: 7, threadID: "mate-1", since: clock.now, lastReported: PRWatchSnapshot(details())))
        }
        m.prDetailsChanged(old: details(), new: details(review: .changesRequested))
        m.flushMateOutbox()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sink.sent.count, 1, "Watched: only the watch tells it")
    }

    func testWatchesSurviveARestart() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.watchedPRs = [PRWatch(url: url, number: 7, threadID: "mate-1", since: .now)]
        let data = try? JSONEncoder().encode(board)
        let back = data.flatMap { try? JSONDecoder().decode(Board.self, from: $0) }
        XCTAssertEqual(back?.prWatches.map(\.url), [url], "Kept in store.json across restarts")
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
    }
}
