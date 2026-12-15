import XCTest
@testable import Clawban

@MainActor
final class DueTodayTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-due-\(UUID()).json")
        UserDefaults.standard.removeObject(forKey: DueTodaySettings.instructionsKey)
        UserDefaults.standard.removeObject(forKey: DueTodaySettings.mateKey)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        UserDefaults.standard.removeObject(forKey: DueTodaySettings.instructionsKey)
        super.tearDown()
    }

    private func issue(_ id: String, priority: Int = 0) -> LinearIssueDetail {
        let json = """
        {"id":"\(id)","identifier":"ENG-\(id)","title":"Ticket \(id)","description":"d","priority":\(priority),
         "url":"https://linear.app/x/issue/ENG-\(id)","updatedAt":"2026-12-10T10:00:00.000Z",
         "state":{"id":"s","name":"Todo","type":"unstarted"},"team":{"id":"t","key":"ENG","name":"Eng"},
         "dueDate":"2026-12-10"}
        """
        return try! JSONDecoder().decode(LinearIssueDetail.self, from: Data(json.utf8))
    }

    private func automation(_ store: AppStore, issues: [LinearIssueDetail], day: String = "2026-12-10")
        -> (DueTodayAutomation, started: () -> [UUID]) {
        let linear = LinearSync(store: store)
        linear.saveKey("test-key-not-real")
        let a = DueTodayAutomation(store: store, linear: linear)
        a.fetch = { _, _, _ in issues }
        a.fetchStates = { _, _ in [:] }
        a.today = { day }
        var started: [UUID] = []
        a.startMate = { started.append($0) }
        return (a, { started })
    }

    private func state(_ id: String, _ name: String, _ type: String, _ pos: Double) -> LinearState {
        let json = "{\"id\":\"\(id)\",\"name\":\"\(name)\",\"type\":\"\(type)\",\"position\":\(pos),\"color\":\"#123456\"}"
        return try! JSONDecoder().decode(LinearState.self, from: Data(json.utf8))
    }

    func testNewBoardCopiesLinearStatesAndPlacesCardsByState() async throws {
        let store = AppStore(fileURL: fileURL)
        let json = """
        {"id":"7","identifier":"ENG-7","title":"R","priority":0,"url":"https://linear.app/x","updatedAt":"2026-12-10T10:00:00.000Z",
         "state":{"id":"s3","name":"In Review","type":"started"},"team":{"id":"t","key":"ENG","name":"Eng"},"dueDate":"2026-12-10"}
        """
        let inReview = try JSONDecoder().decode(LinearIssueDetail.self, from: Data(json.utf8))
        let (a, _) = automation(store, issues: [issue("1"), inReview])
        a.fetchStates = { _, ids in
            XCTAssertEqual(ids, ["t"])
            return ["t": [self.state("s5", "Done", "completed", 4), self.state("s1", "Todo", "unstarted", 1),
                          self.state("s3", "In Review", "started", 3), self.state("s2", "In Progress", "started", 2),
                          self.state("s6", "Canceled", "canceled", 5)]]
        }
        let out = try await a.run()
        XCTAssertEqual(out.board.columns.map(\.name), ["Todo", "In Progress", "In Review", "Done", "Canceled"])
        XCTAssertEqual(out.board.columns.map(\.role), [.todo, .inProgress, .review, .done, .canceled])
        XCTAssertTrue(out.board.columns.last!.hidden)
        func columnName(_ identifier: String) -> String? {
            let card = store.cards(in: out.board.id).first { $0.linearIssue?.identifier == identifier }
            return out.board.columns.first { $0.id == card?.columnID }?.name
        }
        XCTAssertEqual(columnName("ENG-1"), "Todo")
        XCTAssertEqual(columnName("ENG-7"), "In Review")
    }

    func testStatesFailureKeepsPersonalColumns() async throws {
        let store = AppStore(fileURL: fileURL)
        let (a, _) = automation(store, issues: [issue("1")])
        a.fetchStates = { _, _ in throw LinearError(message: "offline") }
        let out = try await a.run()
        XCTAssertEqual(out.board.columns.map(\.name), ["To Do", "Doing", "Done"])
    }

    func testDeletedTicketStaysOffTopUpsAndResyncBringsItBack() async throws {
        let store = AppStore(fileURL: fileURL)
        let issues = [issue("1"), issue("2"), issue("3")]
        let (a, _) = automation(store, issues: issues)
        let first = try await a.run()
        let board = first.board
        // The user deletes ENG-2.
        let two = store.cards(in: board.id).first { $0.linearIssue?.identifier == "ENG-2" }!
        store.deleteCard(two.id)
        XCTAssertEqual(store.board(board.id)?.dueToday?.dismissedIssueIDs, ["2"])

        // A top-up with the same tickets doesn't add it back.
        let again = try await a.run()
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(store.cards(in: board.id).count, 2)

        // A resync lists it, flagged as removed, plus a ticket that is new.
        var more = issues
        more.append(issue("4"))
        a.fetch = { _, _, _ in more }
        let missing = try await a.missingTickets(boardID: board.id)
        XCTAssertEqual(missing.map(\.issue.identifier).sorted(), ["ENG-2", "ENG-4"])
        XCTAssertEqual(missing.first { $0.issue.identifier == "ENG-2" }?.wasRemoved, true)
        XCTAssertEqual(missing.first { $0.issue.identifier == "ENG-4" }?.wasRemoved, false)

        // Choosing the removed one brings it back and clears the removed mark.
        XCTAssertEqual(a.add(missing.filter(\.wasRemoved).map(\.issue), to: board.id), 1)
        XCTAssertEqual(store.cards(in: board.id).count, 3)
        XCTAssertNil(store.board(board.id)?.dueToday?.dismissedIssueIDs)

        // A top-up adds the new ticket without asking.
        let topUp = try await a.run()
        XCTAssertEqual(topUp.added, 1)
    }

    func testBuildsBoardWithCardsMostUrgentFirstThenTopsUpWithoutDuplicates() async throws {
        let store = AppStore(fileURL: fileURL)
        var issues = [issue("2", priority: 3), issue("1", priority: 1), issue("3", priority: 0)]
        let (a, _) = automation(store, issues: issues)
        let first = try await a.run()
        XCTAssertTrue(first.created)
        XCTAssertEqual(first.added, 3)
        XCTAssertEqual(first.board.dueToday?.day, "2026-12-10")
        XCTAssertNil(first.board.linear)
        let cards = store.cards(in: first.board.id).sorted { $0.sortOrder < $1.sortOrder }
        XCTAssertEqual(cards.map { $0.linearIssue?.identifier }, ["ENG-1", "ENG-2", "ENG-3"])

        issues.append(issue("4", priority: 2))
        a.fetch = { _, _, _ in issues }
        let second = try await a.run()
        XCTAssertFalse(second.created)
        XCTAssertEqual(second.added, 1)
        XCTAssertEqual(store.data.boards.filter { $0.dueToday != nil }.count, 1)
        XCTAssertEqual(store.cards(in: first.board.id).count, 4)
    }

    func testNothingDueMakesNoBoard() async {
        let store = AppStore(fileURL: fileURL)
        let (a, _) = automation(store, issues: [])
        do { _ = try await a.run(); XCTFail("expected an error") } catch {}
        XCTAssertTrue(store.data.boards.filter { $0.dueToday != nil }.isEmpty)
    }

    func testMateStartsOnlyForNewBoardWithInstructionsAndProject() async throws {
        let store = AppStore(fileURL: fileURL)
        var misc = Board(name: "Misc", columns: Board.personalColumns())
        misc.t3 = T3Link(projectID: "p", projectTitle: "P", workspaceRoot: "/tmp/p")
        store.addBoardQuietly(misc)
        let (a, started) = automation(store, issues: [issue("1")])
        let first = try await a.run(instructions: "Triage by urgency.")
        XCTAssertEqual(first.board.mateInstructions, "Triage by urgency.")
        XCTAssertEqual(first.board.t3?.projectID, "p")
        XCTAssertEqual(started(), [first.board.id])
        _ = try await a.run()
        XCTAssertEqual(started().count, 1)
    }

    func testNewDayInheritsModelsAndKeepsThePickedOnes() async throws {
        let store = AppStore(fileURL: fileURL)
        let a1 = T3ModelChoice(provider: "claudeAgent", model: "a"), b1 = T3ModelChoice(provider: "codex", model: "b")
        var misc = Board(name: "Misc", columns: Board.personalColumns())
        misc.t3 = T3Link(projectID: "p", projectTitle: "P", workspaceRoot: "/tmp/p")
        misc.models = BoardModels(mate: a1, agent: a1)
        store.addBoardQuietly(misc)
        let (a, _) = automation(store, issues: [issue("1")])
        let day = try await a.run(models: BoardModels(agent: b1))
        XCTAssertEqual(day.board.models, BoardModels(mate: a1, agent: b1))
    }

    func testNoInstructionsMeansNoMate() async throws {
        let store = AppStore(fileURL: fileURL)
        var misc = Board(name: "Misc", columns: Board.personalColumns())
        misc.t3 = T3Link(projectID: "p", projectTitle: "P", workspaceRoot: "/tmp/p")
        store.addBoardQuietly(misc)
        let (a, started) = automation(store, issues: [issue("1")])
        _ = try await a.run()
        XCTAssertTrue(started().isEmpty)
    }

    func testNewDayMakesNewBoard() async throws {
        let store = AppStore(fileURL: fileURL)
        let (a, _) = automation(store, issues: [issue("1")])
        let day1 = try await a.run()
        a.today = { "2026-12-11" }
        let day2 = try await a.run()
        XCTAssertNotEqual(day1.board.id, day2.board.id)
        XCTAssertTrue(day2.created)
    }
}

