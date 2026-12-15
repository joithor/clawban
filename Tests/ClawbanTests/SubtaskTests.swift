import XCTest
@testable import Clawban

@MainActor
final class SubtaskTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-subtasks-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: Fixtures

    private func router() -> (ToolRouter, AppStore) {
        let store = AppStore(fileURL: fileURL)
        let router = ToolRouter(store: store, linear: nil, agents: nil)
        router.t3Projects = { [] }
        router.t3Threads = { _ in T3ThreadListing() }
        router.detectBranch = { _ in "main" }
        router.opener = { _ in true }
        return (router, store)
    }

    private func call(_ r: ToolRouter, _ name: String, _ args: [String: Any]) async -> ToolResult {
        await r.call(name: name, arguments: args, context: ToolContext())
    }

    /// A board with a canceled column too: Backlog, To Do, In Progress, In Review, Done, Canceled.
    private func board(_ store: AppStore) -> Board {
        store.addBoard(Board(name: "Subs", columns: Board.projectColumns() + [BoardColumn(name: "Canceled", role: .canceled, colorHex: "#999999")]))
    }

    @discardableResult
    private func add(_ store: AppStore, _ b: Board, _ title: String, _ role: ColumnRole = .todo, identifier: String? = nil,
                     parent: String? = nil, parentCard: UUID? = nil) -> Card {
        var c = store.addCard(title: title, boardID: b.id, columnID: b.column(for: role)!.id)!
        if let identifier { c.linear = CardLinear(issueID: "id-\(identifier)", identifier: identifier, url: "https://linear.app/x/issue/\(identifier)/s") }
        c.parentIdentifier = parent
        c.parentCardID = parentCard
        store.updateCard(c)
        return store.card(c.id)!
    }

    private func info(_ res: ToolResult) -> [String: Any] { (res.data as? [String: Any]) ?? [:] }

    // MARK: Linear parsing

    func testLinearIssueParsesParent() throws {
        func decode(_ parent: String) throws -> LinearIssue {
            let json = """
            {"id":"i","identifier":"PLA-2","title":"T","description":null,"priority":0,"url":"u",
             "updatedAt":"2026-12-01T10:00:00.000Z","dueDate":null,"sortOrder":1,"archivedAt":null,
             "state":{"id":"s"},"project":null,"labels":{"nodes":[]}\(parent)}
            """
            return try JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#","parent":{"id":"p-1","identifier":"PLA-1"}"#).parent?.identifier, "PLA-1")
        XCTAssertNil(try decode(#","parent":null"#).parent)
        XCTAssertNil(try decode("").parent, "A response without the field still decodes")
    }

    func testLinearIssueDetailParentSetsCardParentOnImport() throws {
        func detail(parent: String?) throws -> LinearIssueDetail {
            var json: [String: Any] = [
                "id": "i-2", "identifier": "ENG-2", "title": "Child", "priority": 0,
                "url": "https://linear.app/acme/issue/ENG-2/x", "updatedAt": "2026-12-01T10:00:00.000Z",
                "state": ["id": "s", "name": "Todo", "type": "unstarted"],
                "team": ["id": "t", "key": "ENG", "name": "Eng"], "labels": ["nodes": []],
            ]
            if let parent { json["parent"] = ["id": "p", "identifier": parent] }
            return try JSONDecoder().decode(LinearIssueDetail.self, from: JSONSerialization.data(withJSONObject: json))
        }
        XCTAssertEqual(try detail(parent: "ENG-1").parent?.identifier, "ENG-1")
        XCTAssertNil(try detail(parent: nil).parent)

        let store = AppStore(fileURL: fileURL)
        let b = store.addBoard(Board(name: "P", columns: Board.projectColumns()))
        let card = try store.importLinearIssue(detail(parent: "ENG-1"), boardID: b.id).card
        XCTAssertEqual(card.parentIdentifier, "ENG-1")
    }

    func testOldCardJSONWithoutParentFieldsDecodes() throws {
        var card = Card(boardID: UUID(), columnID: UUID(), title: "Old")
        card.parentIdentifier = "PLA-1"
        card.parentCardID = UUID()
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(card)) as? [String: Any])
        XCTAssertEqual(obj["parentIdentifier"] as? String, "PLA-1")
        obj.removeValue(forKey: "parentIdentifier")
        obj.removeValue(forKey: "parentCardID")
        let old = try AppStore.decoder.decode(Card.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.parentIdentifier)
        XCTAssertNil(old.parentCardID)
    }

    // MARK: Relations

    func testRelationsResolveByCardIDAndByIdentifier() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let parent = add(store, b, "Parent", identifier: "PLA-1")
        let byIdentifier = add(store, b, "A", identifier: "PLA-2", parent: "pla-1")
        let local = add(store, b, "Local parent")
        let byID = add(store, b, "B", parentCard: local.id)

        let rel = Subtasks.relations(cards: store.data.cards, board: b)
        XCTAssertEqual(rel[byIdentifier.id]?.parent?.cardID, parent.id, "Identifiers match case-insensitively")
        XCTAssertEqual(rel[byIdentifier.id]?.parent?.identifier, "PLA-1")
        XCTAssertEqual(rel[parent.id]?.children, [byIdentifier.id])
        XCTAssertEqual(rel[byID.id]?.parent?.cardID, local.id)
        XCTAssertEqual(rel[byID.id]?.parent?.title, "Local parent")
        XCTAssertEqual(rel[local.id]?.children, [byID.id])
        XCTAssertNil(rel[parent.id]?.parent)
    }

    func testParentNotOnBoardKeepsItsIdentifier() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let other = board(store)
        add(store, other, "Elsewhere", identifier: "PLA-1")
        let child = add(store, b, "Child", identifier: "PLA-2", parent: "PLA-1")
        let rel = Subtasks.relations(cards: store.data.cards, board: b)
        XCTAssertNil(rel[child.id]?.parent?.cardID)
        XCTAssertEqual(rel[child.id]?.parent?.identifier, "PLA-1")
        XCTAssertEqual(rel[child.id]?.parent?.label, "PLA-1")
        XCTAssertEqual(rel.count, 1, "Only the child has a relation")
    }

    func testCardIsNeverItsOwnParent() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let c = add(store, b, "Self", identifier: "PLA-5", parent: "PLA-5")
        var d = add(store, b, "Self by id")
        d.parentCardID = d.id
        store.updateCard(d)
        let rel = Subtasks.relations(cards: store.data.cards, board: b)
        XCTAssertNil(rel[c.id], "A card that names itself has no parent and no children")
        XCTAssertNil(rel[d.id])
    }

    func testRollupCountsAndCanceledAreExcluded() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let parent = add(store, b, "Parent", .inProgress, identifier: "PLA-1")
        add(store, b, "Done", .done, parent: "PLA-1")
        add(store, b, "Doing", .inProgress, parent: "PLA-1")
        add(store, b, "Review", .review, parent: "PLA-1")
        add(store, b, "Todo", .todo, parent: "PLA-1")
        add(store, b, "Dropped", .canceled, parent: "PLA-1")
        let r = Subtasks.relations(cards: store.data.cards, board: b)[parent.id]
        XCTAssertEqual(r?.children.count, 5, "Canceled subtasks are still children")
        XCTAssertEqual(r?.rollup, SubtaskRollup(total: 4, done: 1, inProgress: 2, canceled: 1))
        XCTAssertEqual(r?.rollup.summary, "4 subtasks · 1 done")
        XCTAssertEqual(r?.rollup.impliedRole, .inProgress)
        XCTAssertFalse(r?.rollup.isComplete ?? true)
    }

    func testRollupCompleteWhenAllNonCanceledAreDone() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let parent = add(store, b, "Parent", identifier: "PLA-1")
        add(store, b, "A", .done, parent: "PLA-1")
        add(store, b, "B", .done, parent: "PLA-1")
        add(store, b, "C", .canceled, parent: "PLA-1")
        let r = Subtasks.relations(cards: store.data.cards, board: b)[parent.id]
        XCTAssertEqual(r?.rollup.summary, "2 subtasks · all done")
        XCTAssertEqual(r?.rollup.impliedRole, .done)
        XCTAssertEqual(SubtaskRollup(total: 1).summary, "1 subtask · 0 done")
        XCTAssertNil(SubtaskRollup(total: 2).impliedRole)
    }

    func testWouldLoop() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let a = add(store, b, "A")
        let mid = add(store, b, "B", parentCard: a.id)
        let leaf = add(store, b, "C", parentCard: mid.id)
        let rel = Subtasks.relations(cards: store.data.cards, board: b)
        XCTAssertTrue(Subtasks.wouldLoop(child: a.id, parent: leaf.id, relations: rel))
        XCTAssertTrue(Subtasks.wouldLoop(child: a.id, parent: a.id, relations: rel))
        XCTAssertFalse(Subtasks.wouldLoop(child: leaf.id, parent: a.id, relations: rel))
    }

    func testSummaryHoldsRelationsForCardsWithParents() {
        let store = AppStore(fileURL: fileURL)
        let b = board(store)
        let parent = add(store, b, "Parent", identifier: "PLA-1")
        let child = add(store, b, "Child", parent: "PLA-1")
        let summary = store.summary(for: b.id)
        XCTAssertEqual(summary.relations[child.id]?.parent?.cardID, parent.id)
        XCTAssertEqual(summary.relations[parent.id]?.children, [child.id])
    }

    // MARK: Tools

    func testGetBoardShowsParentAndSubtasks() async throws {
        let (r, store) = router()
        let b = board(store)
        let parent = add(store, b, "Parent", .inProgress, identifier: "PLA-1")
        let done = add(store, b, "Done kid", .done, identifier: "PLA-2", parent: "PLA-1")
        add(store, b, "Todo kid", .todo, parent: "PLA-1")
        add(store, b, "Dropped", .canceled, parent: "PLA-1")

        let res = await call(r, "clawban_get_board", ["board": "Subs"])
        XCTAssertFalse(res.isError, res.text)
        let columns = try XCTUnwrap(info(res)["columns"] as? [[String: Any]])
        let cards = columns.flatMap { $0["cards"] as? [[String: Any]] ?? [] }
        let p = try XCTUnwrap(cards.first { $0["id"] as? String == parent.id.uuidString })
        let subtasks = try XCTUnwrap(p["subtasks"] as? [String: Any])
        XCTAssertEqual(subtasks["summary"] as? String, "2 subtasks · 1 done")
        XCTAssertEqual(subtasks["canceled"] as? Int, 1)
        let kids = try XCTUnwrap(subtasks["children"] as? [[String: Any]])
        XCTAssertEqual(kids.count, 3)
        XCTAssertEqual(Set(kids.compactMap { $0["column"] as? String }), ["Done", "To Do", "Canceled"])
        XCTAssertTrue((subtasks["note"] as? String ?? "").contains("Don't start an agent"))
        XCTAssertNil(p["parent"])

        let c = try XCTUnwrap(cards.first { $0["id"] as? String == done.id.uuidString })
        let parentInfo = try XCTUnwrap(c["parent"] as? [String: Any])
        XCTAssertEqual(parentInfo["identifier"] as? String, "PLA-1")
        XCTAssertEqual(parentInfo["id"] as? String, parent.id.uuidString)
        XCTAssertEqual(parentInfo["column"] as? String, "In Progress")
        XCTAssertEqual(parentInfo["on_board"] as? Bool, true)
        XCTAssertNil(c["subtasks"])
    }

    func testCardInfoForParentOffTheBoard() {
        let (r, store) = router()
        let b = board(store)
        let child = add(store, b, "Child", parent: "PLA-9")
        let d = r.cardInfo(child, board: b)
        let parent = d["parent"] as? [String: Any]
        XCTAssertEqual(parent?["identifier"] as? String, "PLA-9")
        XCTAssertEqual(parent?["on_board"] as? Bool, false)
        XCTAssertNil(parent?["id"])
    }

    func testBoardStatusListsSubtasksAndParentLabels() async throws {
        let (r, store) = router()
        let b = board(store)
        let parent = add(store, b, "Parent work", .todo, identifier: "PLA-1")
        add(store, b, "Kid one", .done, identifier: "PLA-2", parent: "PLA-1")
        add(store, b, "Kid two", .done, identifier: "PLA-3", parent: "PLA-1")

        let res = await call(r, "clawban_board_status", ["board": "Subs"])
        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(res.text.contains("Subtasks ("), res.text)
        XCTAssertTrue(res.text.contains("PLA-1 Parent work [To Do] — 2 subtasks · all done"), res.text)
        XCTAssertTrue(res.text.contains("move it to Done"), "A parent whose subtasks are all done is flagged")
        let d = info(res)
        let subs = try XCTUnwrap(d["subtasks"] as? [[String: Any]])
        XCTAssertEqual(subs.count, 1)
        XCTAssertEqual(subs[0]["card"] as? String, parent.id.uuidString)
        XCTAssertEqual(subs[0]["done"] as? Int, 2)
        XCTAssertEqual((subs[0]["children"] as? [String])?.count, 2)

        // A child on a status line says whose it is.
        var kid = try XCTUnwrap(store.data.cards.first { $0.title == "Kid one" })
        kid.agent = CardAgent(threadID: "t-1", status: .running)
        store.updateCard(kid)
        let again = await call(r, "clawban_board_status", ["board": "Subs"])
        XCTAssertTrue(again.text.contains("PLA-2 Kid one (subtask of PLA-1)"), again.text)
    }

    func testBoardStatusWithoutSubtasksHasNoSection() async throws {
        let (r, store) = router()
        let b = board(store)
        add(store, b, "Plain")
        let res = await call(r, "clawban_board_status", ["board": "Subs"])
        XCTAssertFalse(res.text.contains("Subtasks ("))
        XCTAssertEqual((info(res)["subtasks"] as? [Any])?.count, 0)
    }

    func testStartAgentRefusesAParentUnlessParentOK() async {
        let (r, store) = router()
        let b = board(store)
        add(store, b, "Parent", identifier: "PLA-1")
        add(store, b, "Kid A", identifier: "PLA-2", parent: "PLA-1")
        add(store, b, "Kid B", identifier: "PLA-3", parent: "PLA-1")

        let refused = await call(r, "clawban_start_agent", ["card": "PLA-1"])
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("PLA-1 is a parent of PLA-2, PLA-3: start agents on the subtasks; pass `parent_ok: true`"), refused.text)

        let forced = await call(r, "clawban_start_agent", ["card": "PLA-1", "parent_ok": true])
        XCTAssertTrue(forced.isError, "No T3 project here, so it still fails")
        XCTAssertFalse(forced.text.contains("is a parent of"), forced.text)

        let kid = await call(r, "clawban_start_agent", ["card": "PLA-2"])
        XCTAssertFalse(kid.text.contains("is a parent of"), "A subtask isn't refused for being one: \(kid.text)")
    }

    func testStartAgentOnParentWhoseSubtasksAreOffTheBoardIsNotRefused() async {
        let (r, store) = router()
        let b = board(store)
        add(store, b, "Parent", identifier: "PLA-1")
        let res = await call(r, "clawban_start_agent", ["card": "PLA-1"])
        XCTAssertFalse(res.text.contains("is a parent of"), res.text)
    }

    func testUpdateCardSetsAndClearsParent() async throws {
        let (r, store) = router()
        let b = board(store)
        let parent = add(store, b, "Parent card")
        let kid = add(store, b, "Kid")

        let set = await call(r, "clawban_update_card", ["card": "Kid", "parent": "Parent card"])
        XCTAssertFalse(set.isError, set.text)
        XCTAssertTrue(set.text.contains("parent"))
        XCTAssertEqual(store.card(kid.id)?.parentCardID, parent.id)
        let parentInfo = info(set)["parent"] as? [String: Any]
        XCTAssertEqual(parentInfo?["id"] as? String, parent.id.uuidString)

        let same = await call(r, "clawban_update_card", ["card": "Kid", "parent": parent.id.uuidString])
        XCTAssertTrue(same.text.contains("Nothing changed"), same.text)

        let cleared = await call(r, "clawban_update_card", ["card": "Kid", "parent": ""])
        XCTAssertFalse(cleared.isError, cleared.text)
        XCTAssertNil(store.card(kid.id)?.parentCardID)
        XCTAssertNil(store.card(kid.id)?.parentIdentifier)
        XCTAssertNil(info(cleared)["parent"])
    }

    func testUpdateCardParentByIdentifier() async throws {
        let (r, store) = router()
        let b = board(store)
        let parent = add(store, b, "Parent", identifier: "PLA-1")
        let kid = add(store, b, "Kid")

        let onBoard = await call(r, "clawban_update_card", ["card": "Kid", "parent": "pla-1"])
        XCTAssertFalse(onBoard.isError, onBoard.text)
        XCTAssertEqual(store.card(kid.id)?.parentCardID, parent.id)

        let off = await call(r, "clawban_update_card", ["card": "Kid", "parent": "ENG-77"])
        XCTAssertFalse(off.isError, off.text)
        XCTAssertNil(store.card(kid.id)?.parentCardID)
        XCTAssertEqual(store.card(kid.id)?.parentIdentifier, "ENG-77")
        XCTAssertEqual((info(off)["parent"] as? [String: Any])?["on_board"] as? Bool, false)

        let unknown = await call(r, "clawban_update_card", ["card": "Kid", "parent": "No such card"])
        XCTAssertTrue(unknown.isError, "Only identifiers are kept by name")
        XCTAssertEqual(store.card(kid.id)?.parentIdentifier, "ENG-77", "A refused change leaves the parent as it was")
    }

    func testUpdateCardRejectsParentLoops() async {
        let (r, store) = router()
        let b = board(store)
        let a = add(store, b, "A")
        let mid = add(store, b, "B", parentCard: a.id)
        let leaf = add(store, b, "C", parentCard: mid.id)

        let underLeaf = await call(r, "clawban_update_card", ["card": "A", "parent": "C"])
        XCTAssertTrue(underLeaf.isError)
        XCTAssertTrue(underLeaf.text.contains("under itself"), underLeaf.text)
        XCTAssertNil(store.card(a.id)?.parentCardID)

        let own = await call(r, "clawban_update_card", ["card": "C", "parent": "C"])
        XCTAssertTrue(own.isError)
        XCTAssertEqual(store.card(leaf.id)?.parentCardID, mid.id)
    }

    func testUpdateCardRefusesParentOnLinearSyncedCard() async {
        let (r, store) = router()
        let b = board(store)
        add(store, b, "Local")
        let synced = add(store, b, "Synced", identifier: "PLA-4")
        let res = await call(r, "clawban_update_card", ["card": "PLA-4", "parent": "Local"])
        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.text.contains("parent is the issue's parent in Linear"), res.text)
        XCTAssertNil(store.card(synced.id)?.parentCardID)

        // Other edits still go through when `parent` isn't given.
        let title = await call(r, "clawban_update_card", ["card": "PLA-4", "title": "Renamed"])
        XCTAssertFalse(title.isError, title.text)
    }

    func testToolSchemasMentionParent() throws {
        let tools = ToolRouter.tools
        func props(_ name: String) throws -> [String: Any] {
            let t = try XCTUnwrap(tools.first { $0["name"] as? String == name })
            return try XCTUnwrap((t["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        }
        XCTAssertNotNil(try props("clawban_update_card")["parent"])
        let ok = try XCTUnwrap(try props("clawban_start_agent")["parent_ok"] as? [String: Any])
        XCTAssertEqual(ok["type"] as? String, "boolean")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(["tools": tools]))
    }

    // MARK: Mate instructions

    func testSubtasksGuidanceReachesMateAndMinionPromptsOnly() {
        let board = Board(name: "B", columns: Board.personalColumns())
        XCTAssertTrue(MateSession.prompt(for: board, role: .mate).contains(MateSession.subtasksGuidance))
        XCTAssertTrue(MateSession.prompt(for: board, role: .minion).contains(MateSession.subtasksGuidance))
        XCTAssertFalse(MateSession.prompt(for: board, role: .mateWithMinion).contains(MateSession.subtasksGuidance))
        XCTAssertTrue(MateSession.subtasksGuidance.contains("never start a T3 agent on the parent"))
    }

    func testMateUpdateV3CarriesSubtasksGuidance() {
        var board = Board(name: "B", columns: Board.personalColumns())
        XCTAssertGreaterThanOrEqual(MateUpdates.currentVersion, 3)
        for role in [MateSession.Role.mate, .minion] {
            let pending = MateUpdates.pending(since: 2, board: board, role: role).filter { $0.version == 3 }
            XCTAssertEqual(pending.count, 1)
            XCTAssertEqual(pending.first?.text, "**Subtasks.** " + MateSession.subtasksGuidance)
            XCTAssertTrue(MateUpdates.message(since: 2, board: board, role: role)?.contains("parent ticket is the sum of its subtasks") ?? false)
        }
        board.minion = MateLink(threadID: "n")
        XCTAssertTrue(MateUpdates.pending(since: 2, board: board, role: .mateWithMinion).filter { $0.version == 3 }.isEmpty)
        XCTAssertFalse(MateUpdates.message(since: 2, board: board, role: .mateWithMinion)?.contains("parent ticket is the sum") ?? false)
    }
}
