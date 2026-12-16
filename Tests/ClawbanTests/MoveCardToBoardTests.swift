import XCTest
@testable import Clawban

/// "Move to Board": a card changes board, and its Linear ticket follows (or is created). No network: pushes go to
/// `FakeLinearProtocol`.
@MainActor
final class MoveCardToBoardTests: XCTestCase {
    private var fileURL: URL!
    private var store: AppStore!
    private var sync: LinearSync!
    private let client = LinearClient(apiKey: "fake", session: FakeLinearProtocol.session())

    override func setUp() async throws {
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-moveboard-\(UUID()).json")
        FakeLinearProtocol.reset()
        store = AppStore(fileURL: fileURL)
        sync = LinearSync(store: store)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func linearBoard(_ name: String, team: String = "t", projectID: String? = nil) -> Board {
        let b = store.addBoard(Board(name: name, columns: [],
                                     linear: LinearLink(teamID: team, teamKey: "ENG", teamName: "Eng",
                                                        projectID: projectID, projectName: projectID.map { _ in "Proj" })))
        sync.reconcileColumns(boardID: b.id, states: [
            LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: nil),
            LinearState(id: "s-prog", name: "In Progress", type: "started", position: 2, color: nil),
            LinearState(id: "s-done", name: "Done", type: "completed", position: 3, color: nil),
        ])
        return store.board(b.id)!
    }

    private func personalBoard() -> Board {
        store.addBoard(Board(name: "Chores", columns: Board.personalColumns()))
    }

    /// A card on `board` already synced with an issue (as after a pull).
    private func syncedCard(on board: Board, issue: String = "i1", column: ColumnRole = .inProgress) throws -> Card {
        let col = try XCTUnwrap(board.column(for: column)).id
        var c = try XCTUnwrap(store.addCard(title: "Synced", boardID: board.id, columnID: col))
        c.linear = CardLinear(issueID: issue, identifier: "ENG-\(issue)", url: "https://linear.app/x/\(issue)")
        c.dirty = false
        store.syncMutate { data in
            if let i = data.cards.firstIndex(where: { $0.id == c.id }) { data.cards[i] = c }
        }
        return try XCTUnwrap(store.card(c.id))
    }

    /// What Linear lists for the board after the push, so the pull keeps the card.
    private func listing(_ id: String, state: String = "s-prog") -> [String: Any] {
        ["id": id, "identifier": "ENG-\(id)", "title": "Synced", "description": NSNull(), "priority": 0,
         "url": "https://linear.app/x/\(id)", "updatedAt": "2026-12-05T10:00:00.000Z", "dueDate": NSNull(),
         "sortOrder": 1, "archivedAt": NSNull(), "state": ["id": state], "project": NSNull(), "labels": ["nodes": []]]
    }

    private func input(of call: FakeLinearProtocol.Call) -> [String: Any] { call.variables["input"] as? [String: Any] ?? [:] }

    /// Missions and their milestones belong to a board: a moved card leaves the old board's mission and forgets its
    /// milestone (the next pull reads what Linear says), and the push doesn't touch the issue's milestone.
    func testMovedCardLeavesItsMissionAndForgetsTheOldMilestone() async throws {
        let a = linearBoard("A", projectID: "proj-a")
        let b = linearBoard("B", projectID: "proj-b")
        var card = try syncedCard(on: a)
        card.missionID = UUID()
        card.linear?.milestoneID = "ms-a"
        store.syncMutate { data in
            if let i = data.cards.firstIndex(where: { $0.id == card.id }) { data.cards[i] = card }
        }
        try store.moveCard(card.id, toBoard: b.id)

        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertNil(moved.missionID)
        XCTAssertNil(moved.linear?.milestoneID)
        XCTAssertEqual(moved.linear?.issueID, "i1")
        XCTAssertNotNil(moved.rehome)
    }