@MainActor
final class BoardSectionTests: XCTestCase {
    func testSectionsGroupBoardsAndDeletingReturnsThem() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-sec-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let a = store.addBoardQuietly(Board(name: "A", columns: Board.personalColumns()))
        let b = store.addBoardQuietly(Board(name: "B", columns: Board.personalColumns()))
        let section = store.addSection(name: "Daily")
        store.setSection(section.id, forBoard: b.id)
        XCTAssertTrue(store.boardIDs(linked: false).contains(a.id))
        XCTAssertFalse(store.boardIDs(linked: false).contains(b.id))
        XCTAssertEqual(store.boardIDs(inSection: section.id), [b.id])
        store.renameSection(section.id, to: "Today")
        XCTAssertEqual(store.sections.map(\.name), ["Today"])
        store.deleteSection(section.id)
        XCTAssertTrue(Set(store.boardIDs(linked: false)).isSuperset(of: [a.id, b.id]))
        XCTAssertTrue(store.sections.isEmpty)
    }

    func testDueDayBoardCanBeNamedAndGivenAnotherDay() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-due2-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let linear = LinearSync(store: store)
        linear.saveKey("test-key-not-real")
        let a = DueTodayAutomation(store: store, linear: linear)
        let json = """
        {"id":"9","identifier":"ENG-9","title":"T","priority":2,"url":"https://linear.app/x","updatedAt":"2026-12-12T10:00:00.000Z",
         "state":{"id":"s","name":"Todo","type":"unstarted"},"team":{"id":"t","key":"ENG","name":"Eng"},"dueDate":"2026-12-12"}
        """
        let issue = try JSONDecoder().decode(LinearIssueDetail.self, from: Data(json.utf8))
        var askedDay = ""
        a.fetch = { _, day, _ in askedDay = day; return [issue] }
        a.fetchStates = { _, _ in [:] }
        let out = try await a.run(day: "2026-12-12", name: "Friday push", instructions: nil, startMateIfNew: false)
        XCTAssertEqual(askedDay, "2026-12-12")
        XCTAssertEqual(out.board.name, "Friday push")
        XCTAssertEqual(out.board.dueToday?.day, "2026-12-12")
    }
}

