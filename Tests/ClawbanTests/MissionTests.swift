import XCTest
@testable import Clawban

/// Missions (docs/missions.md): the model, the messages to the mate, and the tools it plans with.
@MainActor
final class MissionTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-mission-\(UUID())/store.json")
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func setup() -> (AppStore, Board, ToolRouter) {
        let store = AppStore(fileURL: fileURL)
        let b = store.addBoard(Board(name: "Trailhead", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "mate-1"), for: b.id)
        return (store, store.board(b.id)!, ToolRouter(store: store, linear: nil, agents: AgentMonitor(store: store)))
    }

    private let mate = ToolContext(t3ThreadID: "mate-1")

    // MARK: Model

    func testAnswersAreNumberedInTheUsersWords() {
        var m = Mission(title: "Offline", goal: "Saved trails work offline")
        m.phase = .planning
        let q1 = MissionQuestion(question: "Which edit wins?")
        let q2 = MissionQuestion(question: "How many trails?")
        m.questions = [q1, q2]
        let d1 = m.answer(q1.id, with: "  Ask on conflict  ")
        XCTAssertEqual(d1?.tag, "D1")
        XCTAssertEqual(d1?.answer, "Ask on conflict")
        XCTAssertEqual(m.answer(q2.id, with: "50")?.tag, "D2")
        XCTAssertTrue(m.questions.isEmpty)
        XCTAssertNil(m.answer(q1.id, with: "again"), "A question is answered once")
    }

    func testBlankAnswerChangesNothing() {
        var m = Mission(title: "t", goal: "g")
        let q = MissionQuestion(question: "?")
        m.questions = [q]
        XCTAssertNil(m.answer(q.id, with: "   "))
        XCTAssertEqual(m.questions.count, 1)
    }

    func testFindByIdTitleOrTheOnlyOpenMission() {
        let a = Mission(title: "Offline mode", goal: "Saved trails work offline")
        var b = Mission(title: "Search overhaul", goal: "Faster search")
        XCTAssertEqual(Missions.find(nil, in: [a], live: nil)?.id, a.id, "The only open mission")
        XCTAssertNil(Missions.find(nil, in: [a, b], live: nil), "Two open: be specific")
        XCTAssertEqual(Missions.find(nil, in: [a, b], live: b.id)?.id, b.id, "The live one")
        XCTAssertEqual(Missions.find("offline", in: [a, b], live: nil)?.id, a.id)
        XCTAssertEqual(Missions.find(b.id.uuidString, in: [a, b], live: nil)?.id, b.id)
        b.phase = .cancelled
        XCTAssertEqual(Missions.find(nil, in: [a, b], live: nil)?.id, a.id, "A cancelled mission isn't open")
    }

    func testProgressCountsCardsInDoneColumns() {
        let board = Board(name: "B", columns: Board.personalColumns())
        let done = board.column(for: .done)!, todo = board.column(for: .todo)!
        let m = Mission(title: "t", goal: "g")
        var c1 = Card(boardID: board.id, columnID: done.id, title: "a"); c1.missionID = m.id
        var c2 = Card(boardID: board.id, columnID: todo.id, title: "b"); c2.missionID = m.id
        let c3 = Card(boardID: board.id, columnID: done.id, title: "other mission")
        let p = Missions.progress(of: m, cards: [c1, c2, c3], board: board)
        XCTAssertEqual(p.done, 1)
        XCTAssertEqual(p.total, 2)
    }

    func testMessagesCarryWhatTheMateNeeds() {
        var m = Mission(title: "Offline", goal: "Saved trails work offline")
        m.phase = .planning
        m.notes = "TRL-12 first"
        m.decisions = [MissionDecision(number: 1, question: "Which wins?", answer: "Ask on conflict")]
        XCTAssertTrue(Missions.startedMessage(m).contains("don't create cards"))
        let focus = Missions.focusMessage(m, from: Mission(title: "Search", goal: "x"))
        XCTAssertTrue(focus.contains("save where \"Search\" stands"), focus)
        XCTAssertTrue(focus.contains("D1 Ask on conflict"), focus)
        XCTAssertTrue(focus.contains("TRL-12 first"), focus)
        XCTAssertTrue(Missions.answerMessage(m, m.decisions[0]).contains("Decision D1"))
    }

    func testMissionsSurviveASaveAndReload() throws {
        let (store, b, _) = setup()
        var m = Mission(title: "Offline", goal: "g")
        m.phase = .planning
        m.agentDefaults = ["50 trails"]
        store.updateMissions(boardID: b.id) { $0.append(m) }
        store.setLiveMission(m.id, boardID: b.id)
        store.saveNow()
        let reloaded = AppStore(fileURL: fileURL)
        let rb = try XCTUnwrap(reloaded.board(b.id))
        let got = try XCTUnwrap(rb.allMissions.first)
        XCTAssertEqual(rb.allMissions.count, 1)
        XCTAssertEqual(got.id, m.id)
        XCTAssertEqual(got.phase, .planning)
        XCTAssertEqual(got.agentDefaults, ["50 trails"])
        XCTAssertEqual(rb.liveMissionID, m.id)
    }

    // MARK: Tools

    func testStartMissionProposesAndWaitsForTheUser() async throws {
        let (store, b, r) = setup()
        let res = await r.call(name: "clawban_start_mission",
                               arguments: ["goal": "Saved trails work offline", "autonomy": "run_to_end"], context: mate)
        XCTAssertFalse(res.isError, res.text)
        let m = try XCTUnwrap(store.board(b.id)?.allMissions.first)
        XCTAssertEqual(m.phase, .proposed, "Nothing starts until the user says so")
        XCTAssertEqual(m.autonomy, .runToEnd)
        XCTAssertEqual(m.title, "Saved trails work offline")
        let again = await r.call(name: "clawban_start_mission", arguments: ["goal": "saved trails work offline!"], context: mate)
        XCTAssertFalse(again.isError)
        XCTAssertEqual(store.board(b.id)?.allMissions.count, 1, "The same goal isn't proposed twice")
    }

    func testOnlyTheMateProposes() async {
        let (store, b, r) = setup()
        let res = await r.call(name: "clawban_start_mission", arguments: ["goal": "x", "board": "Trailhead"],
                               context: ToolContext(t3ThreadID: "some-card-agent"))
        XCTAssertTrue(res.isError)
        XCTAssertEqual(store.board(b.id)?.allMissions, [])
    }

    func testAskNeedsPlanningAndIsCapped() async throws {
        let (store, b, r) = setup()
        _ = await r.call(name: "clawban_start_mission", arguments: ["goal": "Saved trails work offline"], context: mate)
        let early = await r.call(name: "clawban_mission_ask", arguments: ["question": "Which edit wins?"], context: mate)
        XCTAssertTrue(early.isError, "Not before the user starts planning")

        store.updateMissions(boardID: b.id) { $0[0].phase = .planning }
        let ok = await r.call(name: "clawban_mission_ask",
                              arguments: ["question": "Which edit wins?", "options": ["Last write", "Ask", "Merge", "Other", "Fifth"],
                                          "blocks": "TRL-12"], context: mate)
        XCTAssertFalse(ok.isError, ok.text)
        let q = try XCTUnwrap(store.board(b.id)?.allMissions[0].questions.first)
        XCTAssertEqual(q.options.count, Missions.maxOptions)
        XCTAssertEqual(q.blocks, "TRL-12")

        let dup = await r.call(name: "clawban_mission_ask", arguments: ["question": "which edit wins"], context: mate)
        XCTAssertFalse(dup.isError)
        XCTAssertEqual(store.board(b.id)?.allMissions[0].questions.count, 1)
        for i in 0..<5 { _ = await r.call(name: "clawban_mission_ask", arguments: ["question": "Q\(i)"], context: mate) }
        XCTAssertEqual(store.board(b.id)?.allMissions[0].questions.count, Missions.pendingQuestionLimit)
    }

    func testUpdateKeepsNotesDefaultsAndCards() async throws {
        let (store, b, r) = setup()
        _ = await r.call(name: "clawban_start_mission", arguments: ["goal": "Saved trails work offline"], context: mate)
        let col = try XCTUnwrap(b.column(for: .todo))
        let card = try XCTUnwrap(store.addCard(title: "Offline storage", boardID: b.id, columnID: col.id))
        let res = await r.call(name: "clawban_update_mission",
                               arguments: ["notes": "TRL-12 first", "agent_defaults": ["50 trails", "Wi-Fi only"], "add_cards": ["Offline storage"]],
                               context: mate)
        XCTAssertFalse(res.isError, res.text)
        let m = try XCTUnwrap(store.board(b.id)?.allMissions.first)
        XCTAssertEqual(m.notes, "TRL-12 first")
        XCTAssertEqual(m.agentDefaults, ["50 trails", "Wi-Fi only"])
        XCTAssertEqual(store.data.cards.first { $0.id == card.id }?.missionID, m.id)
        XCTAssertTrue(m.decisions.isEmpty, "The mate can't write the user's decisions")

        let read = await r.call(name: "clawban_update_mission", arguments: [:], context: mate)
        XCTAssertTrue(read.text.contains("Saved trails work offline"), read.text)
    }

    func testACardBelongsToOneMission() async throws {
        let (store, b, r) = setup()
        var a = Mission(title: "Offline", goal: "Saved trails work offline"); a.phase = .planning
        var c = Mission(title: "Search", goal: "Faster search"); c.phase = .planning
        store.updateMissions(boardID: b.id) { $0 = [a, c] }
        let col = try XCTUnwrap(b.column(for: .todo))
        let card = try XCTUnwrap(store.addCard(title: "Shared", boardID: b.id, columnID: col.id))
        let first = await r.call(name: "clawban_update_mission", arguments: ["mission": "Offline", "add_cards": ["Shared"]], context: mate)
        XCTAssertFalse(first.isError, first.text)
        let second = await r.call(name: "clawban_update_mission", arguments: ["mission": "Search", "add_cards": ["Shared"]], context: mate)
        XCTAssertTrue(second.isError, "Already in another open mission")
        XCTAssertEqual(store.data.cards.first { $0.id == card.id }?.missionID, a.id)
    }

    // MARK: Approve

    final class Sent { var items: [(thread: String, text: String)] = [] }

    private static let goodBrief = "**Goal** Store saved trails on the device so they open offline.\n**Context** Mission Offline mode, D1.\n"
        + "**Steps** 1. Add TrailCache in Sources/Trails/TrailCache.swift. 2. Write each saved trail to it on save. "
        + "3. Read from it when the network is down.\n**Done when**\n- [ ] A saved trail opens in airplane mode\n"
        + "**Verify** Run the app, save a trail, turn on airplane mode, open it.\n**Out of scope** Sync."

    private func planning(minion: Bool) -> (AppStore, Board, ToolRouter, Sent, Mission) {
        let (store, b, r) = setup()
        if minion { store.setMinion(MateLink(threadID: "minion-1"), for: b.id) }
        let sent = Sent()
        r.t3Send = { sent.items.append(($0, $1)) }
        var m = Mission(title: "Offline mode", goal: "Saved trails work offline")
        m.phase = .planning
        m.decisions = [MissionDecision(number: 1, question: "When do edits sync?", answer: "When back online")]
        store.updateMissions(boardID: b.id) { $0 = [m] }
        return (store, store.board(b.id)!, r, sent, m)
    }

    private func submit(_ r: ToolRouter, stages: Int = 2) async -> ToolResult {
        await r.call(name: "clawban_submit_plan", arguments: [
            "summary": "Cache first (D1), then the offline banner.",
            "stages": (1...stages).map { ["title": "Stage \($0)", "brief": Self.goodBrief] },
            "agent_defaults": ["50 trails"],
        ], context: mate)
    }

    func testSubmitPlanWaitsForApprovalAndAsksTheMinionToVet() async throws {
        let (store, b, r, sent, _) = planning(minion: true)
        let res = await submit(r)
        XCTAssertFalse(res.isError, res.text)
        let m = try XCTUnwrap(store.board(b.id)?.allMissions.first)
        XCTAssertEqual(m.phase, .approve)
        XCTAssertEqual(m.stages.map(\.title), ["Stage 1", "Stage 2"])
        XCTAssertEqual(m.agentDefaults, ["50 trails"])
        XCTAssertNotNil(m.reviewRequestedAt)
        XCTAssertTrue(store.data.cards.filter { $0.boardID == b.id }.isEmpty, "No cards before the user approves")
        let vet = try XCTUnwrap(sent.items.first)
        XCTAssertEqual(vet.thread, "minion-1")
        XCTAssertTrue(vet.text.contains("S1 Stage 1") && vet.text.contains("D1 When back online"), vet.text)
    }

    func testSubmitPlanRefusesThinBriefsPendingQuestionsAndTheWrongPhase() async throws {
        let (store, b, r, _, _) = planning(minion: false)
        let thin = await r.call(name: "clawban_submit_plan",
                                arguments: ["summary": "s", "stages": [["title": "Do it", "brief": "fix it"]]], context: mate)
        XCTAssertTrue(thin.isError)
        XCTAssertTrue(thin.text.contains("S1"), thin.text)

        store.updateMissions(boardID: b.id) { $0[0].questions = [MissionQuestion(question: "Which edit wins?")] }
        let waiting = await submit(r)
        XCTAssertTrue(waiting.isError, "Decisions first")

        store.updateMissions(boardID: b.id) { $0[0].questions = []; $0[0].phase = .build }
        let late = await submit(r)
        XCTAssertTrue(late.isError, "Already approved")
        let tooMany = await submit(r, stages: Missions.maxStages + 1)
        XCTAssertTrue(tooMany.isError)
    }

    func testWithoutAMinionTheMateIsToldToVetIt() async throws {
        let (store, b, r, sent, _) = planning(minion: false)
        let res = await submit(r)
        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(res.text.contains("vet it yourself"), res.text)
        XCTAssertTrue(sent.items.isEmpty)
        XCTAssertNil(store.board(b.id)?.allMissions.first?.reviewRequestedAt)
    }

    func testMinionReadsThePlanThenRecordsAVerdictTheMateHears() async throws {
        let (store, b, r, sent, _) = planning(minion: true)
        _ = await submit(r)
        let minion = ToolContext(t3ThreadID: "minion-1")
        let read = await r.call(name: "clawban_review_plan", arguments: [:], context: minion)
        XCTAssertFalse(read.isError, read.text)
        XCTAssertTrue(read.text.contains("TrailCache.swift"), "The read includes every brief")

        let res = await r.call(name: "clawban_review_plan", arguments: [
            "verdict": "needs_work", "summary": "S2 lacks an error state.", "findings": ["S2: what shows offline with no cache?"],
        ], context: minion)
        XCTAssertFalse(res.isError, res.text)
        let review = try XCTUnwrap(store.board(b.id)?.allMissions.first?.review)
        XCTAssertEqual(review.verdict, .needsWork)
        XCTAssertEqual(review.by, "minion")
        XCTAssertEqual(review.findings, ["S2: what shows offline with no cache?"])
        let toMate = try XCTUnwrap(sent.items.last)
        XCTAssertEqual(toMate.thread, "mate-1")
        XCTAssertTrue(toMate.text.contains("NEEDS WORK"), toMate.text)

        let stranger = await r.call(name: "clawban_review_plan", arguments: ["verdict": "pass", "summary": "ok", "board": "Trailhead"],
                                    context: ToolContext(t3ThreadID: "card-agent"))
        XCTAssertTrue(stranger.isError, "Only the board's minion or mate vets")
        let bad = await r.call(name: "clawban_review_plan", arguments: ["verdict": "maybe", "summary": "?"], context: minion)
        XCTAssertTrue(bad.isError)
    }

    func testResubmittingClearsTheOldVerdict() async throws {
        let (store, b, r, _, _) = planning(minion: true)
        _ = await submit(r)
        store.updateMissions(boardID: b.id) { $0[0].review = MissionReview(verdict: .blocked, summary: "wrong goal", by: "minion") }
        XCTAssertFalse(try XCTUnwrap(store.board(b.id)?.allMissions.first).canApprove, "A blocked plan can't be approved")
        _ = await submit(r, stages: 3)
        let m = try XCTUnwrap(store.board(b.id)?.allMissions.first)
        XCTAssertNil(m.review)
        XCTAssertEqual(m.stages.count, 3)
        XCTAssertTrue(m.canApprove)
    }

    func testApprovingMakesOneLinkedCardPerStageAndStartsTheBuild() async throws {
        let (store, b, r, _, _) = planning(minion: false)
        _ = await submit(r, stages: 3)
        let id = try XCTUnwrap(store.board(b.id)?.allMissions.first?.id)
        let done = try XCTUnwrap(store.approveMission(id, boardID: b.id))
        XCTAssertEqual(done.mission.phase, .build)
        XCTAssertEqual(done.cards.map(\.title), ["Stage 1", "Stage 2", "Stage 3"])
        let cards = store.data.cards.filter { $0.boardID == b.id }
        XCTAssertEqual(cards.count, 3)
        XCTAssertTrue(cards.allSatisfy { $0.missionID == id && $0.notes == Self.goodBrief && $0.columnID == b.column(for: .todo)?.id })
        XCTAssertEqual(done.mission.stages.compactMap(\.cardID), done.cards.map(\.id), "Each stage knows its card")
        XCTAssertEqual(store.board(b.id)?.liveMissionID, id)
        XCTAssertEqual(Missions.progress(of: done.mission, cards: cards, board: b).total, 3)

        XCTAssertNil(store.approveMission(id, boardID: b.id), "Approving twice makes no more cards")
        XCTAssertEqual(store.data.cards.filter { $0.boardID == b.id }.count, 3)

        let msg = Missions.approvedMessage(done.mission, cards: done.cards)
        XCTAssertTrue(msg.contains("S1 \"Stage 1\"") && msg.contains("S3 \"Stage 3\""), msg)
        XCTAssertTrue(msg.contains("start S1's agent"), "Pause after each stage: one at a time")
        XCTAssertTrue(msg.contains("Never merge"))
    }

    func testKeepPlanningSendsItBackWithoutCards() async throws {
        let (store, b, r, _, _) = planning(minion: true)
        _ = await submit(r)
        let id = try XCTUnwrap(store.board(b.id)?.allMissions.first?.id)
        let back = try XCTUnwrap(store.keepPlanning(id, boardID: b.id))
        XCTAssertEqual(back.phase, .planning)
        XCTAssertNil(back.reviewRequestedAt)
        XCTAssertEqual(back.stages.count, 2, "The mate revises its stages rather than starting over")
        XCTAssertTrue(store.data.cards.filter { $0.boardID == b.id }.isEmpty)
        XCTAssertTrue(Missions.keepPlanningMessage(back, note: "Add an offline banner").contains("Add an offline banner"))
        XCTAssertNil(store.keepPlanning(id, boardID: b.id), "Only from Approve")
    }

    func testOldSavedMissionsStillLoad() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Offline","goal":"g","phase":"planning"}"#
        let m = try JSONDecoder().decode(Mission.self, from: Data(json.utf8))
        XCTAssertEqual(m.phase, .planning)
        XCTAssertTrue(m.stages.isEmpty)
        XCTAssertEqual(m.autonomy, .pauseEachStage)
    }

    func testMateGetsTheMissionRules() {
        XCTAssertTrue(MateSession.missions.contains("clawban_start_mission"))
        XCTAssertTrue(MateSession.missions.contains("clawban_submit_plan"))
        XCTAssertTrue(MateUpdates.entries.contains { $0.version == 14 })
    }
}
