import XCTest
@testable import Clawban

/// Fake Linear GraphQL endpoint: answers states/issues/create/update/archive from canned data and records every
/// operation. Tests hand LinearSync a client on a session using this protocol, so nothing reaches Linear.
final class FakeLinearProtocol: URLProtocol {
    struct Call { var op: String; var variables: [String: Any] }
    nonisolated(unsafe) static var calls: [Call] = []
    nonisolated(unsafe) static var issues: [[String: Any]] = []
    nonisolated(unsafe) static var created = 0
    /// The project's milestones: listed by `projectMilestones(`, added to by creates and changed by updates.
    nonisolated(unsafe) static var milestones: [[String: Any]] = []
    nonisolated(unsafe) static var milestonesCreated = 0
    static let defaultMilestones: [[String: Any]] = [
        ["id": "ms-1", "name": "Alpha", "description": "first", "updatedAt": "2026-12-05T10:00:00.000Z"],
        ["id": "ms-2", "name": "Beta", "description": NSNull(), "updatedAt": NSNull()],
    ]
    static let lock = NSLock()

    static func reset(issues: [[String: Any]] = [], milestones: [[String: Any]]? = nil) {
        lock.lock(); defer { lock.unlock() }
        calls = []; self.issues = issues; created = 0
        self.milestones = milestones ?? defaultMilestones; milestonesCreated = 0
    }

    static func setIssues(_ list: [[String: Any]]) { lock.lock(); defer { lock.unlock() }; issues = list }
    static func setMilestones(_ list: [[String: Any]]) { lock.lock(); defer { lock.unlock() }; milestones = list }
    static func clearCalls() { lock.lock(); defer { lock.unlock() }; calls = [] }
    static var callList: [Call] { lock.lock(); defer { lock.unlock() }; return calls }

    static var ops: [String] { lock.lock(); defer { lock.unlock() }; return calls.map(\.op) }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeLinearProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                body.append(buf, count: n)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let q = json["query"] as? String ?? ""
        let vars = json["variables"] as? [String: Any] ?? [:]
        let data: [String: Any]
        Self.lock.lock()
        let stamp = "2026-12-05T10:00:00.000Z"
        if q.contains("projectMilestoneCreate") {
            Self.calls.append(Call(op: "milestoneCreate", variables: vars))
            Self.milestonesCreated += 1
            let input = vars["input"] as? [String: Any] ?? [:]
            let m: [String: Any] = ["id": Self.milestonesCreated == 1 ? "ms-new" : "ms-new-\(Self.milestonesCreated)",
                                    "name": input["name"] ?? "", "description": input["description"] ?? NSNull(),
                                    "updatedAt": stamp]
            Self.milestones.append(m)
            data = ["projectMilestoneCreate": ["success": true, "projectMilestone": m]]
        } else if q.contains("projectMilestoneUpdate") {
            Self.calls.append(Call(op: "milestoneUpdate", variables: vars))
            let id = vars["id"] as? String ?? "?"
            let input = vars["input"] as? [String: Any] ?? [:]
            let m: [String: Any] = ["id": id, "name": input["name"] ?? "", "description": input["description"] ?? NSNull(),
                                    "updatedAt": stamp]
            if let i = Self.milestones.firstIndex(where: { $0["id"] as? String == id }) { Self.milestones[i] = m }
            data = ["projectMilestoneUpdate": ["success": true, "projectMilestone": m]]
        } else if q.contains("projectMilestones(") {
            Self.calls.append(Call(op: "milestones", variables: vars))
            data = ["project": ["url": "https://linear.app/x/project/p", "projectMilestones": ["nodes": Self.milestones]]]
        } else if q.contains("issueCreate") {
            Self.created += 1
            let n = 100 + Self.created
            Self.calls.append(Call(op: "create", variables: vars))
            data = ["issueCreate": ["success": true, "issue": ["id": "new-\(n)", "identifier": "ENG-\(n)",
                                                              "url": "https://linear.app/x/ENG-\(n)", "updatedAt": stamp]]]
        } else if q.contains("issueUpdate") {
            Self.calls.append(Call(op: "update", variables: vars))
            let id = vars["id"] as? String ?? "?"
            data = ["issueUpdate": ["success": true, "issue": ["id": id, "identifier": "ENG-\(id)",
                                                              "url": "https://linear.app/x/\(id)", "updatedAt": stamp]]]
        } else if q.contains("issueArchive") {
            Self.calls.append(Call(op: "archive", variables: vars))
            data = ["issueArchive": ["success": true]]
        } else if q.contains("states(") {
            Self.calls.append(Call(op: "states", variables: vars))
            data = ["team": ["states": ["nodes": [
                ["id": "s-todo", "name": "Todo", "type": "unstarted", "position": 1, "color": "#aaaaaa"],
                ["id": "s-prog", "name": "In Progress", "type": "started", "position": 2, "color": "#ffcc00"],
                ["id": "s-done", "name": "Done", "type": "completed", "position": 3, "color": "#5e6ad2"],
            ]]]]
        } else if q.contains("issues(") {
            Self.calls.append(Call(op: "issues", variables: vars))
            data = ["issues": ["nodes": Self.issues, "pageInfo": ["hasNextPage": false]]]
        } else {
            Self.calls.append(Call(op: "other", variables: vars))
            data = [:]
        }
        Self.lock.unlock()
        let out = try! JSONSerialization.data(withJSONObject: ["data": data])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: out)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Local-only cards on Linear boards: never pushed, archived or pulled away; the session sheets' per-board choice.
