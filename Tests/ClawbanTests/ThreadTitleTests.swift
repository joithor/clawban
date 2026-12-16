import XCTest
@testable import Clawban

@MainActor
final class ThreadTitleTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-title-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: ThreadTitle

    func testPrefixAnyBoardName() {
        XCTAssertEqual(ThreadTitle.prefixed("Fix login", board: "Work"), "[🦞 Work] Fix login")
        XCTAssertEqual(ThreadTitle.prefixed("Fix login", board: "  My   🚀 board\n"), "[🦞 My 🚀 board] Fix login")
        XCTAssertEqual(ThreadTitle.prefixed("Fix login", board: "[Eng] team"), "[🦞 (Eng) team] Fix login")
        XCTAssertEqual(ThreadTitle.prefixed("Fix login", board: "a]b"), "[🦞 a)b] Fix login")
        XCTAssertEqual(ThreadTitle.prefixed("Fix login", board: "   "), "[🦞 Clawban] Fix login")
        for board in ["Work", "[Eng] team", "a]b", "🦞", "x [🦞 y]"] {
            let p = ThreadTitle.prefixed("Fix [it] now", board: board)
            XCTAssertTrue(ThreadTitle.isPrefixed(p), p)
            XCTAssertEqual(ThreadTitle.stripped(p), "Fix [it] now", p)
        }
    }

    func testPrefixIsIdempotentAndReplacesOtherMarks() {
        let once = ThreadTitle.prefixed("Ship it", board: "[Eng]")
        XCTAssertEqual(ThreadTitle.prefixed(once, board: "[Eng]"), once)
        XCTAssertEqual(ThreadTitle.prefixed("[🦞 Old] Ship it", board: "New"), "[🦞 New] Ship it")
        XCTAssertEqual(ThreadTitle.stripped("[🦞 A] [🦞 B] Ship it"), "Ship it")
    }

    func testStripUnprefixedIsNoOp() {
        XCTAssertEqual(ThreadTitle.stripped("Ship it"), "Ship it")
        XCTAssertEqual(ThreadTitle.stripped("[WIP] Ship it"), "[WIP] Ship it")
        XCTAssertEqual(ThreadTitle.stripped("🦞 Ship it"), "🦞 Ship it")
        XCTAssertFalse(ThreadTitle.isPrefixed("[WIP] Ship it"))
    }

    func testStripDropsMarkdownHeading() {
        XCTAssertEqual(ThreadTitle.stripped("# Fix login"), "Fix login")
        XCTAssertEqual(ThreadTitle.stripped("[🦞 Misc] ## Fix login"), "Fix login")
        XCTAssertEqual(ThreadTitle.prefixed("# Fix login", board: "Misc"), "[🦞 Misc] Fix login")
        XCTAssertEqual(ThreadTitle.stripped("#123 crash"), "#123 crash")
    }

    // MARK: Model

    func testOldCardAgentJSONDecodes() throws {
        let json = #"{"threadID":"t-1","status":"running","pendingRequestCount":0,"pullRequests":[],"startedAt":0,"threadTitle":"Old"}"#
        let agent = try JSONDecoder().decode(CardAgent.self, from: Data(json.utf8))
        XCTAssertEqual(agent.threadID, "t-1")
        XCTAssertNil(agent.titlePrefixed)
        XCTAssertNil(agent.titleBaseline)
    }

    // MARK: AgentMonitor titling

    private let project = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")

    private func setUp(token: Bool) -> (AppStore, AgentMonitor, FakeT3, Clock, Board) {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "[Eng] 🦞", columns: Board.personalColumns())
        b.t3 = project
        let board = store.addBoard(b)
        let monitor = AgentMonitor(store: store)
        let t3 = FakeT3()
        let clock = Clock()
        monitor.startThread = { r in try t3.start(r) }
        monitor.showThread = { id in t3.show(id) }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.retitleThread = { id, u in try t3.retitle(id, u) }
        monitor.canRetitle = { token && t3.hasToken }
        monitor.now = { clock.now }
        return (store, monitor, t3, clock, board)
    }

    private let mark = "[🦞 (Eng) 🦞] "

    func testStartAgentPassesPrefixedTitle() async throws {
        let (store, monitor, t3, _, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addCard(title: "Do it", boardID: board.id, columnID: board.columns[0].id))
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(t3.starts.count, 1)
        XCTAssertEqual(t3.starts.first?.title, mark + "Do it")
        XCTAssertEqual(t3.starts.first?.projectID, "p-1")
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true)
        XCTAssertTrue(t3.retitles.isEmpty)
        XCTAssertEqual(store.card(card.id)?.title, "Do it")
    }

    func testStartAgentUsesTheGivenModelElseTheBoards() async throws {
        let (store, monitor, t3, _, board) = setUp(token: true)
        let boards = T3ModelChoice(provider: "codex", model: "b"), given = T3ModelChoice(provider: "claudeAgent", model: "g")
        var b = try XCTUnwrap(store.board(board.id))
        b.models = BoardModels(agent: boards)
        store.updateBoard(b)
        let one = try XCTUnwrap(store.addCard(title: "One", boardID: board.id, columnID: board.columns[0].id))
        let two = try XCTUnwrap(store.addCard(title: "Two", boardID: board.id, columnID: board.columns[0].id))
        await monitor.startAgent(cardID: one.id)
        await monitor.startAgent(cardID: two.id, model: given)
        XCTAssertEqual(t3.starts.map(\.model), [boards, given])
    }

    // MARK: Taken branches

    func testStartAgentTakesTheNextBranchNameWhenItsOwnIsTaken() async throws {
        let (store, monitor, t3, _, board) = setUp(token: true)
        monitor.isGitRepo = { _ in true }
        var card = try XCTUnwrap(store.addCard(title: "FRN-8765: Editing a recurring shift with a break",
                                               boardID: board.id, columnID: board.columns[0].id))
        card.linear = CardLinear(issueID: "x", identifier: "FRN-8765", url: "")
        store.updateCard(card)
        let own = "clawban/frn-8765-frn-8765-editing-a-recurring-shift-with-"
        let base = String(own.dropLast())
        t3.takenBranches = [own, base + "-2"]
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(t3.starts.map(\.branch), [own, base + "-2", base + "-3"])
        XCTAssertEqual(Set(t3.starts.map(\.prompt)).count, 1)
        XCTAssertEqual(store.card(card.id)?.agent?.threadID, "t-1")
        XCTAssertNil(monitor.lastError)
    }

    func testStartAgentDoesNotRetryOtherErrors() async throws {
        let (store, monitor, _, _, board) = setUp(token: true)
        monitor.isGitRepo = { _ in true }
        let calls = Counter()
        monitor.startThread = { _ in
            calls.add()
            throw T3Error(message: "Project \"web-app\" not found.")
        }
        let card = try XCTUnwrap(store.addCard(title: "Do it", boardID: board.id, columnID: board.columns[0].id))
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(store.card(card.id)?.agent)
        XCTAssertEqual(monitor.lastError, "Project \"web-app\" not found.")
    }

    func testStartAgentGivesUpWhenEveryBranchNameIsTaken() async throws {
        let (store, monitor, _, _, board) = setUp(token: true)
        monitor.isGitRepo = { _ in true }
        let calls = Counter()
        monitor.startThread = { r in
            calls.add()
            throw FakeT3.branchTaken(r.branch ?? "")
        }
        let card = try XCTUnwrap(store.addCard(title: "Do it", boardID: board.id, columnID: board.columns[0].id))
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(calls.count, AgentMonitor.maxBranchAttempts)
        XCTAssertNil(store.card(card.id)?.agent)
        XCTAssertNotNil(monitor.lastError)
    }

    func testNewSessionWithTokenWaitsForGeneratedTitleAndRenamesOnce() async throws {
        let (store, monitor, t3, clock, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug\nmore detail", boardID: board.id,
                                                    t3: project, handsOff: false))
        t3.title = "fix the login bug" // T3's first-line title
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(t3.starts.count, 1)
        XCTAssertNil(t3.starts.first?.title, "T3 names it from the prompt first")
        XCTAssertEqual(t3.retitles.map(\.1), [.regenerate])
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, false)
        XCTAssertEqual(store.card(card.id)?.agent?.titleBaseline, "fix the login bug")

        // Still the first-line title: keep waiting.
        clock.advance(30)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 1)

        // T3's generated title arrives: the card follows it, the thread gets the mark once.
        t3.title = "Fix login redirect loop"
        clock.advance(10)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.map(\.1), [.regenerate, .set(mark + "Fix login redirect loop")])
        XCTAssertEqual(store.card(card.id)?.title, "Fix login redirect loop")
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true)

        for _ in 0..<3 {
            clock.advance(300)
            await monitor.refresh(cardID: card.id)
        }
        XCTAssertEqual(t3.retitles.count, 2, "Never renames again")
        XCTAssertEqual(store.card(card.id)?.title, "Fix login redirect loop", "The card never gets the mark")
    }

    func testNewSessionWithoutTokenTitlesWithPrefixAndFirstLine() async throws {
        let (store, monitor, t3, _, board) = setUp(token: false)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug\nmore detail", boardID: board.id,
                                                    t3: project, handsOff: false))
        t3.title = mark + "fix the login bug"
        await monitor.startAgent(cardID: card.id)
        XCTAssertEqual(t3.starts.first?.title, mark + "fix the login bug")
        XCTAssertTrue(t3.retitles.isEmpty)
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true)
        XCTAssertEqual(store.card(card.id)?.title, "fix the login bug")
    }

    func testNewSessionFallsBackAfterTimeout() async throws {
        let (store, monitor, t3, clock, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug", boardID: board.id,
                                                    t3: project, handsOff: false))
        t3.title = "fix the login bug" // T3's first-line title
        await monitor.startAgent(cardID: card.id)
        clock.advance(AgentMonitor.generatedTitleTimeout - 1)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 1)
        clock.advance(2)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.last?.1, .set(mark + "fix the login bug"))
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true)
        clock.advance(500)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 2)
    }

    func testNewSessionFallsBackOnceRunEnded() async throws {
        let (store, monitor, t3, clock, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug", boardID: board.id,
                                                    t3: project, handsOff: false))
        var agent = CardAgent(threadID: "t-1", status: .completed)
        agent.startedAt = clock.now
        agent.titlePrefixed = false
        agent.titleBaseline = "fix the login bug"
        agent.threadTitle = "fix the login bug"
        store.setAgent(agent, for: card.id)
        t3.status = .completed

        clock.advance(10)
        await monitor.refresh(cardID: card.id)
        XCTAssertTrue(t3.retitles.isEmpty, "Too soon to give up")
        clock.advance(15)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.map(\.1), [.set(mark + "fix the login bug")])
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true)
    }

    func testRenameRetriesAMinuteApartAndStopsWithoutToken() async throws {
        let (store, monitor, t3, clock, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug", boardID: board.id,
                                                    t3: project, handsOff: false))
        t3.title = "fix the login bug" // T3's first-line title
        await monitor.startAgent(cardID: card.id)
        t3.failRenames = true
        t3.title = "Fix login"
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 2)
        clock.advance(30)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 2, "No retry within a minute")
        clock.advance(31)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 3)
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, false)

        t3.hasToken = false
        clock.advance(61)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(t3.retitles.count, 3)
        XCTAssertEqual(store.card(card.id)?.agent?.titlePrefixed, true, "Gives up once disconnected")
    }

    func testUserRenamedCardStopsFollowing() async throws {
        let (store, monitor, t3, clock, board) = setUp(token: true)
        let card = try XCTUnwrap(store.addQuickTask(prompt: "fix the login bug", boardID: board.id,
                                                    t3: project, handsOff: false))
        t3.title = "fix the login bug" // T3's first-line title
        await monitor.startAgent(cardID: card.id)
        var c = try XCTUnwrap(store.card(card.id))
        c.title = "My name"
        store.updateCard(c)
        t3.title = "Fix login redirect loop"
        clock.advance(10)
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.title, "My name")
        XCTAssertEqual(t3.retitles.last?.1, .set(mark + "Fix login redirect loop"), "The thread still gets its mark")
    }

    func testFollowedTitleIgnoresMark() {
        // Adding the mark isn't a rename.
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "Fix login", lastThreadTitle: "Fix login",
                                                threadTitle: "[🦞 Work] Fix login"))
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "Fix login", lastThreadTitle: "[🦞 Work] Fix login",
                                                threadTitle: "[🦞 Work] Fix login"))
        // A real rename of a marked thread: the card follows, without the mark.
        XCTAssertEqual(AgentMonitor.followedTitle(cardTitle: "Fix login", lastThreadTitle: "[🦞 Work] Fix login",
                                                  threadTitle: "[🦞 Work] Fix login redirect"), "Fix login redirect")
        XCTAssertEqual(AgentMonitor.followedTitle(cardTitle: "fix it", lastThreadTitle: nil,
                                                  threadTitle: "[🦞 Work] Fix it properly"), "Fix it properly")
        // A user-renamed card still stops following.
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "Mine", lastThreadTitle: "[🦞 Work] Fix login",
                                                threadTitle: "[🦞 Work] Other"))
    }

    func testSlashPromptGoesAsTyped() throws {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "B", columns: Board.personalColumns()))
        let card = try XCTUnwrap(store.addQuickTask(prompt: "/review-pr 12\nfocus on auth", boardID: board.id,
                                                    t3: project, handsOff: false))
        let c = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(AgentMonitor.prompt(for: c, board: board, extra: ""), "/review-pr 12\nfocus on auth")
        XCTAssertEqual(AgentMonitor.prompt(for: c, board: board, extra: "Be brief"), "/review-pr 12\nfocus on auth\n\nBe brief")
        // A regular card starting with a slash still gets the heading.
        let plain = try XCTUnwrap(store.addCard(title: "T", boardID: board.id, columnID: board.columns[0].id, notes: "/x"))
        XCTAssertTrue(AgentMonitor.prompt(for: plain, board: board, extra: "").hasPrefix("# T"))
    }
}

