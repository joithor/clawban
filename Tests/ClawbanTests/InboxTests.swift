import SQLite3
import XCTest
@testable import Clawban

/// The board Inbox: what the minion's `clawban_tell_mate` creates, the user's answers, the mate's tools, and the
/// lull digest. Every send and run read is a fake.
@MainActor
final class InboxTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-inbox-\(UUID())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [(thread: String, text: String)] = []
        var sent: [(thread: String, text: String)] { lock.withLock { _sent } }
        func add(_ thread: String, _ text: String) { lock.withLock { _sent.append((thread, text)) } }
        var notified: [(title: String, link: DeepLink?, urgent: Bool)] = []
        var fail = false
    }
    struct SendFailed: Error {}

    private func makeStore(minion: Bool = true) -> (AppStore, Board, Card) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = store.addBoard(Board(name: "Plans", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "mate-1"), for: b.id)
        if minion { store.setMinion(MateLink(threadID: "minion-1"), for: b.id) }
        let card = store.addCard(title: "Fix the export", boardID: b.id, columnID: b.columns[0].id)!
        return (store, store.board(b.id)!, card)
    }

    private func router(_ store: AppStore) -> (ToolRouter, Box) {
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.opener = { _ in true }
        let box = Box()
        r.t3Send = { thread, text in
            if box.fail { throw SendFailed() }
            box.add(thread, text)
        }
        r.notifier = { title, _, _, link, urgent in box.notified.append((title, link, urgent)) }
        return (r, box)
    }

    private let minion = ToolContext(t3ThreadID: "minion-1")
    private let mate = ToolContext(t3ThreadID: "mate-1")

    private func item(_ kind: InboxItem.Kind = .decision, _ summary: String = "Which DB?", created: Date = .now) -> InboxItem {
        InboxItem(kind: kind, summary: summary, detail: summary + " Details.", options: [.init(label: "Postgres"), .init(label: "SQLite")],
                  pick: 0, createdAt: created)
    }

    func testHoldMovesItemOutOfTheUsersCountWithoutResolving() async throws {
        let (store, b, _) = makeStore()
        let (r, box) = router(store)
        _ = await r.call(name: "clawban_tell_mate", arguments: ["message": "Post the notice", "summary": "Post it", "kind": "action"], context: minion)
        let it = try XCTUnwrap(store.board(b.id)?.openInbox.first)
        XCTAssertEqual(store.board(b.id)?.openInboxCount, 1)
        XCTAssertTrue(InboxActions.shouldNotify(it, now: it.createdAt.addingTimeInterval(3600)))
        let res = await r.call(name: "clawban_inbox_resolve", arguments: ["item": it.id, "hold": true], context: mate)
        XCTAssertFalse(res.isError, res.text)
        let held = try XCTUnwrap(store.board(b.id)?.openInbox.first)
        XCTAssertTrue(held.isOpen && held.isHeld)
        XCTAssertEqual(store.board(b.id)?.openInboxCount, 0)
        XCTAssertFalse(InboxActions.shouldNotify(held, now: held.createdAt.addingTimeInterval(3600)))
        XCTAssertEqual(InboxTray.countsText([held]), "1 with mate")
        XCTAssertTrue(box.sent.isEmpty, "The minion isn't told anything")
    }

    // MARK: clawban_tell_mate

    func testTellMateStructured() async throws {
        let (store, b, card) = makeStore()
        let (r, box) = router(store)
        let res = await r.call(name: "clawban_tell_mate", arguments: [
            "message": "We need a database. **Postgres** scales; SQLite is simpler.",
            "summary": "Which database for the export?", "kind": "decision", "card": card.id.uuidString,
            "options": [["label": "Postgres", "detail": "Scales"], "SQLite"], "pick": "sqlite",
        ], context: minion)
        XCTAssertFalse(res.isError, res.text)
        let it = try XCTUnwrap(store.board(b.id)?.openInbox.first)
        XCTAssertEqual(it.kind, .decision)
        XCTAssertEqual(it.summary, "Which database for the export?")
        XCTAssertEqual(it.cardID, card.id)
        XCTAssertEqual(it.choices.map(\.label), ["Postgres", "SQLite"])
        XCTAssertEqual(it.choices.first?.detail, "Scales")
        XCTAssertEqual(it.pick, 1, "Picked by label, case-insensitively")
        XCTAssertTrue(it.id.hasPrefix("ib-"))
        XCTAssertTrue(box.sent.isEmpty, "Nothing is sent to the mate")
        XCTAssertTrue(box.notified.isEmpty, "The mate gets to triage first; the user is notified later if it's still open")
    }

    func testTellMatePlainDerivesSummaryAndDefaultsToDecision() async throws {
        let (store, b, _) = makeStore()
        let (r, _) = router(store)
        let res = await r.call(name: "clawban_tell_mate", arguments: [
            "message": "## **Blocked** on the prod login. I need it to run the migration.\n\nMore here.",
            "options": ["Get it", "Skip"], "pick": 1,
        ], context: minion)
        XCTAssertFalse(res.isError, res.text)
        let it = try XCTUnwrap(store.board(b.id)?.openInbox.first)
        XCTAssertEqual(it.kind, .decision)
        XCTAssertEqual(it.summary, "Blocked on the prod login")
        XCTAssertEqual(it.pick, 1, "Picked by index")
        XCTAssertTrue(it.detail.contains("More here."))
    }

    func testNotificationOnlyForDecisionsAndActionsStillOpenAfterTriage() {
        let now = Date.now
        var d = item(.decision, "D"), a = item(.action, "A"), f = item(.fyi, "F")
        d.createdAt = now; a.createdAt = now; f.createdAt = now
        XCTAssertFalse(InboxActions.shouldNotify(d, now: now), "Not before the mate has had it")
        d.digestedAt = now; a.digestedAt = now; f.digestedAt = now
        XCTAssertFalse(InboxActions.shouldNotify(d, now: now + InboxActions.triageGrace - 1), "Still in its grace")
        XCTAssertTrue(InboxActions.shouldNotify(d, now: now + InboxActions.triageGrace))
        XCTAssertTrue(InboxActions.shouldNotify(a, now: now + InboxActions.triageGrace))
        XCTAssertFalse(InboxActions.shouldNotify(f, now: now + 3600), "FYIs never notify")
        d.resolvedAt = now
        XCTAssertFalse(InboxActions.shouldNotify(d, now: now + 3600), "Settled by the mate")
        var unseen = item(.decision, "U"); unseen.createdAt = now
        XCTAssertFalse(InboxActions.shouldNotify(unseen, now: now + InboxActions.notifyAnywayAfter - 1))
        XCTAssertTrue(InboxActions.shouldNotify(unseen, now: now + InboxActions.notifyAnywayAfter), "The mate never got it")
        unseen.notifiedAt = now
        XCTAssertFalse(InboxActions.shouldNotify(unseen, now: now + 3600), "Only once")
    }

    func testMateAnsweringInAMessageSettlesTheItem() async {
        let (store, b, _) = makeStore()
        let (r, box) = router(store)
        let a = item(), other = item(.decision, "Other")
        store.addInboxItem(a, to: b.id)
        store.addInboxItem(other, to: b.id)
        let res = await r.call(name: "clawban_tell_minion", arguments: ["message": "Re: \(a.id) (cutover): yes, go."], context: mate)
        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(store.inboxItem(a.id)?.item.resolution?.hasPrefix("Mate: ") ?? false)
        XCTAssertTrue(store.inboxItem(other.id)?.item.isOpen ?? false)
        XCTAssertEqual(box.sent.count, 1)
    }

    func testUnsettledItemsNotifyTheUserOnceAfterTriage() async {
        let (store, monitor, b, clock, _, _) = digestSetup()
        var posted: [String] = []
        monitor.inboxNotifier = { title, _, id, _ in posted.append(title + ":" + id) }
        let a = item(.decision, "Pick"), settled = item(.decision, "Done"), f = item(.fyi, "Fyi")
        for i in [a, settled, f] { store.addInboxItem(i, to: b.id) }
        await monitor.sendInboxDigests()
        XCTAssertTrue(posted.isEmpty, "Just handed to the mate")
        store.resolveInboxItem(settled.id, boardID: b.id, resolution: "Mate: yes")
        clock.now += InboxActions.triageGrace + AgentMonitor.digestCheckInterval
        await monitor.sendInboxDigests()
        XCTAssertEqual(posted, ["Decision needed:inbox-\(a.id)"])
        clock.now += 3600
        await monitor.sendInboxDigests()
        XCTAssertEqual(posted.count, 1, "Only once")
    }

    func testNotificationOnlyForDecisionsAndActions() async {
        let (store, b, _) = makeStore()
        let (r, box) = router(store)
        for kind in ["decision", "action", "fyi"] {
            let res = await r.call(name: "clawban_tell_mate", arguments: ["message": "A \(kind).", "kind": kind], context: minion)
            XCTAssertFalse(res.isError, res.text)
        }
        XCTAssertEqual(store.board(b.id)?.openInbox.map(\.kind), [.decision, .action, .fyi])
        XCTAssertTrue(box.notified.isEmpty)
    }

    func testTellMateRefusedForNonMinionAndBadArguments() async {
        let (store, b, _) = makeStore()
        let (r, _) = router(store)
        let fromMate = await r.call(name: "clawban_tell_mate", arguments: ["message": "x"], context: mate)
        XCTAssertTrue(fromMate.isError)
        let fromOutside = await r.call(name: "clawban_tell_mate", arguments: ["message": "x", "board": b.name])
        XCTAssertTrue(fromOutside.isError)
        let badKind = await r.call(name: "clawban_tell_mate", arguments: ["message": "x", "kind": "urgent"], context: minion)
        XCTAssertTrue(badKind.isError)
        let badPick = await r.call(name: "clawban_tell_mate", arguments: ["message": "x", "options": ["A"], "pick": 3], context: minion)
        XCTAssertTrue(badPick.isError)
        XCTAssertEqual(store.board(b.id)?.openInboxCount, 0)

        let (soloStore, solo, _) = makeStore(minion: false)
        let (soloRouter, _) = router(soloStore)
        let noMinion = await soloRouter.call(name: "clawban_tell_mate", arguments: ["message": "x", "board": solo.name], context: mate)
        XCTAssertTrue(noMinion.isError)
    }

    // MARK: Store

    func testStoreResolveAndResolvedCap() throws {
        let (store, b, _) = makeStore()
        let base = Date(timeIntervalSince1970: 1_000_000)
        let items = (0..<55).map { _ in item() }
        for it in items { store.addInboxItem(it, to: b.id) }
        XCTAssertEqual(store.board(b.id)?.openInboxCount, 55)
        XCTAssertEqual(store.inboxItem(items[3].id.uppercased())?.item.id, items[3].id, "Ids match case-insensitively")
        for (i, it) in items.enumerated() {
            store.resolveInboxItem(it.id, boardID: b.id, resolution: "A\(i)", at: base + Double(i))
        }
        let board = try XCTUnwrap(store.board(b.id))
        XCTAssertEqual(board.openInboxCount, 0)
        XCTAssertEqual(board.resolvedInbox.count, AppStore.resolvedInboxLimit)
        XCTAssertEqual(board.resolvedInbox.first?.resolution, "A54", "Newest first")
        XCTAssertEqual(board.resolvedInbox.last?.resolution, "A5", "The oldest five were dropped")
        XCTAssertNil(store.inboxItem(items[0].id))

        store.resolveInboxItem(items[54].id, boardID: b.id, resolution: "again")
        XCTAssertEqual(store.inboxItem(items[54].id)?.item.resolution, "A54", "A resolved item stays as it was")
    }

    func testSidebarBadgeCountsOnlyWhatNeedsTheUser() {
        var board = Board(name: "B", columns: Board.personalColumns())
        XCTAssertEqual(board.inboxNeedsUserCount, 0)
        board.inbox = [InboxItem(kind: .fyi, summary: "Shipped", detail: "")]
        XCTAssertEqual(board.inboxNeedsUserCount, 0, "An FYI asks nothing of the user")
        XCTAssertEqual(board.openInboxCount, 1)
        var held = InboxItem(kind: .decision, summary: "With the mate", detail: "")
        held.discussedAt = .now
        board.inbox? += [held, InboxItem(kind: .decision, summary: "Pick", detail: ""),
                         InboxItem(kind: .action, summary: "Do", detail: "")]
        XCTAssertEqual(board.inboxNeedsUserCount, 2)
    }

    func testOldBoardJSONWithoutInboxDecodes() throws {
        let board = Board(name: "B", columns: Board.personalColumns())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as? [String: Any])
        json["inbox"] = nil
        let decoded = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.inbox)
        XCTAssertEqual(decoded.openInboxCount, 0)
        XCTAssertTrue(decoded.openInbox.isEmpty)
    }

    // MARK: InboxActions

    func testAnswerSendsToTheMinionAndResolves() async throws {
        let (store, b, _) = makeStore()
        let it = item()
        store.addInboxItem(it, to: b.id)
        let box = Box()
        try await InboxActions.answer(it, with: "  Postgres,\n please ", boardID: b.id, store: store) { box.add($0, $1) }
        XCTAssertEqual(box.sent.first?.thread, "minion-1")
        XCTAssertEqual(box.sent.first?.text, "[User] Re: Which DB? — Postgres, please")
        XCTAssertEqual(store.inboxItem(it.id)?.item.resolution, "Postgres, please")
        XCTAssertFalse(store.inboxItem(it.id)?.item.isOpen ?? true)
    }

    func testDismissTellsTheMinionExceptForFYI() async throws {
        let (store, b, _) = makeStore()
        let decision = item(), fyi = item(.fyi, "Merged PLA-1")
        store.addInboxItem(decision, to: b.id)
        store.addInboxItem(fyi, to: b.id)
        let box = Box()
        try await InboxActions.dismiss(decision, boardID: b.id, store: store) { box.add($0, $1) }
        try await InboxActions.dismiss(fyi, boardID: b.id, store: store) { box.add($0, $1) }
        XCTAssertEqual(box.sent.map(\.text), ["[User] Re: Which DB? — dismissed"])
        XCTAssertEqual(store.inboxItem(fyi.id)?.item.resolution, "Dismissed")
        XCTAssertEqual(store.inboxItem(decision.id)?.item.resolution, "Dismissed")
    }

    func testDiscussSendsAnInboxMessageToTheMateAndLeavesItOpen() async throws {
        let (store, b, card) = makeStore()
        var it = item()
        it.cardID = card.id
        store.addInboxItem(it, to: b.id)
        let box = Box()
        try await InboxActions.discuss(it, boardID: b.id, store: store) { box.add($0, $1) }
        XCTAssertEqual(box.sent.first?.thread, "mate-1")
        let text = try XCTUnwrap(box.sent.first?.text)
        XCTAssertTrue(text.hasPrefix("[Inbox] Which DB?"))
        XCTAssertTrue(text.contains(DeepLink.card(card.id).string))
        XCTAssertTrue(text.contains("1. Postgres (the minion's pick)"))
        XCTAssertTrue(text.contains("clawban_inbox_resolve {item: \"\(it.id)\""))
        XCTAssertTrue(store.inboxItem(it.id)?.item.isOpen ?? false)
    }

    func testFailedSendLeavesTheItemOpen() async {
        let (store, b, _) = makeStore()
        let it = item()
        store.addInboxItem(it, to: b.id)
        let failing: InboxActions.Send = { _, _ in throw SendFailed() }
        do {
            try await InboxActions.answer(it, with: "Postgres", boardID: b.id, store: store, send: failing)
            XCTFail("The failure is thrown")
        } catch {}
        do {
            try await InboxActions.dismiss(it, boardID: b.id, store: store, send: failing)
            XCTFail("The failure is thrown")
        } catch {}
        XCTAssertTrue(store.inboxItem(it.id)?.item.isOpen ?? false)
    }

    // MARK: Mate tools

    func testInboxToolListsOpenAndResolved() async throws {
        let (store, b, _) = makeStore()
        let (r, _) = router(store)
        let a = item(.decision, "Open one"), done = item(.action, "Done one")
        store.addInboxItem(a, to: b.id)
        store.addInboxItem(done, to: b.id)
        store.resolveInboxItem(done.id, boardID: b.id, resolution: "Did it")
        let res = await r.call(name: "clawban_inbox", arguments: [:], context: mate)
        XCTAssertFalse(res.isError, res.text)
        let data = try XCTUnwrap(res.data as? [String: Any])
        let open = try XCTUnwrap(data["open"] as? [[String: Any]])
        XCTAssertEqual(open.map { $0["id"] as? String }, [a.id])
        XCTAssertEqual(open.first?["pick"] as? Int, 0)
        XCTAssertNil(data["resolved"])

        let all = await r.call(name: "clawban_inbox", arguments: ["board": b.name, "include_resolved": true], context: mate)
        let resolved = try XCTUnwrap((all.data as? [String: Any])?["resolved"] as? [[String: Any]])
        XCTAssertEqual(resolved.map { $0["answer"] as? String }, ["Did it"])
    }

    func testInboxResolveForwardsToTheMinion() async throws {
        let (store, b, _) = makeStore()
        let (r, box) = router(store)
        let a = item(), c = item(.action, "Rotate the key"), w = item(.decision, "Stale")
        store.addInboxItem(a, to: b.id)
        store.addInboxItem(c, to: b.id)
        store.addInboxItem(w, to: b.id)

        let withdrawn = await r.call(name: "clawban_inbox_resolve", arguments: ["item": w.id, "answer": "settled"], context: minion)
        XCTAssertFalse(withdrawn.isError, "The minion can withdraw its own items")
        XCTAssertEqual(store.inboxItem(w.id)?.item.resolution, "Withdrawn: settled")
        XCTAssertTrue(box.sent.isEmpty, "Silently")

        let res = await r.call(name: "clawban_inbox_resolve", arguments: ["item": a.id, "answer": "SQLite"], context: mate)
        XCTAssertFalse(res.isError, res.text)
        XCTAssertEqual(box.sent.last?.thread, "minion-1")
        XCTAssertEqual(box.sent.last?.text, "[User] Re: Which DB? — SQLite")
        XCTAssertEqual(store.inboxItem(a.id)?.item.resolution, "SQLite")

        let again = await r.call(name: "clawban_inbox_resolve", arguments: ["item": a.id, "answer": "x"], context: mate)
        XCTAssertTrue(again.isError, "Already resolved")

        box.fail = true
        let failed = await r.call(name: "clawban_inbox_resolve", arguments: ["item": c.id, "answer": "Done"], context: mate)
        XCTAssertTrue(failed.isError)
        XCTAssertTrue(store.inboxItem(c.id)?.item.isOpen ?? false)
        box.fail = false

        let dismissed = await r.call(name: "clawban_inbox_resolve", arguments: ["item": c.id], context: mate)
        XCTAssertFalse(dismissed.isError, dismissed.text)
        XCTAssertEqual(box.sent.last?.text, "[User] Re: Rotate the key — dismissed")
        XCTAssertEqual(store.inboxItem(c.id)?.item.resolution, "Dismissed")

        let missing = await r.call(name: "clawban_inbox_resolve", arguments: ["item": "ib-nope"], context: mate)
        XCTAssertTrue(missing.isError)
    }

    func testBoardStatusAndGetBoardListOpenItems() async throws {
        let (store, b, card) = makeStore()
        let (r, _) = router(store)
        var open = item(.decision, "Pick a DB")
        open.cardID = card.id
        let done = item(.fyi, "Old news")
        store.addInboxItem(open, to: b.id)
        store.addInboxItem(done, to: b.id)
        store.resolveInboxItem(done.id, boardID: b.id, resolution: "Dismissed")

        let status = await r.call(name: "clawban_board_status", arguments: ["board": b.name], context: mate)
        XCTAssertTrue(status.text.contains("Inbox (waiting on the user)"))
        XCTAssertTrue(status.text.contains("\(open.id) [decision] Pick a DB (Fix the export)"))
        XCTAssertFalse(status.text.contains("Old news"))
        let statusInbox = try XCTUnwrap((status.data as? [String: Any])?["inbox"] as? [[String: Any]])
        XCTAssertEqual(statusInbox.map { $0["id"] as? String }, [open.id])
        XCTAssertNil(statusInbox.first?["detail"], "The status leaves out the detail")

        let get = await r.call(name: "clawban_get_board", arguments: ["board": b.name], context: mate)
        let getInbox = try XCTUnwrap((get.data as? [String: Any])?["inbox"] as? [[String: Any]])
        XCTAssertEqual(getInbox.map { $0["id"] as? String }, [open.id])
        XCTAssertEqual(getInbox.first?["detail"] as? String, open.detail)
    }

    // MARK: Links and chat notes

    func testInboxDeepLinkRoundTrip() throws {
        let id = UUID()
        let link = DeepLink.inbox(id)
        XCTAssertEqual(link.string, "clawban://board/\(id.uuidString)/inbox")
        XCTAssertEqual(DeepLink(url: link.url), .inbox(id))
        XCTAssertEqual(DeepLink(url: try XCTUnwrap(URL(string: "clawban://board/\(id.uuidString)/INBOX"))), .inbox(id))
        XCTAssertEqual(DeepLink(url: DeepLink.mate(id).url), .mate(id))
        XCTAssertEqual(DeepLink(url: DeepLink.board(id).url), .board(id))
    }

    func testInboxChatNote() throws {
        let it = item()
        let note = try XCTUnwrap(ChatNote.classify(InboxActions.discussMessage(it, card: nil), fromAgent: true))
        XCTAssertEqual(note.kind, .inbox)
        XCTAssertEqual(note.kind.label, "Inbox")
        XCTAssertTrue(note.body.hasPrefix("Which DB?"))
        XCTAssertFalse(note.body.contains("brought this from their inbox"), "Clawban's hint to the mate is cut")
        XCTAssertNil(ChatNote.classify("[Inbox] typed by hand", fromAgent: false))
        let digest = InboxActions.digestMessage([it], boardID: UUID(), cards: [])
        XCTAssertEqual(ChatNote.classify(digest, fromAgent: true)?.kind, .clawban)
    }

    // MARK: Lull digest

    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 2_000_000) }
    final class RunBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _run: InboxActions.LatestRun?
        var run: InboxActions.LatestRun? { get { lock.withLock { _run } } set { lock.withLock { _run = newValue } } }
    }

    private func digestSetup(completed: Bool = false, minion: Bool = true)
        -> (AppStore, AgentMonitor, Board, Clock, RunBox, Box) {
        let (store, b, _) = makeStore(minion: minion)
        if completed { store.setCompleted(true, boardID: b.id) }
        let monitor = AgentMonitor(store: store)
        let clock = Clock(), run = RunBox(), box = Box()
        monitor.now = { clock.now }
        monitor.canMessageThreads = { true }
        monitor.latestRun = { _ in run.run }
        monitor.sendToThread = { thread, text in
            if box.fail { throw SendFailed() }
            box.add(thread, text)
        }
        run.run = InboxActions.LatestRun(active: false, endedAt: clock.now - 11 * 60)
        return (store, monitor, store.board(b.id)!, clock, run, box)
    }

    func testDigestSentInALull() async throws {
        let (store, monitor, b, clock, _, box) = digestSetup()
        let a = item(.decision, "Pick a DB"), c = item(.fyi, "Merged PLA-1")
        store.addInboxItem(a, to: b.id)
        store.addInboxItem(c, to: b.id)
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1)
        XCTAssertEqual(box.sent.first?.thread, "mate-1")
        let text = try XCTUnwrap(box.sent.first?.text)
        XCTAssertTrue(text.hasPrefix("[Clawban] Inbox triage: 2 new items from the minion."))
        XCTAssertTrue(text.contains("[Decision] Pick a DB"))
        XCTAssertTrue(text.contains(a.id), "The mate needs the id to resolve it")
        XCTAssertTrue(text.contains(DeepLink.inbox(b.id).string))
        XCTAssertEqual(store.inboxItem(a.id)?.item.digestedAt, clock.now)
        XCTAssertEqual(store.inboxItem(c.id)?.item.digestedAt, clock.now)
    }

    func testNoDigestWhileTheMateIsActiveOrWaiting() async {
        let (store, monitor, b, clock, run, box) = digestSetup()
        store.addInboxItem(item(), to: b.id)
        run.run = InboxActions.LatestRun(active: true, endedAt: nil)
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty)
        run.run = InboxActions.LatestRun(active: false, endedAt: clock.now - 11 * 60)
        clock.now += 61
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1, "An attempt isn't recorded while the mate is busy")
    }

    func testLatestRunCountsAWaitingRunAsActive() throws {
        let path = dir.appendingPathComponent("state.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        sqlite3_exec(db, """
            CREATE TABLE orchestration_v2_projection_runs (thread_id TEXT, ordinal INTEGER, status TEXT, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES ('m', 1, 'completed', '2026-01-01T10:00:00Z');
            INSERT INTO orchestration_v2_projection_runs VALUES ('m', 2, 'waiting', NULL);
            INSERT INTO orchestration_v2_projection_runs VALUES ('d', 1, 'completed', '2026-01-01T10:00:00.000Z');
            """, nil, nil, nil)
        sqlite3_close(db)
        let waiting = try XCTUnwrap(InboxActions.latestRun(threadID: "m", dbPath: path))
        XCTAssertTrue(waiting.active)
        XCTAssertFalse(InboxActions.isLull(waiting, now: .now))
        let done = try XCTUnwrap(InboxActions.latestRun(threadID: "d", dbPath: path))
        XCTAssertFalse(done.active)
        XCTAssertNotNil(done.endedAt)
        XCTAssertEqual(InboxActions.latestRun(threadID: "none", dbPath: path), InboxActions.LatestRun(active: false, endedAt: nil))
        XCTAssertNil(InboxActions.latestRun(threadID: "m", dbPath: dir.appendingPathComponent("missing.sqlite").path))
    }

    func testNoDigestBeforeTheMateIsQuiet() async {
        let (store, monitor, b, clock, run, box) = digestSetup()
        store.addInboxItem(item(), to: b.id)
        let ended = clock.now - InboxActions.lull / 2
        run.run = InboxActions.LatestRun(active: false, endedAt: ended)
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty)
        clock.now = ended + InboxActions.lull + AgentMonitor.digestCheckInterval + 1
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1)
    }

    func testNotTwiceWithinTheSpacingAndOnlyUndigestedItems() async throws {
        let (store, monitor, b, clock, _, box) = digestSetup()
        let first = item(.decision, "First")
        store.addInboxItem(first, to: b.id)
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1)

        let second = item(.action, "Second")
        store.addInboxItem(second, to: b.id)
        clock.now += InboxActions.digestSpacing / 2
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1, "Within the spacing")

        clock.now += InboxActions.digestSpacing
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 2)
        let text = try XCTUnwrap(box.sent.last?.text)
        XCTAssertTrue(text.contains("1 new item"))
        XCTAssertTrue(text.contains("Second"))
        XCTAssertFalse(text.contains("First"), "Already digested")

        clock.now += InboxActions.digestSpacing
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 2, "Nothing new")
    }

    func testFailedDigestStaysUndigestedButWaitsOutTheSpacing() async {
        let (store, monitor, b, clock, _, box) = digestSetup()
        let it = item()
        store.addInboxItem(it, to: b.id)
        box.fail = true
        await monitor.sendInboxDigests()
        XCTAssertNil(store.inboxItem(it.id)?.item.digestedAt)
        box.fail = false
        clock.now += InboxActions.digestSpacing / 2
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty, "The failed attempt counts for the spacing")
        clock.now += InboxActions.digestSpacing
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1)
        XCTAssertNotNil(store.inboxItem(it.id)?.item.digestedAt)
    }

    func testNoDigestForCompletedBoardsBoardsWithoutAMinionOrResolvedItems() async {
        let (store, monitor, b, _, _, box) = digestSetup(completed: true)
        store.addInboxItem(item(), to: b.id)
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty, "Completed")

        let (soloStore, soloMonitor, solo, _, _, soloBox) = digestSetup(minion: false)
        soloStore.addInboxItem(item(), to: solo.id)
        await soloMonitor.sendInboxDigests()
        XCTAssertTrue(soloBox.sent.isEmpty, "No minion")

        let (rStore, rMonitor, rBoard, _, _, rBox) = digestSetup()
        let done = item()
        rStore.addInboxItem(done, to: rBoard.id)
        rStore.resolveInboxItem(done.id, boardID: rBoard.id, resolution: "Dismissed")
        await rMonitor.sendInboxDigests()
        XCTAssertTrue(rBox.sent.isEmpty, "Only open items")
    }

    func testNoDigestWhenTheRunCantBeRead() async {
        let (store, monitor, b, clock, run, box) = digestSetup()
        store.addInboxItem(item(), to: b.id)
        let lull = run.run
        run.run = nil
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty)
        run.run = lull
        clock.now += 61
        await monitor.sendInboxDigests()
        XCTAssertEqual(box.sent.count, 1)
    }

    func testNoDigestWhenThreadsCantBeMessaged() async {
        let (store, monitor, b, _, _, box) = digestSetup()
        store.addInboxItem(item(), to: b.id)
        monitor.canMessageThreads = { false }
        await monitor.sendInboxDigests()
        XCTAssertTrue(box.sent.isEmpty)
    }

    // MARK: Instructions

    func testPromptsDescribeTheInbox() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        board.minion = MateLink(threadID: "n")
        let mate = MateSession.prompt(for: board)
        XCTAssertTrue(mate.contains("Inbox triage"))
        XCTAssertTrue(mate.contains("`clawban_inbox_resolve`"))
        XCTAssertFalse(mate.contains("[Minion]` messages"), "The minion no longer messages the mate")
        let minion = MateSession.prompt(for: board, role: .minion)
        XCTAssertTrue(minion.contains("You and the mate"))
        XCTAssertTrue(minion.contains("`[User] Re: …`"))
        XCTAssertTrue(minion.contains("`fyi`"))
        XCTAssertTrue(minion.contains("`clawban_notify_user` is refused for you"))
        XCTAssertFalse(MateSession.handover.contains("[Minion] messages"))
        XCTAssertTrue(MateSession.handover.contains("clawban_inbox_resolve"))
        XCTAssertTrue(MateNotifications.minionReminder.contains("[User] Re:"))
        XCTAssertTrue(MateNotifications.mateWithMinionReminder.contains("clawban_inbox_resolve"))
        XCTAssertFalse(MateNotifications.mateWithMinionReminder.contains("[Minion]"))
    }

    func testMatesDrawWhatTheyTellTheUserAndTheMinionDoesNot() {
        var board = Board(name: "B", columns: Board.personalColumns())
        let rule = "**Sketch it; don't write it.**"
        XCTAssertTrue(MateSession.prompt(for: board).contains(rule))
        XCTAssertTrue(MateSession.prompt(for: board).contains("`compare`"))
        board.minion = MateLink(threadID: "n")
        XCTAssertTrue(MateSession.prompt(for: board).contains(rule))
        let minion = MateSession.prompt(for: board, role: .minion)
        XCTAssertFalse(minion.contains(rule))
        XCTAssertFalse(minion.contains("html_render"))
        XCTAssertTrue(MateNotifications.operatingReminder.contains("clawban_sketch"))
        XCTAssertTrue(MateNotifications.mateWithMinionReminder.contains("clawban_sketch"))
        XCTAssertFalse(MateNotifications.minionReminder.contains("html_render"))
    }

    func testV4Entries() throws {
        XCTAssertGreaterThanOrEqual(MateUpdates.currentVersion, 8)
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        let solo = MateUpdates.pending(since: 3, board: board, role: .mate).filter { $0.version == 4 }
        XCTAssertEqual(solo.count, 1)
        XCTAssertEqual(solo.first?.text, MateSession.drawInChat)

        board.minion = MateLink(threadID: "n")
        let mate = MateUpdates.pending(since: 3, board: board, role: .mateWithMinion).filter { $0.version == 4 }
        XCTAssertEqual(mate.count, 1)
        let mateText = try XCTUnwrap(mate.first?.text)
        XCTAssertTrue(mateText.contains("Inbox triage"))
        XCTAssertTrue(mateText.contains("clawban_inbox_resolve"))
        XCTAssertTrue(mateText.contains("**Sketch it; don't write it.**"))

        let minion = MateUpdates.pending(since: 3, board: board, role: .minion).filter { $0.version == 4 }
        XCTAssertEqual(minion.count, 1)
        let minionText = try XCTUnwrap(minion.first?.text)
        XCTAssertTrue(minionText.contains("You and the mate"))
        XCTAssertTrue(minionText.contains("clawban_tell_mate"))
        XCTAssertFalse(minionText.contains("html_render"))
        XCTAssertFalse(minionText.contains("You and your minion"))

        // An adopted mate gets the drawing rule once, in its v4 place.
        let message = try XCTUnwrap(MateUpdates.message(since: nil, board: board, role: .mateWithMinion))
        XCTAssertEqual(message.components(separatedBy: "**Sketch it; don't write it.**").count, 2)
        let soloBoard = Board(name: "S", columns: Board.personalColumns())
        let soloMessage = try XCTUnwrap(MateUpdates.message(since: nil, board: soloBoard, role: .mate))
        XCTAssertEqual(soloMessage.components(separatedBy: "**Sketch it; don't write it.**").count, 2)
    }

    func testCardIsReadFromALinkInTheMessage() {
        let id = UUID()
        var item = InboxItem(kind: .action, summary: "s", detail: "Merge it. Card: clawban://card/\(id.uuidString)")
        XCTAssertEqual(item.linkedCardID, id)
        let other = UUID()
        item.cardID = other
        XCTAssertEqual(item.linkedCardID, other, "An explicit card wins")
        XCTAssertNil(InboxItem(kind: .fyi, summary: "s", detail: "no link").linkedCardID)
    }

    func testDigestsReachTheMateWithinAboutHalfAMinute() {
        XCTAssertLessThanOrEqual(InboxActions.lull + AgentMonitor.digestCheckInterval, 30)
        XCTAssertLessThanOrEqual(InboxActions.digestSpacing, 60)
    }

    func testBusyNoteRidesOnTheUsersMessageAndStaysOutOfTheirBubble() {
        let boardID = UUID()
        let a = item(.decision, "Skip session 3?"), f = item(.fyi, "Checks are green")
        let note = InboxActions.busyNote([a, f], boardID: boardID, cards: [])
        XCTAssertTrue(note.hasPrefix("\n\n" + InboxActions.busyNoteMarker))
        XCTAssertTrue(note.contains("- \(a.id) [\(a.kind.label)] Skip session 3?"))
        XCTAssertTrue(note.contains("- \(f.id) [\(f.kind.label)] Checks are green"))
        XCTAssertEqual(InboxActions.busyNote([], boardID: boardID, cards: []), "")

        let image = MateTranscript.pathMarker(for: URL(fileURLWithPath: "/tmp/shot.png"))
        let sent = "can we retry it?\n\n" + image + note
        let shown = MateTranscript.extractPathImages(sent)
        XCTAssertEqual(shown.text, "can we retry it?")
        XCTAssertEqual(shown.images.map(\.name), ["shot.png"])
        XCTAssertEqual(MateTranscript.extractPathImages("plain").text, "plain")
    }
}