@MainActor
final class SidebarDragTests: XCTestCase {
    func testMoveBoardBetweenSectionsAndReorderSections() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-drag-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let a = store.addBoardQuietly(Board(name: "A", columns: Board.personalColumns()))
        let b = store.addBoardQuietly(Board(name: "B", columns: Board.personalColumns()))
        let s1 = store.addSection(name: "One")
        let s2 = store.addSection(name: "Two")
        store.moveBoard(a.id, toSection: s1.id)
        store.moveBoard(b.id, toSection: s1.id, before: a.id)
        XCTAssertEqual(store.boardIDs(inSection: s1.id), [b.id, a.id])
        store.moveBoard(a.id, toSection: nil)
        XCTAssertEqual(store.boardIDs(inSection: s1.id), [b.id])
        XCTAssertTrue(store.boardIDs(linked: false).contains(a.id))
        store.moveSection(s2.id, before: s1.id)
        XCTAssertEqual(store.sections.map(\.name), ["Two", "One"])
        if case .board(let id)? = SidebarDrag.parse(SidebarDrag.board(a.id)) { XCTAssertEqual(id, a.id) } else { XCTFail() }
    }
}

@MainActor
final class LinearStateMappingTests: XCTestCase {
    private let states = [
        LinearState(id: "b", name: "Backlog", type: "backlog", position: 0),
        LinearState(id: "t", name: "Todo", type: "unstarted", position: 1),
        LinearState(id: "p", name: "In Progress", type: "started", position: 2),
        LinearState(id: "r", name: "In Review", type: "started", position: 3),
        LinearState(id: "d", name: "Done", type: "completed", position: 4),
    ]