/// A T3 server stand-in: one thread whose title and status the test sets.
private final class FakeT3: @unchecked Sendable {
    private let lock = NSLock()
    private var _starts: [AgentMonitor.StartRequest] = []
    private var _retitles: [(String, AgentMonitor.TitleUpdate)] = []
    private var _title: String?
    private var _status: AgentStatus = .running
    private var _failRenames = false
    private var _hasToken = true
    private var _takenBranches: Set<String> = []

    var starts: [AgentMonitor.StartRequest] { lock.withLock { _starts } }
    var retitles: [(String, AgentMonitor.TitleUpdate)] { lock.withLock { _retitles } }
    var title: String? { get { lock.withLock { _title } } set { lock.withLock { _title = newValue } } }
    var status: AgentStatus { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var failRenames: Bool { get { lock.withLock { _failRenames } } set { lock.withLock { _failRenames = newValue } } }
    var hasToken: Bool { get { lock.withLock { _hasToken } } set { lock.withLock { _hasToken = newValue } } }
    var takenBranches: Set<String> { get { lock.withLock { _takenBranches } } set { lock.withLock { _takenBranches = newValue } } }

    /// T3's own words when a thread's branch exists.
    static func branchTaken(_ branch: String) -> T3Error {
        T3Error(message: "T3 Code: Branch \"\(branch)\" already exists in project \"web-app\". No thread was created. "
                + "Pass a branch name that does not exist yet, or omit branch to get a generated name.")
    }

    func start(_ r: AgentMonitor.StartRequest) throws -> (id: String, link: String?) {
        try lock.withLock {
            _starts.append(r)
            if let b = r.branch, _takenBranches.contains(b) { throw Self.branchTaken(b) }
            // T3 titles an untitled thread from the prompt's first line.
            if _title == nil { _title = r.title ?? AppStore.quickTaskTitle(r.prompt) }
        }
        return ("t-1", nil)
    }

    func show(_ id: String) -> T3ThreadSnapshot {
        lock.withLock {
            T3ThreadSnapshot(threadID: id, status: _status, pendingRequestCount: 0, pullRequests: [], title: _title)
        }
    }

    func retitle(_ id: String, _ update: AgentMonitor.TitleUpdate) throws {
        try lock.withLock {
            _retitles.append((id, update))
            if _failRenames, case .set = update { throw T3Error(message: "offline") }
            if case .set(let t) = update { _title = t }
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func add() { lock.withLock { _count += 1 } }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ s: TimeInterval) { now += s }
}