    func testSyncedCardMovesToAnotherLinearBoardAndTheIssueFollowsOnTheNextPush() async throws {
        let a = linearBoard("A")
        let b = linearBoard("B", projectID: "proj-b")
        let card = try syncedCard(on: a)
        try store.moveCard(card.id, toBoard: b.id)

        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(moved.boardID, b.id)
        XCTAssertEqual(moved.columnID, b.column(for: .inProgress)?.id, "Same role")
        XCTAssertEqual(moved.linear?.issueID, "i1")
        XCTAssertTrue(moved.dirty)
        XCTAssertNotNil(moved.rehome)

        FakeLinearProtocol.reset(issues: [listing("i1")])
        try await sync.sync(boardID: b.id, client: client)
        let update = try XCTUnwrap(FakeLinearProtocol.calls.first { $0.op == "update" })
        XCTAssertEqual(update.variables["id"] as? String, "i1")
        XCTAssertEqual(input(of: update)["projectId"] as? String, "proj-b")
        XCTAssertEqual(input(of: update)["teamId"] as? String, "t")
        XCTAssertFalse(FakeLinearProtocol.ops.contains("create"), "No second ticket")
        let after = try XCTUnwrap(store.card(card.id))
        XCTAssertFalse(after.dirty)
        XCTAssertNil(after.rehome)
    }

    func testMovingToAnotherTeamWithoutAProjectClearsTheOldProject() throws {
        let a = linearBoard("A", team: "t1", projectID: "proj-a")
        let b = linearBoard("B", team: "t2")
        let card = try syncedCard(on: a)
        try store.moveCard(card.id, toBoard: b.id)
        XCTAssertEqual(store.card(card.id)?.rehome?.clearProject, true)

        // Same team, no project on the target: the project is left alone.
        let c = linearBoard("C", team: "t2")
        try store.moveCard(card.id, toBoard: c.id)
        XCTAssertEqual(store.card(card.id)?.rehome?.clearProject, false)
        XCTAssertEqual(store.card(card.id)?.rehome?.fromBoardID, a.id, "Undo goes back to where it started")
    }

    func testCardWithoutAnIssueGetsANewTicketOnALinearBoard() async throws {
        let personal = personalBoard()
        let b = linearBoard("B", projectID: "proj-b")
        let col = try XCTUnwrap(personal.column(for: .todo)).id
        let card = try XCTUnwrap(store.addCard(title: "Idea", boardID: personal.id, columnID: col))
        try store.moveCard(card.id, toBoard: b.id)

        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(moved.boardID, b.id)
        XCTAssertFalse(moved.isLocalOnly)
        XCTAssertTrue(moved.dirty)
        XCTAssertNil(moved.linear)

        FakeLinearProtocol.reset(issues: [listing("new-101", state: "s-todo")])
        try await sync.sync(boardID: b.id, client: client)
        let create = try XCTUnwrap(FakeLinearProtocol.calls.first { $0.op == "create" })
        XCTAssertEqual(input(of: create)["projectId"] as? String, "proj-b")
        XCTAssertNotNil(store.card(card.id)?.linear)
    }

    func testLocalOnlyCardGetsATicketToo() throws {
        let a = linearBoard("A")
        let b = linearBoard("B")
        let col = try XCTUnwrap(a.column(for: .todo)).id
        let card = try XCTUnwrap(store.addCard(title: "Local", boardID: a.id, columnID: col, localOnly: true))
        try store.moveCard(card.id, toBoard: b.id)
        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertFalse(moved.isLocalOnly)
        XCTAssertTrue(moved.dirty)
    }

    func testReferencedIssueMovesWithTheCardToALinearBoard() throws {
        let personal = personalBoard()
        let b = linearBoard("B")
        let col = try XCTUnwrap(personal.column(for: .todo)).id
        var card = try XCTUnwrap(store.addCard(title: "Imported", boardID: personal.id, columnID: col))
        card.importedFrom = CardLinear(issueID: "i9", identifier: "ENG-9", url: "https://linear.app/x/9")
        store.updateCard(card)
        try store.moveCard(card.id, toBoard: b.id)
        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(moved.linear?.issueID, "i9")
        XCTAssertNil(moved.importedFrom)
        XCTAssertNotNil(moved.rehome)
        XCTAssertTrue(moved.dirty)
    }

