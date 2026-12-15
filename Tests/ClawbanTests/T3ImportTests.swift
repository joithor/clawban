import XCTest
@testable import Clawban

/// Import T3 Session: listing every project's threads, which ones are offered, and the card an import makes.
/// Fakes only: no test runs the real `t3` CLI.
@MainActor
final class T3ImportTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-t3import-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let project = T3Project(id: "proj-1", title: "Trailhead", workspaceRoot: "/tmp/trailhead")
    private let link = T3Link(projectID: "proj-1", projectTitle: "Trailhead", workspaceRoot: "/tmp/trailhead")

    private func thread(_ id: String, title: String = "Fix login", status: AgentStatus = .completed,
                        prs: [PullRequestRef] = [], updated: TimeInterval = 0, project: String? = "proj-1",
                        parent: String? = nil) -> T3ThreadSummary {
        T3ThreadSummary(id: id, title: title, status: status, link: "https://app.t3.codes/threads/\(id)",
                        updatedAt: Date(timeIntervalSince1970: updated), projectID: project, pullRequests: prs,
                        parentThreadID: parent)
    }

    private func pr(_ n: Int, _ state: String) -> PullRequestRef {
        PullRequestRef(number: n, url: "https://github.com/acme/trailhead/pull/\(n)", state: state)
    }

    private func projectBoard(_ store: AppStore, name: String = "Trailhead") -> Board {
        store.addBoard(Board(name: name, columns: Board.projectColumns()))
    }

    private func linearBoard(_ store: AppStore) -> Board {
        let sync = LinearSync(store: store)
        let b = store.addBoard(Board(name: "Eng", columns: [],
                                     linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")))
        sync.reconcileColumns(boardID: b.id, states: [
            LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: nil),
            LinearState(id: "s-prog", name: "In Progress", type: "started", position: 2, color: nil),
            LinearState(id: "s-done", name: "Done", type: "completed", position: 3, color: nil),
        ])
        return store.board(b.id)!
    }

    // MARK: Listing

    func testParseThreadList() throws {
        let json = """
        [
          {"threadId": "mcp:AAA-1", "projectId": "proj-1", "title": "[🦞 Trailhead] Fix login", "status": "running",
           "link": "https://app.t3.codes/threads/mcp:AAA-1", "settled": false, "parentThreadId": null,
           "pullRequests": [{"host": "github", "number": 7, "repository": "acme/trailhead", "source": "agent",
                             "state": "open", "url": "https://github.com/acme/trailhead/pull/7"},
                            {"number": 8}],
           "createdAt": "2026-12-01T10:00:00.000Z", "updatedAt": "2026-12-02T11:30:00.500Z"},
          {"threadId": "bbb", "title": "  ", "status": "something-new", "parentThreadId": "mcp:AAA-1",
           "settled": true},
          {"title": "no id"},
          {"threadId": ""}
        ]
        """
        let list = try XCTUnwrap(T3Client.parseThreadList(json))
        XCTAssertEqual(list.map(\.id), ["mcp:AAA-1", "bbb"])
        let a = list[0]
        XCTAssertEqual(a.title, "[🦞 Trailhead] Fix login")
        XCTAssertEqual(a.status, .running)
        XCTAssertEqual(a.projectID, "proj-1")
        XCTAssertEqual(a.link, "https://app.t3.codes/threads/mcp:AAA-1")
        XCTAssertEqual(a.settled, false)
        XCTAssertNil(a.parentThreadID)
        XCTAssertEqual(a.pullRequests, [PullRequestRef(number: 7, url: "https://github.com/acme/trailhead/pull/7",
                                                       state: "open", repository: "acme/trailhead")],
                       "PRs without a number and url are dropped")
        XCTAssertEqual(a.createdAt, LinearDates.parse("2026-12-01T10:00:00.000Z"))
        XCTAssertNotNil(a.createdAt)
        XCTAssertNotNil(a.updatedAt)
        let b = list[1]
        XCTAssertEqual(b.title, "Untitled", "A blank title reads Untitled")
        XCTAssertEqual(b.status, .unknown)
        XCTAssertNil(b.projectID)
        XCTAssertEqual(b.settled, true)
        XCTAssertEqual(b.parentThreadID, "mcp:AAA-1")
        XCTAssertNil(T3Client.parseThreadList("not json"))
        XCTAssertNil(T3Client.parseThreadList("{\"threadId\": \"x\"}"))
    }

    func testAllThreadsMergesProjectsNewestFirstAndCollectsErrors() async {
        let projects = [
            T3Project(id: "p1", title: "One", workspaceRoot: "/a"),
            T3Project(id: "p2", title: "Two", workspaceRoot: "/b"),
            T3Project(id: "p3", title: "Broken", workspaceRoot: "/c"),
        ]
        let listing = await T3Client.allThreads(projects: projects) { id in
            switch id {
            case "p1":
                return [T3ThreadSummary(id: "old", title: "Old", status: .completed, updatedAt: Date(timeIntervalSince1970: 10)),
                        T3ThreadSummary(id: "new", title: "New", status: .running, updatedAt: Date(timeIntervalSince1970: 30))]
            case "p2":
                return [T3ThreadSummary(id: "mid", title: "Mid", status: .idle, updatedAt: Date(timeIntervalSince1970: 20),
                                        projectID: "explicit"),
                        T3ThreadSummary(id: "undated", title: "Undated", status: .idle)]
            default:
                throw T3Error(message: "t3 exited 1")
            }
        }
        XCTAssertEqual(listing.threads.map(\.id), ["new", "mid", "old", "undated"])
        XCTAssertEqual(listing.threads.first { $0.id == "new" }?.projectID, "p1", "Missing project ids are filled in")
        XCTAssertEqual(listing.threads.first { $0.id == "mid" }?.projectID, "explicit", "A listed project id is kept")
        XCTAssertEqual(listing.errors, ["Broken: t3 exited 1"])

        let empty = await T3Client.allThreads(projects: []) { _ in XCTFail("No projects, no listing"); return [] }
        XCTAssertTrue(empty.threads.isEmpty)
        XCTAssertTrue(empty.errors.isEmpty)
    }

    // MARK: Ids and references

    func testKeyAndThreadReference() {
        XCTAssertEqual(T3Import.key("mcp:ABC-1"), "abc-1")
        XCTAssertEqual(T3Import.key(" abc-1 "), "abc-1")
        XCTAssertEqual(T3Import.threadReference("https://app.t3.codes/threads/mcp:abc-1"), "mcp:abc-1")
        XCTAssertEqual(T3Import.threadReference("https://app.t3.codes/threads/abc-1/"), "abc-1")
        XCTAssertEqual(T3Import.threadReference("  abc-1\n"), "abc-1")
        XCTAssertNil(T3Import.threadReference("   "))
    }

    // MARK: Rows

    func testRowsHideMatesAndSubThreadsAndMarkThreadsOnCards() throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store)
        store.setMate(MateLink(threadID: "mate-1"), for: board.id)
        var onCard = try XCTUnwrap(store.addCard(title: "Existing", boardID: board.id,
                                                 columnID: board.column(for: .todo)!.id))
        onCard.agent = CardAgent(threadID: "mcp:taken-1")
        store.updateCard(onCard)
        var archived = try XCTUnwrap(store.addCard(title: "Going", boardID: board.id,
                                                   columnID: board.column(for: .todo)!.id))
        archived.agent = CardAgent(threadID: "freed-1")
        archived.pendingArchive = true
        store.updateCard(archived)

        let threads = [
            thread("taken-1", updated: 10),            // on a card under its mcp: id
            thread("mcp:mate-1", updated: 50),       // the board's mate
            thread("free-1", updated: 30),
            thread("child-1", updated: 40, parent: "free-1"),
            thread("freed-1", updated: 20),            // its card is being deleted, so it's free again
            thread("other", updated: 5, project: "elsewhere"),
        ]
        let rows = T3Import.rows(threads: threads, projects: [project], data: store.data)
        XCTAssertEqual(rows.map(\.id), ["free-1", "freed-1", "taken-1", "other"], "Newest first, mates and sub-threads hidden")
        XCTAssertEqual(rows.first { $0.id == "taken-1" }?.onCard, T3Import.OnCard(cardID: onCard.id, board: "Trailhead"))
        XCTAssertNil(rows.first { $0.id == "free-1" }?.onCard)
        XCTAssertNil(rows.first { $0.id == "freed-1" }?.onCard)
        XCTAssertEqual(rows.first { $0.id == "free-1" }?.projectTitle, "Trailhead")
        XCTAssertNil(rows.first { $0.id == "other" }?.projectTitle)

        let row = try XCTUnwrap(rows.first { $0.id == "free-1" })
        XCTAssertTrue(T3Import.matches(row, query: "login trail"))
        XCTAssertTrue(T3Import.matches(row, query: ""))
        XCTAssertFalse(T3Import.matches(row, query: "signup"))
    }

    // MARK: Columns

    func testColumnFollowsThreadState() {
        let board = Board(name: "B", columns: Board.projectColumns())
        func role(_ t: T3ThreadSummary) -> ColumnRole? { T3Import.column(for: t, board: board, columnID: nil)?.role }
        XCTAssertEqual(role(thread("a", status: .running)), .inProgress)
        XCTAssertEqual(role(thread("a", status: .waiting)), .inProgress)
        XCTAssertEqual(role(thread("a", status: .completed, prs: [pr(1, "open"), pr(2, "merged")])), .review)
        XCTAssertEqual(role(thread("a", status: .completed, prs: [pr(1, "merged"), pr(2, "closed")])), .done)
        XCTAssertEqual(role(thread("a", status: .completed, prs: [pr(1, "closed")])), .todo)
        XCTAssertEqual(role(thread("a", status: .idle)), .todo)

        let personal = Board(name: "P", columns: Board.personalColumns())
        XCTAssertEqual(T3Import.column(for: thread("a", prs: [pr(1, "open")]), board: personal, columnID: nil)?.role,
                       .inProgress, "No In Review column: an open PR goes to In Progress")
        let done = personal.column(for: .done)!
        XCTAssertEqual(T3Import.column(for: thread("a", status: .running), board: personal, columnID: done.id)?.id, done.id,
                       "An explicit column wins")
        let bare = Board(name: "X", columns: [BoardColumn(name: "Stuff", role: .backlog, colorHex: "#000000")])
        XCTAssertEqual(T3Import.column(for: thread("a", status: .running), board: bare, columnID: nil)?.name, "Stuff",
                       "No matching or To Do column: the first column")
    }

    // MARK: Store import

    func testImportMakesHandsOffCardThatFollowsThread() throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store)
        let t = thread("mcp:abc-1", title: "[🦞 Old board] Fix login", status: .completed, prs: [pr(4, "open")], updated: 100)
        let card = try store.importT3Thread(t, t3: link, boardID: board.id)

        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(saved.title, "Fix login", "The 🦞 mark isn't part of the card title")
        XCTAssertEqual(saved.columnID, board.column(for: .review)?.id)
        XCTAssertEqual(saved.t3?.projectID, "proj-1")
        XCTAssertEqual(saved.mateHandsOff, true)
        XCTAssertEqual(saved.titleFollowsThread, true)
        XCTAssertTrue(saved.notes.contains("https://app.t3.codes/threads/mcp:abc-1"), saved.notes)
        XCTAssertTrue(saved.notes.hasPrefix("Imported from T3"))
        XCTAssertFalse(saved.dirty, "Personal boards don't sync")
        let agent = try XCTUnwrap(saved.agent)
        XCTAssertEqual(agent.threadID, "mcp:abc-1")
        XCTAssertNil(agent.titlePrefixed, "The user's thread is never renamed")
        XCTAssertEqual(agent.threadTitle, "[🦞 Old board] Fix login")
        XCTAssertEqual(agent.pullRequests, [pr(4, "open")])
        XCTAssertEqual(agent.status, .completed)
        XCTAssertEqual(store.selectedCardID, card.id)

        let running = try store.importT3Thread(thread("run-1", title: "", status: .running), t3: link, boardID: board.id)
        XCTAssertEqual(running.columnID, board.column(for: .inProgress)?.id)
        XCTAssertEqual(store.card(running.id)?.title, "Untitled T3 session")
    }

    func testImportRefusesMatesAndClaimedThreads() throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store)
        store.setMate(MateLink(threadID: "mcp:mate-1"), for: board.id)
        XCTAssertThrowsError(try store.importT3Thread(thread("mate-1"), t3: link, boardID: board.id)) {
            XCTAssertTrue($0.localizedDescription.contains("mate"), $0.localizedDescription)
        }
        _ = try store.importT3Thread(thread("abc-1"), t3: link, boardID: board.id)
        XCTAssertThrowsError(try store.importT3Thread(thread("mcp:abc-1"), t3: link, boardID: board.id)) {
            XCTAssertTrue($0.localizedDescription.contains("already on"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try store.importT3Thread(thread("x"), t3: link, boardID: UUID()))
        XCTAssertEqual(store.cards(in: board.id).count, 1)
    }

    func testImportOnLinearBoardMakesDirtyCard() throws {
        let store = AppStore(fileURL: fileURL)
        let board = linearBoard(store)
        let card = try store.importT3Thread(thread("lin-1", prs: [pr(9, "open")]), t3: link, boardID: board.id)
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertTrue(saved.dirty, "Becomes a Linear issue on the next sync")
        XCTAssertNil(saved.linear)
        XCTAssertEqual(saved.columnID, board.column(for: .inProgress)?.id, "No In Review column on this board")
        XCTAssertTrue(saved.notes.contains("https://app.t3.codes/threads/lin-1"))
    }

    // MARK: MCP

    private func router(_ store: AppStore, threads: [T3ThreadSummary]) -> ToolRouter {
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.t3Projects = { [self.project] }
        r.t3Threads = { _ in T3ThreadListing(threads: threads) }
        r.detectBranch = { _ in "main" }
        r.opener = { _ in true }
        return r
    }

    func testMCPImportsThread() async throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store, name: "Plan")
        let r = router(store, threads: [thread("mcp:abc-1", title: "[🦞 Plan] Ship it", status: .running)])
        let res = await r.call(name: "clawban_import_t3_thread",
                               arguments: ["thread": "https://app.t3.codes/threads/abc-1", "board": "plan"],
                               context: ToolContext())
        XCTAssertFalse(res.isError, res.text)
        let card = try XCTUnwrap(store.cards(in: board.id).first)
        XCTAssertEqual(card.title, "Ship it")
        XCTAssertEqual(card.agent?.threadID, "mcp:abc-1")
        XCTAssertEqual(card.columnID, board.column(for: .inProgress)?.id)
        XCTAssertEqual(card.t3?.projectID, "proj-1")
        XCTAssertEqual(card.t3?.baseBranch, "main")
        XCTAssertEqual(card.mateHandsOff, true)
        XCTAssertNil(card.agent?.titlePrefixed)
        XCTAssertEqual((res.data as? [String: Any])?["thread_id"] as? String, "mcp:abc-1")
        XCTAssertTrue(res.text.contains("clawban://card/\(card.id.uuidString)"), res.text)

        let column = await r.call(name: "clawban_import_t3_thread",
                                  arguments: ["thread": "def-2", "board": "plan", "column": "done"], context: ToolContext())
        XCTAssertTrue(column.isError, "Unknown thread")
        XCTAssertTrue(column.text.contains("No T3 thread"), column.text)
    }

    func testMCPRefusesThreadOnCardAndMate() async throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store, name: "Plan")
        store.setMate(MateLink(threadID: "mate-1"), for: board.id)
        let r = router(store, threads: [thread("abc-1"), thread("mate-1")])
        final class Counter { var n = 0 }
        let counter = Counter()
        let threads = [thread("abc-1"), thread("mate-1")]
        r.t3Threads = { _ in counter.n += 1; return T3ThreadListing(threads: threads) }

        let first = await r.call(name: "clawban_import_t3_thread", arguments: ["thread": "abc-1", "board": "plan"],
                                 context: ToolContext())
        XCTAssertFalse(first.isError, first.text)
        XCTAssertEqual(counter.n, 1)

        let again = await r.call(name: "clawban_import_t3_thread", arguments: ["thread": "mcp:abc-1", "board": "plan"],
                                 context: ToolContext())
        XCTAssertTrue(again.isError)
        XCTAssertTrue(again.text.contains("already on board \"Plan\""), again.text)

        let mate = await r.call(name: "clawban_import_t3_thread", arguments: ["thread": "mate-1", "board": "plan"],
                                  context: ToolContext())
        XCTAssertTrue(mate.isError)
        XCTAssertTrue(mate.text.contains("mate"), mate.text)
        XCTAssertEqual(counter.n, 1, "Refusals don't list T3")
        XCTAssertEqual(store.cards(in: board.id).count, 1)

        let missing = await r.call(name: "clawban_import_t3_thread", arguments: ["board": "plan"], context: ToolContext())
        XCTAssertTrue(missing.isError)
    }

    func testMCPImportWithHandsOffFalseIsManagedByMate() async throws {
        let store = AppStore(fileURL: fileURL)
        let board = projectBoard(store, name: "Misc")
        let r = router(store, threads: [thread("mcp:job-1", title: "Slack job", status: .running)])
        let res = await r.call(name: "clawban_import_t3_thread",
                               arguments: ["thread": "mcp:job-1", "board": "Misc", "hands_off": false],
                               context: ToolContext())
        XCTAssertFalse(res.isError, res.text)
        let card = try XCTUnwrap(store.cards(in: board.id).first)
        XCTAssertFalse(card.isHandsOff)
        XCTAssertNil(card.mateHandsOff)
        XCTAssertTrue(res.text.contains("managed by the board's mate"), res.text)

        let move = await r.call(name: "clawban_update_card",
                                arguments: ["board": "Misc", "card": card.id.uuidString, "column": "In Review"],
                                context: ToolContext())
        XCTAssertFalse(move.isError, "Managed imported card can be updated by the mate: \(move.text)")
    }
}
