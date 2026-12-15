import XCTest
@testable import Clawban

@MainActor
final class BoardPageTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-page-\(UUID())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func board() -> Board { Board(name: "Plans <b>", columns: Board.projectColumns()) }
    private func card(_ b: Board, _ role: ColumnRole, _ title: String, agent: CardAgent? = nil, order: Double = 0) -> Card {
        Card(boardID: b.id, columnID: b.column(for: role)!.id, title: title, sortOrder: order, agent: agent)
    }

    func testShowsWhatNeedsTheUserWithLinksAndEscapes() {
        var b = board()
        b.inbox = [InboxItem(kind: .decision, summary: "Which region?", detail: "", options: [.init(label: "US"), .init(label: "EU")], pick: 1),
                   InboxItem(kind: .decision, summary: "Already with mate", detail: "", discussedAt: .now)]
        let pr = PullRequestRef(number: 31, url: "https://github.com/a/b/pull/31", state: "open")
        let waiting = card(b, .inProgress, "Login <script>", agent: CardAgent(
            threadID: "t", link: "https://app.t3.codes/x", status: .waiting, waitingRequest: "Approve npm install", pullRequests: [pr]))
        let details = PRDetails(url: pr.url, number: 31, title: "", state: "open", isDraft: false, review: .approved, checks: .failing)
        let h = BoardPage.html(board: b, cards: [waiting], pr: { _ in details })
        XCTAssertTrue(h.contains("Needs you <span class=\"n\">2</span>"))
        XCTAssertTrue(h.contains("Approve npm install") && h.contains("Needs input"))
        XCTAssertTrue(h.contains("href=\"https://app.t3.codes/x\"") && h.contains("href=\"\(pr.url)\""))
        XCTAssertTrue(h.contains("#31 · checks failing · approved"))
        XCTAssertTrue(h.contains("EU (recommended)"))
        XCTAssertFalse(h.contains("Already with mate"))
        XCTAssertTrue(h.contains("Login &lt;script&gt;") && h.contains("Plans &lt;b&gt;"))
        XCTAssertFalse(h.contains("<script") || h.contains("clawban://"))
    }

    func testLongColumnsFoldAndHiddenColumnsStayOut() {
        var b = board()
        let i = b.columns.firstIndex { $0.role == .backlog }!
        b.columns[i].hidden = true
        let todos = (0..<15).map { card(b, .todo, "T\($0).", order: Double($0)) }
        let h = BoardPage.html(board: b, cards: todos.reversed() + [card(b, .backlog, "Secret"), card(b, .done, "Shipped")])
        XCTAssertTrue(h.contains("Show 7 more"))
        XCTAssertLessThan(h.range(of: "T0.")!.lowerBound, h.range(of: "T14.")!.lowerBound)
        XCTAssertFalse(h.contains("Secret"))
        XCTAssertTrue(h.contains("Shipped") && h.contains("Nothing needs you right now"))
        XCTAssertTrue(h.contains("Empty: In Progress, In Review"))
    }

    func testOnlyWebLinksAreLinked() {
        XCTAssertFalse(BoardPage.link("x", "javascript:alert(1)", cls: "").contains("href"))
        XCTAssertFalse(BoardPage.link("x", "clawban://card/1", cls: "").contains("href"))
        XCTAssertFalse(BoardPage.link("x", nil, cls: "").contains("href"))
    }

    func testToolWritesThePageForTheCallingMatesBoard() async throws {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = try XCTUnwrap(store.boards.first)
        store.setMate(MateLink(threadID: "m-1"), for: b.id)
        let router = ToolRouter(store: store, linear: nil, agents: nil)
        let r = await router.call(name: "clawban_show_board", arguments: [:], context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertFalse(r.isError, r.text)
        let path = try XCTUnwrap((r.data as? [String: Any])?["path"] as? String)
        XCTAssertTrue(r.text.contains("html_render") && r.text.contains(path))
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains(b.name))
    }

    func testMatesLearnToShowTheBoardAndMinionsDont() {
        var b = board()
        b.mate = MateLink(threadID: "m")
        XCTAssertTrue(MateSession.prompt(for: b).contains("clawban_show_board"))
        XCTAssertTrue((MateUpdates.message(since: 11, board: b, role: .mate) ?? "").contains("clawban_show_board"))
        b.minion = MateLink(threadID: "n")
        XCTAssertFalse((MateUpdates.message(since: 11, board: b, role: .minion) ?? "").contains("clawban_show_board"))
    }

    /// A page of the demo board, kept when CLAWBAN_PAGE_OUT names a file (to look at it in T3).
    func testDemoBoardRenders() throws {
        let store = AppStore(fileURL: dir.appendingPathComponent("demo.json"))
        DemoData.load(into: store)
        let b = try XCTUnwrap(store.boards.first { $0.name == "Trailhead" })
        let h = BoardPage.html(board: b, cards: store.cards(in: b.id))
        XCTAssertTrue(h.contains("Weather forecast for the trip dates"))
        if let out = ProcessInfo.processInfo.environment["CLAWBAN_PAGE_OUT"] {
            try h.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