    func testSyncedCardMovedToAPersonalBoardKeepsTheIssueAsAReference() throws {
        let a = linearBoard("A")
        let personal = personalBoard()
        let card = try syncedCard(on: a)
        try store.moveCard(card.id, toBoard: personal.id)
        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(moved.boardID, personal.id)
        XCTAssertNil(moved.linear)
        XCTAssertEqual(moved.importedFrom?.issueID, "i1")
        XCTAssertFalse(moved.dirty)
        XCTAssertNil(moved.rehome)
        XCTAssertFalse(moved.isLocalOnly)
    }

    func testAgentAndPRLabelsStayWithTheCard() throws {
        let a = linearBoard("A")
        let b = linearBoard("B")
        var card = try syncedCard(on: a)
        card.mateHandsOff = true
        card.prLabelOverride = ["x"]
        card.agent = CardAgent(threadID: "th1", link: "https://app.t3.codes/threads/th1", status: .running)
        store.updateCard(card)
        try store.moveCard(card.id, toBoard: b.id)
        let moved = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(moved.agent?.threadID, "th1")
        XCTAssertEqual(moved.prLabelOverride, ["x"])
        XCTAssertTrue(moved.isHandsOff)
    }

    func testRefusesAnIssueAnotherCardAlreadySyncsAndDeletedCards() throws {
        let a = linearBoard("A")
        let b = linearBoard("B")
        let personal = personalBoard()
        _ = try syncedCard(on: b, issue: "i1")
        let col = try XCTUnwrap(personal.column(for: .todo)).id
        var ref = try XCTUnwrap(store.addCard(title: "Ref", boardID: personal.id, columnID: col))
        ref.importedFrom = CardLinear(issueID: "i1", identifier: "ENG-i1", url: "u")
        store.updateCard(ref)
        XCTAssertThrowsError(try store.moveCard(ref.id, toBoard: a.id)) // personal -> A: issue i1 syncs on B already
        XCTAssertEqual(store.card(ref.id)?.boardID, personal.id)

        let gone = try syncedCard(on: a, issue: "i2")
        store.syncMutate { data in
            if let i = data.cards.firstIndex(where: { $0.id == gone.id }) { data.cards[i].pendingArchive = true }
        }
        XCTAssertThrowsError(try store.moveCard(gone.id, toBoard: b.id))
    }

    func testAMovedCardRemembersWhereItCameFromSoARefusalCanUndoIt() throws {
        let a = linearBoard("A")
        let b = linearBoard("B")
        let card = try syncedCard(on: a)
        let from = card.columnID
        try store.moveCard(card.id, toBoard: b.id)
        // If Linear refuses the move, LinearSync.push sends the card back using this.
        let rehome = try XCTUnwrap(store.card(card.id)?.rehome)
        XCTAssertEqual(rehome.fromBoardID, a.id)
        XCTAssertEqual(rehome.fromColumnID, from)
    }

    func testPullOnTheOldBoardLeavesAMovedCardAlone() throws {
        let a = linearBoard("A")
        let b = linearBoard("B")
        let card = try syncedCard(on: a)
        try store.moveCard(card.id, toBoard: b.id)
        // Linear still lists the issue on A until the push lands; the card must not be pulled back into A's columns.
        let json = """
        {"id":"i1","identifier":"ENG-i1","title":"Remote","description":null,"priority":0,"url":"u",
         "updatedAt":"2026-12-09T10:00:00.000Z","dueDate":null,"sortOrder":1,"archivedAt":null,
         "state":{"id":"s-done"},"project":null,"labels":{"nodes":[]}}
        """
        let issue = try JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
        sync.pull(boardID: a.id, issues: [issue])
        let after = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(after.boardID, b.id)
        XCTAssertEqual(after.title, "Synced")
        XCTAssertEqual(after.columnID, b.column(for: .inProgress)?.id)
    }
}