    func testRolesMapToTheMatchingLinearState() {
        XCTAssertEqual(ColumnRole.backlog.linearState(in: states)?.id, "b")
        XCTAssertEqual(ColumnRole.todo.linearState(in: states)?.id, "t")
        XCTAssertEqual(ColumnRole.inProgress.linearState(in: states)?.id, "p")
        XCTAssertEqual(ColumnRole.review.linearState(in: states)?.id, "r")
        XCTAssertEqual(ColumnRole.done.linearState(in: states)?.id, "d")
        XCTAssertNil(ColumnRole.canceled.linearState(in: states))
    }

    func testReviewFallsBackToStartedAndMovesOfReferencedCardsAreReported() {
        XCTAssertEqual(ColumnRole.review.linearState(in: Array(states[..<3]))?.id, "p")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-map-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        var moved: [(String, ColumnRole)] = []
        store.onReferencedIssueMoved = { issue, role, _ in moved.append((issue.identifier, role)) }
        let board = store.addBoardQuietly(Board(name: "Personal", columns: Board.personalColumns()))
        let todo = board.column(for: .todo)!
        var card = store.addCard(title: "Ref", boardID: board.id, columnID: todo.id)!
        card.importedFrom = CardLinear(issueID: "i", identifier: "PLA-1", url: "u")
        store.updateCard(card)
        store.moveCard(card.id, toRole: .inProgress)
        XCTAssertEqual(moved.map { $0.0 }, ["PLA-1"])
        XCTAssertEqual(moved.map { $0.1 }, [.inProgress])
    }
}

final class LinearDateParseTests: XCTestCase {
    func testFastParseMatchesFormatter() {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for s in ["2026-12-10T15:04:05.123Z", "2024-02-29T00:00:00.000Z", "1999-12-31T23:59:59.999Z", "2026-01-01T12:30:00.5Z"] {
            let fast = LinearDates.fastUTC(s)
            XCTAssertNotNil(fast, s)
            XCTAssertEqual(fast!.timeIntervalSince1970, f.date(from: s)!.timeIntervalSince1970, accuracy: 0.0005, s)
        }
        XCTAssertEqual(LinearDates.fastUTC("2026-12-10T15:04:05Z"), ISO8601DateFormatter().date(from: "2026-12-10T15:04:05Z"))
    }

    func testOddFormatsFallBack() {
        XCTAssertNil(LinearDates.fastUTC("2026-12-10T15:04:05+02:00"))
        XCTAssertNil(LinearDates.fastUTC("garbage"))
        XCTAssertNotNil(LinearDates.parse("2026-12-10T15:04:05+02:00"))
    }

    func testNewDayBoardIsNamedDueDateWithCalendarEmoji() {
        let b = DueToday.newBoard(day: "2026-12-10", includeOverdue: false, instructions: nil, inheriting: nil)
        XCTAssertTrue(b.name.hasPrefix("Due "))
        XCTAssertFalse(b.name.contains("Today"))
        XCTAssertTrue(b.name.contains("10"))
        XCTAssertEqual(b.icon, .emoji("📅"))
        XCTAssertEqual(DueToday.boardName(day: "not a day"), "Due Today")
    }
}