@MainActor
final class LocalOnlyCardTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-localonly-\(UUID()).json")
        FakeLinearProtocol.reset()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let link = T3Link(projectID: "proj-1", projectTitle: "Trailhead", workspaceRoot: "/tmp/trailhead")
    private let fakeClient = LinearClient(apiKey: "fake", session: FakeLinearProtocol.session())

    /// A store with a Linear board and a sync engine whose automatic push is off (the test drives every pass with
    /// the fake client). `pushes` counts the store's requests for a push.
    private func setUpLinear() -> (AppStore, LinearSync, Board, Counter) {
        let store = AppStore(fileURL: fileURL)
        let sync = LinearSync(store: store)
        let counter = Counter()
        store.onLocalLinearChange = { counter.n += 1 }
        let b = store.addBoard(Board(name: "Eng", columns: [],
                                     linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")))
        sync.reconcileColumns(boardID: b.id, states: [
            LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: nil),
            LinearState(id: "s-prog", name: "In Progress", type: "started", position: 2, color: nil),
            LinearState(id: "s-done", name: "Done", type: "completed", position: 3, color: nil),
        ])
        counter.n = 0
        return (store, sync, store.board(b.id)!, counter)
    }

    final class Counter { var n = 0 }

    private func thread(_ id: String) -> T3ThreadSummary {
        T3ThreadSummary(id: id, title: "Fix login", status: .completed, link: "https://app.t3.codes/threads/\(id)",
                        updatedAt: Date(timeIntervalSince1970: 0), projectID: "proj-1")
    }

    // MARK: AppStore

    func testRenameCardCleansTheTitleIgnoresNoOpsAndSyncs() throws {
        let (store, _, board, pushes) = setUpLinear()
        let todo = try XCTUnwrap(board.column(for: .todo)).id
        let id = try XCTUnwrap(store.addCard(title: "Local", boardID: board.id, columnID: todo, localOnly: true)).id
        store.renameCard(id, to: " \n ")
        XCTAssertEqual(store.card(id)?.title, "Local", "An empty title is ignored")
        store.renameCard(id, to: " New\ntitle ")
        XCTAssertEqual(store.card(id)?.title, "New title")
        XCTAssertEqual(pushes.n, 0)

        let synced = try XCTUnwrap(store.addCard(title: "Synced", boardID: board.id, columnID: todo)).id
        let before = pushes.n
        store.renameCard(synced, to: "Synced")
        XCTAssertEqual(pushes.n, before, "Unchanged: nothing to push")
        store.renameCard(synced, to: "Renamed")
        XCTAssertEqual(store.card(synced)?.dirty, true)
        XCTAssertGreaterThan(pushes.n, before)
    }

    func testRenameBoardAndColumnStayLocalAndLinearColumnsKeepTheirNames() throws {
        let (store, _, board, pushes) = setUpLinear()
        store.renameBoard(board.id, to: "  ")
        XCTAssertEqual(store.board(board.id)?.name, board.name, "An empty name is ignored")
        store.renameBoard(board.id, to: " New name ")
        XCTAssertEqual(store.board(board.id)?.name, "New name")
        store.renameColumn(board.columns[0].id, boardID: board.id, to: "Mine")
        XCTAssertEqual(store.board(board.id)?.columns, board.columns, "Linear names its own states")
        XCTAssertEqual(pushes.n, 0)

        let personal = Board(name: "Chores", columns: Board.personalColumns())
        store.addBoard(personal)
        store.renameColumn(personal.columns[0].id, boardID: personal.id, to: "Someday")
        let renamed = try XCTUnwrap(store.board(personal.id)?.columns.first)
        XCTAssertEqual(renamed.name, "Someday")
        XCTAssertEqual(renamed.role, personal.columns[0].role)
    }

    func testLocalOnlyCardIsNeverDirtyAndNeverRequestsAPush() throws {
        let (store, _, board, pushes) = setUpLinear()
        let todo = try XCTUnwrap(board.column(for: .todo)).id
        let done = try XCTUnwrap(board.column(for: .done)).id
        let card = try XCTUnwrap(store.addCard(title: "Local", boardID: board.id, columnID: todo, localOnly: true))
        XCTAssertEqual(card.localOnly, true)
        XCTAssertFalse(card.dirty)

        var edited = try XCTUnwrap(store.card(card.id))
        edited.title = "Local, renamed"
        edited.notes = "notes"
        store.updateCard(edited)
        store.moveCard(card.id, toColumn: done)
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(saved.title, "Local, renamed")
        XCTAssertEqual(saved.columnID, done)
        XCTAssertFalse(saved.dirty)
        XCTAssertEqual(pushes.n, 0, "No sync requested for a local-only card")

        store.deleteCard(card.id)
        XCTAssertNil(store.card(card.id), "Deleted at once: no tombstone, nothing to archive")
        XCTAssertEqual(pushes.n, 0)

        // A synced card on the same board still gets marked.
        let synced = try XCTUnwrap(store.addCard(title: "Synced", boardID: board.id, columnID: todo))
        XCTAssertTrue(synced.dirty)
        XCTAssertNil(synced.localOnly)
        XCTAssertEqual(pushes.n, 1)
    }

    func testLocalOnlyIgnoredOnPersonalBoards() throws {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "P", columns: Board.personalColumns()))
        let card = try XCTUnwrap(store.addCard(title: "x", boardID: board.id, columnID: board.columns[0].id, localOnly: true))
        XCTAssertNil(card.localOnly, "Nothing syncs on a personal board, so nothing to mark")
    }

    func testUpdateCardCannotFlipLocalOnly() throws {
        let (store, _, board, _) = setUpLinear()
        let card = try XCTUnwrap(store.addCard(title: "L", boardID: board.id, columnID: board.columns[0].id, localOnly: true))
        let stale = try XCTUnwrap(store.card(card.id))
        XCTAssertTrue(store.createLinearTicket(for: card.id))
        var c = stale
        c.priority = .high
        store.updateCard(c)
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertNil(saved.localOnly, "A stale copy doesn't make the card local again")
        XCTAssertTrue(saved.dirty)
    }

    func testCreateLinearTicketConvertsOneWay() throws {
        let (store, _, board, pushes) = setUpLinear()
        let card = try XCTUnwrap(store.addCard(title: "L", boardID: board.id, columnID: board.columns[0].id, localOnly: true))
        XCTAssertTrue(store.createLinearTicket(for: card.id))
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertNil(saved.localOnly)
        XCTAssertFalse(saved.isLocalOnly)
        XCTAssertTrue(saved.dirty, "The next sync creates the issue")
        XCTAssertEqual(pushes.n, 1)
        XCTAssertFalse(store.createLinearTicket(for: card.id), "Already synced")

        let personal = store.addBoard(Board(name: "P", columns: Board.personalColumns()))
        let p = try XCTUnwrap(store.addCard(title: "p", boardID: personal.id, columnID: personal.columns[0].id))
        XCTAssertFalse(store.createLinearTicket(for: p.id), "Personal boards have no Linear")
    }

    func testAddQuickTaskRespectsFlagAndBoardDefault() throws {
        let (store, _, board, _) = setUpLinear()
        let on = try XCTUnwrap(store.addQuickTask(prompt: "With ticket", boardID: board.id, t3: link, handsOff: true))
        XCTAssertTrue(on.dirty, "nil board choice means on: today's behaviour")
        XCTAssertNil(on.localOnly)

        let off = try XCTUnwrap(store.addQuickTask(prompt: "No ticket", boardID: board.id, t3: link, handsOff: true,
                                                   createLinearIssue: false))
        let savedOff = try XCTUnwrap(store.card(off.id))
        XCTAssertEqual(savedOff.localOnly, true)
        XCTAssertFalse(savedOff.dirty)
        XCTAssertEqual(savedOff.titleFollowsThread, true)
        XCTAssertNil(store.board(board.id)?.createTicketForSessions, "Passing the flag doesn't change the default")

        store.setCreateTicketForSessions(false, for: board.id)
        XCTAssertEqual(store.board(board.id)?.createTicketForSessions, false)
        let byDefault = try XCTUnwrap(store.addQuickTask(prompt: "Default", boardID: board.id, t3: link, handsOff: true))
        XCTAssertEqual(store.card(byDefault.id)?.localOnly, true, "Follows the remembered choice")
        let forced = try XCTUnwrap(store.addQuickTask(prompt: "Forced", boardID: board.id, t3: link, handsOff: true,
                                                      createLinearIssue: true))
        XCTAssertTrue(try XCTUnwrap(store.card(forced.id)).dirty)

        store.setCreateTicketForSessions(true, for: board.id)
        XCTAssertNil(store.board(board.id)?.createTicketForSessions, "On is stored as nil")
    }

    func testRememberedChoiceOnlyOnLinearBoards() {
        let store = AppStore(fileURL: fileURL)
        let personal = store.addBoard(Board(name: "P", columns: Board.personalColumns()))
        store.setCreateTicketForSessions(false, for: personal.id)
        XCTAssertNil(store.board(personal.id)?.createTicketForSessions)
    }

    func testImportT3ThreadRespectsFlagAndBoardDefault() throws {
        let (store, _, board, _) = setUpLinear()
        let off = try store.importT3Thread(thread("a-1"), t3: link, boardID: board.id, createLinearIssue: false)
        XCTAssertEqual(store.card(off.id)?.localOnly, true)
        XCTAssertEqual(store.card(off.id)?.dirty, false)
        XCTAssertEqual(store.card(off.id)?.mateHandsOff, true)

        store.setCreateTicketForSessions(false, for: board.id)
        let byDefault = try store.importT3Thread(thread("a-2"), t3: link, boardID: board.id)
        XCTAssertEqual(store.card(byDefault.id)?.localOnly, true)
        let on = try store.importT3Thread(thread("a-3"), t3: link, boardID: board.id, createLinearIssue: true)
        XCTAssertEqual(store.card(on.id)?.dirty, true)
        XCTAssertNil(store.card(on.id)?.localOnly)
    }

    // MARK: LinearSync (fake GraphQL session)

    func testSyncSkipsLocalOnlyForCreateUpdateAndArchive() async throws {
        let (store, sync, board, _) = setUpLinear()
        let todo = board.columns[0].id
        let local = try XCTUnwrap(store.addCard(title: "Local", boardID: board.id, columnID: todo, localOnly: true))
        // Even if a local-only card were dirty or tombstoned somehow, sync leaves Linear alone.
        let odd = try XCTUnwrap(store.addCard(title: "Odd", boardID: board.id, columnID: todo, localOnly: true))
        let gone = try XCTUnwrap(store.addCard(title: "Gone", boardID: board.id, columnID: todo, localOnly: true))
        store.syncMutate { data in
            for i in data.cards.indices where data.cards[i].id == odd.id { data.cards[i].dirty = true }
            for i in data.cards.indices where data.cards[i].id == gone.id {
                data.cards[i].pendingArchive = true
                data.cards[i].linear = CardLinear(issueID: "zz", identifier: "ENG-0", url: "https://linear.app/x/0")
            }
        }
        let synced = try XCTUnwrap(store.addCard(title: "Synced", boardID: board.id, columnID: todo))

        try await sync.sync(boardID: board.id, client: fakeClient)

        let creates = FakeLinearProtocol.calls.filter { $0.op == "create" }
        XCTAssertEqual(creates.count, 1, "Only the synced card")
        XCTAssertEqual((creates.first?.variables["input"] as? [String: Any])?["title"] as? String, "Synced")
        XCTAssertFalse(FakeLinearProtocol.ops.contains("update"))
        XCTAssertFalse(FakeLinearProtocol.ops.contains("archive"))
        XCTAssertNil(store.card(local.id)?.linear)
        XCTAssertNil(store.card(odd.id)?.linear)
        XCTAssertNil(store.card(gone.id), "The tombstone is dropped without archiving")

        // Pull with no issues at all: the synced card leaves scope, the local-only ones stay.
        XCTAssertNil(store.card(synced.id), "Its issue wasn't in the pull, so it left the board")
        XCTAssertNotNil(store.card(local.id))
        XCTAssertNotNil(store.card(odd.id))
    }

    func testPullNeverRemovesLocalOnlyCards() throws {
        let (store, sync, board, _) = setUpLinear()
        let local = try XCTUnwrap(store.addCard(title: "Local", boardID: board.id, columnID: board.columns[0].id,
                                                localOnly: true))
        // Even with a stray issue link, a local-only card isn't treated as synced.
        store.syncMutate { data in
            for i in data.cards.indices where data.cards[i].id == local.id {
                data.cards[i].linear = CardLinear(issueID: "gone", identifier: "ENG-9", url: "https://linear.app/x/9")
            }
        }
        sync.pull(boardID: board.id, issues: [])
        XCTAssertNotNil(store.card(local.id))
    }

    func testConvertedCardIsCreatedOnNextSync() async throws {
        let (store, sync, board, _) = setUpLinear()
        let card = try XCTUnwrap(store.addCard(title: "Later", boardID: board.id, columnID: board.columns[1].id,
                                               localOnly: true))
        try await sync.sync(boardID: board.id, client: fakeClient)
        XCTAssertFalse(FakeLinearProtocol.ops.contains("create"))

        XCTAssertTrue(store.createLinearTicket(for: card.id))
        // The pull returns the new issue, like Linear would.
        FakeLinearProtocol.reset(issues: [[
            "id": "new-101", "identifier": "ENG-101", "title": "Later", "description": NSNull(), "priority": 0,
            "url": "https://linear.app/x/ENG-101", "updatedAt": "2026-12-05T10:00:00.000Z", "dueDate": NSNull(),
            "sortOrder": 1, "archivedAt": NSNull(), "state": ["id": "s-prog"], "project": NSNull(),
            "labels": ["nodes": []],
        ]])
        try await sync.sync(boardID: board.id, client: fakeClient)
        XCTAssertEqual(FakeLinearProtocol.ops.filter { $0 == "create" }.count, 1)
        let saved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(saved.linear?.identifier, "ENG-101")
        XCTAssertFalse(saved.dirty)
        XCTAssertEqual(store.cards(in: board.id).count, 1, "No duplicate from the pull")
    }

    // MARK: Decoding

    func testOldCardAndBoardJSONDecode() throws {
        var card = Card(boardID: UUID(), columnID: UUID(), title: "Old")
        card.localOnly = true
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(card)) as? [String: Any])
        XCTAssertEqual(obj["localOnly"] as? Bool, true)
        obj.removeValue(forKey: "localOnly")
        let old = try AppStore.decoder.decode(Card.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.localOnly)
        XCTAssertFalse(old.isLocalOnly)

        var board = Board(name: "Old", columns: [], linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng"))
        board.createTicketForSessions = false
        var bobj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(board)) as? [String: Any])
        bobj.removeValue(forKey: "createTicketForSessions")
        let oldBoard = try AppStore.decoder.decode(Board.self, from: JSONSerialization.data(withJSONObject: bobj))
        XCTAssertNil(oldBoard.createTicketForSessions)
        XCTAssertTrue(oldBoard.createsTicketsForSessions)
    }

    // MARK: MCP

    private func router(_ store: AppStore, threads: [T3ThreadSummary]) -> ToolRouter {
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.t3Projects = { [T3Project(id: "proj-1", title: "Trailhead", workspaceRoot: "/tmp/trailhead")] }
        r.t3Threads = { _ in T3ThreadListing(threads: threads) }
        r.detectBranch = { _ in "main" }
        r.opener = { _ in true }
        return r
    }

    func testMCPImportCreateLinearIssueParam() async throws {
        let (store, _, board, _) = setUpLinear()
        let r = router(store, threads: [thread("m-1"), thread("m-2"), thread("m-3")])

        let off = await r.call(name: "clawban_import_t3_thread",
                               arguments: ["thread": "m-1", "board": "Eng", "create_linear_issue": false])
        XCTAssertFalse(off.isError, off.text)
        XCTAssertTrue(off.text.contains("local-only"), off.text)
        XCTAssertEqual((off.data as? [String: Any])?["local_only"] as? Bool, true)
        XCTAssertNil((off.data as? [String: Any])?["linear"])
        let offCard = try XCTUnwrap(store.cards(in: board.id).first { $0.agent?.threadID == "m-1" })
        XCTAssertTrue(offCard.isLocalOnly)

        let byDefault = await r.call(name: "clawban_import_t3_thread", arguments: ["thread": "m-2", "board": "Eng"])
        XCTAssertFalse(byDefault.isError, byDefault.text)
        XCTAssertEqual((byDefault.data as? [String: Any])?["linear"] as? String, "pending sync")
        XCTAssertNil(store.board(board.id)?.createTicketForSessions, "MCP doesn't change the remembered choice")

        let bad = await r.call(name: "clawban_import_t3_thread",
                               arguments: ["thread": "m-3", "board": "Eng", "create_linear_issue": "no"])
        XCTAssertTrue(bad.isError)

        let schema = ToolRouter.tools.first { $0["name"] as? String == "clawban_import_t3_thread" }
        let props = (schema?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        XCTAssertNotNil(props?["create_linear_issue"])
    }
}
