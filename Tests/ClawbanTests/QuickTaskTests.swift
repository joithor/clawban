import XCTest
@testable import Clawban

@MainActor
final class QuickTaskTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-quick-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let repo = T3Project(id: "p-repo", title: "repo", workspaceRoot: "/nonexistent/repo")
    private let other = T3Project(id: "p-other", title: "other", workspaceRoot: "/nonexistent/other")

    private func link(_ p: T3Project, base: String = "main") -> T3Link {
        T3Link(projectID: p.id, projectTitle: p.title, workspaceRoot: p.workspaceRoot, baseBranch: base)
    }

    func testEffectiveProjectPrefersCard() {
        var board = Board(name: "B", columns: Board.personalColumns())
        var card = Card(boardID: board.id, columnID: board.columns[0].id, title: "C")
        XCTAssertNil(AppStore.effectiveT3(card, board))
        board.t3 = link(repo, base: "develop")
        XCTAssertEqual(AppStore.effectiveT3(card, board)?.projectID, "p-repo")
        card.t3 = link(other)
        XCTAssertEqual(AppStore.effectiveT3(card, board)?.projectID, "p-other")
        XCTAssertEqual(AppStore.effectiveT3(card, nil)?.projectID, "p-other")
    }

    func testLinkForProjectKeepsBoardSettingsForSameProject() {
        var boardLink = link(repo, base: "develop")
        boardLink.autoMoveCards = false
        let same = T3Link.link(for: repo, board: boardLink) { _ in XCTFail("no detection needed"); return nil }
        XCTAssertEqual(same.baseBranch, "develop")
        XCTAssertFalse(same.autoMoveCards)
        let different = T3Link.link(for: other, board: boardLink) { _ in nil }
        XCTAssertEqual(different.projectID, "p-other")
        XCTAssertEqual(different.baseBranch, "main")
        XCTAssertTrue(different.autoMoveCards)
        XCTAssertEqual(T3Link.link(for: other, board: nil) { _ in "trunk" }.baseBranch, "trunk")
    }

    func testOldCardJSONWithoutT3Decodes() throws {
        var card = Card(boardID: UUID(), columnID: UUID(), title: "Old")
        card.t3 = link(repo)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(card)) as? [String: Any])
        XCTAssertNotNil(obj["t3"])
        obj.removeValue(forKey: "t3")
        let old = try AppStore.decoder.decode(Card.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(old.title, "Old")
        XCTAssertNil(old.t3)

        var board = Board(name: "Old", columns: Board.personalColumns())
        board.lastTaskProjectID = "x"
        var bobj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(board)) as? [String: Any])
        bobj.removeValue(forKey: "lastTaskProjectID")
        XCTAssertNil(try AppStore.decoder.decode(Board.self, from: JSONSerialization.data(withJSONObject: bobj)).lastTaskProjectID)
    }

    func testQuickTaskTitle() {
        XCTAssertEqual(AppStore.quickTaskTitle("Fix the login bug\nIt fails on Safari."), "Fix the login bug")
        XCTAssertEqual(AppStore.quickTaskTitle("\n\n   Bump deps  \nmore"), "Bump deps")
        XCTAssertEqual(AppStore.quickTaskTitle("   \n "), "")
        XCTAssertEqual(AppStore.quickTaskTitle("```\nDeploy Bot [12:54 PM]\nMerges blocked"), "Deploy Bot [12:54 PM]", "A bare code fence is no title")
        XCTAssertEqual(AppStore.quickTaskTitle("```"), "```", "Nothing better: keep the line")
        let long = String(repeating: "word ", count: 40)
        let title = AppStore.quickTaskTitle(long)
        XCTAssertLessThanOrEqual(title.count, 80)
        XCTAssertTrue(title.hasSuffix("…"))
        XCTAssertEqual(AppStore.quickTaskTitle(String(repeating: "a", count: 80)).count, 80, "Exactly 80 stays whole")
    }

    func testQuickTaskDefaultProject() {
        var board = Board(name: "B", columns: Board.personalColumns())
        XCTAssertEqual(AppStore.quickTaskProjectID(board: board, projects: [repo, other]), "p-repo", "First project")
        XCTAssertNil(AppStore.quickTaskProjectID(board: board, projects: []))
        board.t3 = link(other)
        XCTAssertEqual(AppStore.quickTaskProjectID(board: board, projects: [repo, other]), "p-other", "Board's project")
        board.lastTaskProjectID = "p-repo"
        XCTAssertEqual(AppStore.quickTaskProjectID(board: board, projects: [repo, other]), "p-repo", "Last used")
        board.lastTaskProjectID = "gone"
        XCTAssertEqual(AppStore.quickTaskProjectID(board: board, projects: [repo, other]), "p-other", "Missing last falls back")
    }

    func testAddQuickTaskGoesToInProgressAndRemembersProject() throws {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "Q", columns: Board.projectColumns()))
        let prompt = "Add dark mode\n\nUse the system appearance."
        let card = try XCTUnwrap(store.addQuickTask(prompt: prompt, boardID: board.id, t3: link(other), handsOff: true))
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(saved.title, "Add dark mode")
        XCTAssertEqual(saved.notes, prompt)
        XCTAssertEqual(saved.columnID, board.column(for: .inProgress)?.id)
        XCTAssertEqual(saved.t3?.projectID, "p-other")
        XCTAssertTrue(saved.isHandsOff)
        XCTAssertEqual(store.board(board.id)?.lastTaskProjectID, "p-other")
        XCTAssertEqual(store.t3(for: saved)?.projectID, "p-other")

        let off = try XCTUnwrap(store.addQuickTask(prompt: "Other", boardID: board.id, t3: link(repo), handsOff: false))
        XCTAssertNil(store.card(off.id)?.mateHandsOff)
        XCTAssertNil(store.addQuickTask(prompt: "  \n", boardID: board.id, t3: link(repo), handsOff: true), "Empty prompt")
    }

    func testAddQuickTaskFallsBackToTodoColumn() throws {
        let store = AppStore(fileURL: fileURL)
        let columns = [BoardColumn(name: "Backlog", role: .backlog), BoardColumn(name: "Next", role: .todo),
                       BoardColumn(name: "Later", role: .todo)]
        let board = store.addBoard(Board(name: "NoDoing", columns: columns))
        let card = try XCTUnwrap(store.addQuickTask(prompt: "Task", boardID: board.id, t3: link(repo), handsOff: true))
        XCTAssertEqual(store.card(card.id)?.columnID, columns[1].id)
    }

    func testAddQuickTaskUsesChosenColumnAndFollowsThreadTitle() throws {
        let store = AppStore(fileURL: fileURL)
        let columns = [BoardColumn(name: "Backlog", role: .backlog), BoardColumn(name: "Doing", role: .inProgress)]
        let board = store.addBoard(Board(name: "Picked", columns: columns))
        let card = try XCTUnwrap(store.addQuickTask(prompt: "Task", boardID: board.id, t3: link(repo), handsOff: true,
                                                    columnID: columns[0].id))
        XCTAssertEqual(store.card(card.id)?.columnID, columns[0].id)
        XCTAssertEqual(store.card(card.id)?.titleFollowsThread, true)
    }

    func testFollowedTitle() {
        // First sight of the thread: take T3's title.
        XCTAssertEqual(AgentMonitor.followedTitle(cardTitle: "fix the thing", lastThreadTitle: nil,
                                                  threadTitle: "fix the thing please"), "fix the thing please")
        // T3 generated a title after the first-line one.
        XCTAssertEqual(AgentMonitor.followedTitle(cardTitle: "fix the thing", lastThreadTitle: "fix the thing",
                                                  threadTitle: "Fix login redirect loop"), "Fix login redirect loop")
        // No change, empty, or already matching: nothing to do.
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "A", lastThreadTitle: "B", threadTitle: "B"))
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "A", lastThreadTitle: nil, threadTitle: "  "))
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "A", lastThreadTitle: nil, threadTitle: nil))
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "A", lastThreadTitle: nil, threadTitle: "A"))
        // The user renamed the card: stop following.
        XCTAssertNil(AgentMonitor.followedTitle(cardTitle: "My name", lastThreadTitle: "Old thread",
                                                threadTitle: "New thread"))
    }

    func testOldCardJSONHasNoTitleFollowing() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","boardID":"6F9619FF-8B86-D011-B42D-00C04FC964FE","columnID":"6F9619FF-8B86-D011-B42D-00C04FC964FD","title":"Old","notes":"","priority":0,"labels":[],"sortOrder":0,"createdAt":0,"updatedAt":0,"dirty":false,"pendingArchive":false}"#
        let card = try JSONDecoder().decode(Card.self, from: Data(json.utf8))
        XCTAssertNil(card.titleFollowsThread)
    }

    // MARK: MCP

    func testStartAgentProjectArgSetsCardProject() async throws {
        let store = AppStore(fileURL: fileURL)
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.t3Projects = { [self.repo, self.other] }
        let board = store.addBoard(Board(name: "Plain", columns: Board.personalColumns()))
        let card = try XCTUnwrap(store.addCard(title: "Do it", boardID: board.id, columnID: board.columns[0].id))

        let noProject = await r.call(name: "clawban_start_agent", arguments: ["card": card.id.uuidString])
        XCTAssertTrue(noProject.isError)
        XCTAssertTrue(noProject.text.contains("no T3 Code project"), noProject.text)

        let unknown = await r.call(name: "clawban_start_agent", arguments: ["card": card.id.uuidString, "project": "nope"])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(unknown.text.contains("No T3 Code project"), unknown.text)
        XCTAssertNil(store.card(card.id)?.t3)

        // No AgentMonitor here, so the start itself fails after the project is saved on the card.
        let res = await r.call(name: "clawban_start_agent", arguments: ["card": card.id.uuidString, "project": "OTHER"])
        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.text.contains("Agents aren't available"), res.text)
        XCTAssertEqual(store.card(card.id)?.t3?.projectID, "p-other")
        XCTAssertEqual(store.card(card.id)?.t3?.baseBranch, "main")

        let schema = ToolRouter.tools.first { $0["name"] as? String == "clawban_start_agent" }?["inputSchema"] as? [String: Any]
        XCTAssertNotNil((schema?["properties"] as? [String: Any])?["project"])
    }
}
