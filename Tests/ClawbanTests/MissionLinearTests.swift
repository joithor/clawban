import XCTest
@testable import Clawban

/// Opt-in mirroring of missions to Linear milestones (docs/missions.md, "Linear"), against `FakeLinearProtocol`.
@MainActor
final class MissionLinearTests: XCTestCase {
    private var fileURL: URL!
    private let fakeClient = LinearClient(apiKey: "fake", session: FakeLinearProtocol.session())
    private let stamp = "2026-12-05T10:00:00.000Z"
    private let later = "2026-12-06T10:00:00.000Z"

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-mlinear-\(UUID()).json")
        FakeLinearProtocol.reset()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    final class Counter { var n = 0 }

    /// A Linear board (with the project "p" unless `project` is false) whose columns mirror the fake's states.
    private func setUp(project: Bool = true) -> (AppStore, LinearSync, Board, Counter) {
        let store = AppStore(fileURL: fileURL)
        let sync = LinearSync(store: store)
        let counter = Counter()
        store.onLocalLinearChange = { counter.n += 1 }
        let b = store.addBoard(Board(name: "Eng", columns: [],
                                     linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng",
                                                        projectID: project ? "p" : nil)))
        sync.reconcileColumns(boardID: b.id, states: [
            LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: nil),
            LinearState(id: "s-done", name: "Done", type: "completed", position: 3, color: nil),
        ])
        counter.n = 0
        return (store, sync, store.board(b.id)!, counter)
    }

    @discardableResult
    private func addMission(_ store: AppStore, _ board: Board, title: String = "Offline mode", goal: String = "Trails work offline",
                            phase: MissionPhase = .build, sync: Bool = true, milestone: String? = nil) -> Mission {
        var m = Mission(title: title, goal: goal)
        m.phase = phase
        m.syncToLinear = sync
        if let milestone {
            m.linear = MissionLinear(milestoneID: milestone, projectID: "p", url: nil, pushedName: title, pushedGoal: goal)
        }
        store.syncMutate { data in
            let i = data.boards.firstIndex { $0.id == board.id }!
            data.boards[i].missions = (data.boards[i].missions ?? []) + [m]
        }
        return m
    }

    private func mission(_ store: AppStore, _ board: Board, _ id: UUID) -> Mission? {
        store.board(board.id)?.allMissions.first { $0.id == id }
    }

    /// A card with an issue already in Linear (not dirty), optionally in a mission and a known milestone.
    private func syncedCard(_ store: AppStore, _ board: Board, issue: String, mission: UUID?, milestone: String?) -> UUID {
        let c = Card(boardID: board.id, columnID: board.columns[0].id, title: "Card \(issue)",
                     updatedAt: LinearDates.parse(stamp)!,
                     linear: CardLinear(issueID: issue, identifier: "ENG-\(issue)", url: "https://linear.app/x/\(issue)",
                                        remoteUpdatedAt: LinearDates.parse(stamp), milestoneID: milestone))
        store.syncMutate { data in
            var card = c
            card.missionID = mission
            data.cards.append(card)
        }
        return c.id
    }

    private func issueJSON(_ id: String, title: String? = nil, milestone: String?, updatedAt: String? = nil,
                           unreported: Bool = false) -> [String: Any] {
        var d: [String: Any] = [
            "id": id, "identifier": "ENG-\(id)", "title": title ?? "Card \(id)", "description": NSNull(), "priority": 0,
            "url": "https://linear.app/x/\(id)", "updatedAt": updatedAt ?? stamp, "dueDate": NSNull(), "sortOrder": 1,
            "archivedAt": NSNull(), "state": ["id": "s-todo"], "project": ["id": "p"], "labels": ["nodes": []],
            "projectMilestone": milestone.map { ["id": $0] as Any } ?? NSNull(),
        ]
        if unreported { d["milestoneUnreported"] = true }
        return d
    }

    private func issues(_ list: [[String: Any]]) throws -> [LinearIssue] {
        try JSONDecoder().decode([LinearIssue].self, from: JSONSerialization.data(withJSONObject: list))
    }

    private var milestoneOps: [String] { FakeLinearProtocol.ops.filter { $0.hasPrefix("milestone") } }

    /// Issue writes that only move an issue between milestones.
    private var milestoneMoves: [FakeLinearProtocol.Call] {
        FakeLinearProtocol.callList.filter { $0.op == "update" && ($0.variables["input"] as? [String: Any])?.keys.sorted() == ["projectMilestoneId"] }
    }

    /// A pass whose expected rejections (status messages) are returned instead of failing the test.
    @discardableResult
    private func pass(_ sync: LinearSync, _ board: Board) async -> String? {
        do { try await sync.sync(boardID: board.id, client: fakeClient); return nil } catch { return error.localizedDescription }
    }

    // MARK: Opt-in

    func testOffByDefaultMakesNoMilestoneCalls() async throws {
        let (store, sync, board, _) = setUp()
        let m = Mission(title: "Offline", goal: "g")
        XCTAssertFalse(m.syncToLinear, "Off by default")
        var built = m; built.phase = .build
        store.updateMissions(boardID: board.id) { $0 = [built] }
        let card = try XCTUnwrap(store.addCard(title: "Stage 1", boardID: board.id, columnID: board.columns[0].id))
        store.syncMutate { data in data.cards[data.cards.firstIndex { $0.id == card.id }!].missionID = m.id }

        let error = await pass(sync, board)
        XCTAssertNil(error)
        XCTAssertTrue(milestoneOps.isEmpty, "\(FakeLinearProtocol.ops)")
        let create = try XCTUnwrap(FakeLinearProtocol.callList.first { $0.op == "create" })
        XCTAssertNil((create.variables["input"] as? [String: Any])?["projectMilestoneId"])
        XCTAssertNil(mission(store, board, m.id)?.linear)
    }

    func testNoProjectOrNoLinearMakesNoCalls() async throws {
        let (store, sync, board, _) = setUp(project: false)
        addMission(store, board)
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        XCTAssertTrue(milestoneOps.isEmpty)

        let personal = store.addBoard(Board(name: "P", columns: Board.personalColumns()))
        var m = Mission(title: "x", goal: "y"); m.phase = .build; m.syncToLinear = true
        store.updateMissions(boardID: personal.id) { $0 = [m] }
        XCTAssertTrue(LinearSync.eligibleMissions(store.board(personal.id)!).isEmpty)
        FakeLinearProtocol.clearCalls()
        try await sync.sync(boardID: personal.id, client: fakeClient)
        XCTAssertTrue(FakeLinearProtocol.ops.isEmpty, "A board without Linear makes no calls at all")
    }

    func testOptedInCreatesMilestoneOnceAndOnlyFromBuild() async throws {
        let (store, sync, board, _) = setUp()
        let planning = addMission(store, board, title: "Later", phase: .planning)
        let m = addMission(store, board)
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        XCTAssertEqual(milestoneOps, ["milestones", "milestoneCreate"])
        let create = try XCTUnwrap(FakeLinearProtocol.callList.first { $0.op == "milestoneCreate" })
        let input = try XCTUnwrap(create.variables["input"] as? [String: Any])
        XCTAssertEqual(input["name"] as? String, "Offline mode")
        XCTAssertEqual(input["description"] as? String, "Trails work offline")
        XCTAssertEqual(input["projectId"] as? String, "p")
        let saved = try XCTUnwrap(mission(store, board, m.id)?.linear)
        XCTAssertEqual(saved.milestoneID, "ms-new")
        XCTAssertEqual(saved.url, "https://linear.app/x/project/p")
        XCTAssertEqual(saved.pushedName, "Offline mode")
        XCTAssertNil(mission(store, board, planning.id)?.linear, "Planning missions don't sync yet")

        FakeLinearProtocol.clearCalls()
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        XCTAssertEqual(milestoneOps, ["milestones"], "Created once; nothing changed, so nothing written")
    }

    // MARK: Title and goal

    func testLocalRenameIsPushedAndRequestsASync() async throws {
        let (store, sync, board, pushes) = setUp()
        let m = addMission(store, board)
        await pass(sync, board)
        store.updateMissions(boardID: board.id) { list in list[list.firstIndex { $0.id == m.id }!].title = "Offline maps" }
        XCTAssertEqual(pushes.n, 1, "A synced mission's rename asks for a sync")
        FakeLinearProtocol.clearCalls()
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        let update = try XCTUnwrap(FakeLinearProtocol.callList.first { $0.op == "milestoneUpdate" })
        XCTAssertEqual(update.variables["id"] as? String, "ms-new")
        XCTAssertEqual((update.variables["input"] as? [String: Any])?["name"] as? String, "Offline maps")
        XCTAssertEqual(mission(store, board, m.id)?.linear?.pushedName, "Offline maps")
        FakeLinearProtocol.clearCalls()
        await pass(sync, board)
        XCTAssertEqual(milestoneOps, ["milestones"])

        // A mission that doesn't sync asks for nothing.
        let quiet = addMission(store, board, title: "Quiet", sync: false)
        pushes.n = 0
        store.updateMissions(boardID: board.id) { list in list[list.firstIndex { $0.id == quiet.id }!].title = "Still quiet" }
        XCTAssertEqual(pushes.n, 0)
    }

    func testRemoteRenameIsPulled() async throws {
        let (store, sync, board, _) = setUp()
        let m = addMission(store, board)
        await pass(sync, board)
        FakeLinearProtocol.setMilestones([["id": "ms-new", "name": "Offline (Linear)", "description": "Trails work offline",
                                           "updatedAt": later]])
        FakeLinearProtocol.clearCalls()
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        XCTAssertEqual(mission(store, board, m.id)?.title, "Offline (Linear)")
        XCTAssertEqual(mission(store, board, m.id)?.linear?.pushedName, "Offline (Linear)")
        XCTAssertEqual(mission(store, board, m.id)?.linear?.remoteUpdatedAt, LinearDates.parse(later))
        XCTAssertFalse(milestoneOps.contains("milestoneUpdate"), "Nothing to push back")
    }

    func testBothChangedLocalWinsFieldByField() async throws {
        let (store, sync, board, _) = setUp()
        let m = addMission(store, board)
        await pass(sync, board)
        // Linear renamed it and changed its description; the mission was renamed too.
        FakeLinearProtocol.setMilestones([["id": "ms-new", "name": "Linear name", "description": "Linear goal", "updatedAt": later]])
        store.updateMissions(boardID: board.id) { list in list[list.firstIndex { $0.id == m.id }!].title = "Local name" }
        FakeLinearProtocol.clearCalls()
        do { let r = await pass(sync, board); XCTAssertNil(r) }
        let saved = try XCTUnwrap(mission(store, board, m.id))
        XCTAssertEqual(saved.title, "Local name", "Both changed the name: the mission wins")
        XCTAssertEqual(saved.goal, "Linear goal", "Only Linear changed the goal: taken")
        let update = try XCTUnwrap(FakeLinearProtocol.callList.first { $0.op == "milestoneUpdate" })
        XCTAssertEqual((update.variables["input"] as? [String: Any])?["name"] as? String, "Local name")
        XCTAssertEqual((update.variables["input"] as? [String: Any])?["description"] as? String, "Linear goal")
    }

    func testMilestoneDeletedInLinearTurnsSyncOff() async throws {
        let (store, sync, board, pushes) = setUp()
        let m = addMission(store, board)
        await pass(sync, board)
        FakeLinearProtocol.setMilestones(FakeLinearProtocol.defaultMilestones)  // ms-new is gone
        FakeLinearProtocol.clearCalls()
        let error = await pass(sync, board)
        XCTAssertTrue(error?.contains("deleted") == true, error ?? "no status message")
        let saved = try XCTUnwrap(mission(store, board, m.id))
        XCTAssertNil(saved.linear)
        XCTAssertFalse(saved.syncToLinear)
        XCTAssertEqual(saved.linearNote, "The Linear milestone was deleted, so sync was turned off.")
        XCTAssertFalse(milestoneOps.contains("milestoneCreate"), "Not made again")
        FakeLinearProtocol.clearCalls()
        let clean2 = await pass(sync, board); XCTAssertNil(clean2, "The next pass is clean")
        XCTAssertTrue(milestoneOps.isEmpty)

        // Turning it back on clears the note and asks for a sync, which makes a new milestone.
        pushes.n = 0
        store.setMissionLinearSync(boardID: board.id, missionID: m.id, on: true)
        XCTAssertNil(mission(store, board, m.id)?.linearNote)
        XCTAssertEqual(pushes.n, 1)
        await pass(sync, board)
        XCTAssertNotNil(mission(store, board, m.id)?.linear)

        // Off leaves the milestone alone.
        store.setMissionLinearSync(boardID: board.id, missionID: m.id, on: false)
        FakeLinearProtocol.clearCalls()
        await pass(sync, board)
        XCTAssertTrue(milestoneOps.isEmpty)
        XCTAssertNotNil(mission(store, board, m.id)?.linear, "Kept, in case it's turned on again")
    }

    // MARK: Cards

    func testDirtyCardCarriesMilestoneAndOthersAreMoved() async throws {
        let (store, sync, board, _) = setUp()
        let m = addMission(store, board, milestone: "ms-1")
        let new = try XCTUnwrap(store.addCard(title: "Stage 1", boardID: board.id, columnID: board.columns[0].id))
        let plain = try XCTUnwrap(store.addCard(title: "Plain", boardID: board.id, columnID: board.columns[0].id))
        store.syncMutate { data in data.cards[data.cards.firstIndex { $0.id == new.id }!].missionID = m.id }
        // Already in Linear, not dirty: one put in the mission, one taken out of it.
        let joined = syncedCard(store, board, issue: "j", mission: m.id, milestone: nil)
        let left = syncedCard(store, board, issue: "l", mission: nil, milestone: "ms-1")
        let other = syncedCard(store, board, issue: "o", mission: nil, milestone: "ms-2")
        FakeLinearProtocol.setIssues([
            issueJSON("new-101", title: "Stage 1", milestone: "ms-1"), issueJSON("new-102", title: "Plain", milestone: nil),
            issueJSON("j", milestone: "ms-1"), issueJSON("l", milestone: nil), issueJSON("o", milestone: "ms-2"),
        ])

        do { let r = await pass(sync, board); XCTAssertNil(r) }
        let creates = FakeLinearProtocol.callList.filter { $0.op == "create" }
        let byTitle = Dictionary(uniqueKeysWithValues: creates.map { (($0.variables["input"] as? [String: Any])?["title"] as? String ?? "", $0) })
        XCTAssertEqual((byTitle["Stage 1"]?.variables["input"] as? [String: Any])?["projectMilestoneId"] as? String, "ms-1")
        XCTAssertNil((byTitle["Plain"]?.variables["input"] as? [String: Any])?["projectMilestoneId"])
        XCTAssertEqual(store.card(new.id)?.linear?.milestoneID, "ms-1")
        XCTAssertNil(store.card(plain.id)?.linear?.milestoneID)

        let moves = milestoneMoves.map { ($0.variables["id"] as? String ?? "", ($0.variables["input"] as? [String: Any])?["projectMilestoneId"]) }
        XCTAssertEqual(moves.count, 2, "\(moves)")
        XCTAssertEqual(moves.first { $0.0 == "j" }?.1 as? String, "ms-1")
        XCTAssertTrue(moves.first { $0.0 == "l" }?.1 is NSNull, "Left a synced mission: out of its milestone")
        XCTAssertEqual(store.card(joined)?.linear?.milestoneID, "ms-1")
        XCTAssertNil(store.card(left)?.linear?.milestoneID)
        XCTAssertEqual(store.card(other)?.linear?.milestoneID, "ms-2", "A milestone no mission mirrors is left alone")
        XCTAssertEqual(store.card(joined)?.missionID, m.id)

        FakeLinearProtocol.clearCalls()
        await pass(sync, board)
        XCTAssertTrue(milestoneMoves.isEmpty, "Nothing left to move")
    }

    func testDirtyCardLeavingSyncedMissionCarriesClear() async throws {
        let (store, sync, board, _) = setUp()
        addMission(store, board, milestone: "ms-1")
        let id = syncedCard(store, board, issue: "x", mission: nil, milestone: "ms-1")
        store.syncMutate { data in data.cards[data.cards.firstIndex { $0.id == id }!].dirty = true }
        FakeLinearProtocol.setIssues([issueJSON("x", milestone: nil)])
        await pass(sync, board)
        let update = try XCTUnwrap(FakeLinearProtocol.callList.first { $0.op == "update" })
        XCTAssertTrue((update.variables["input"] as? [String: Any])?["projectMilestoneId"] is NSNull)
        XCTAssertNil(store.card(id)?.linear?.milestoneID)
    }

    func testCardFollowsItsIssueBetweenMilestones() throws {
        let (store, sync, board, _) = setUp()
        let a = addMission(store, board, title: "A", milestone: "ms-1")
        let b = addMission(store, board, title: "B", milestone: "ms-2")
        let id = syncedCard(store, board, issue: "x", mission: a.id, milestone: "ms-1")

        sync.pull(boardID: board.id, issues: try issues([issueJSON("x", milestone: "ms-2", updatedAt: later)]))
        XCTAssertEqual(store.card(id)?.missionID, b.id, "Moved to B's milestone in Linear: now in B")
        XCTAssertEqual(store.card(id)?.linear?.milestoneID, "ms-2")

        sync.pull(boardID: board.id, issues: try issues([issueJSON("x", milestone: nil, updatedAt: later)]))
        XCTAssertNil(store.card(id)?.missionID, "Taken out of the milestone: out of the mission")

        // New issues: one in a synced milestone joins its mission; one in a milestone no mission mirrors doesn't.
        sync.pull(boardID: board.id, issues: try issues([
            issueJSON("x", milestone: nil, updatedAt: later), issueJSON("n1", milestone: "ms-1"), issueJSON("n2", milestone: "ms-9"),
        ]))
        let cards = store.cards(in: board.id)
        XCTAssertEqual(cards.first { $0.linear?.issueID == "n1" }?.missionID, a.id)
        XCTAssertNil(cards.first { $0.linear?.issueID == "n2" }?.missionID)
        XCTAssertEqual(store.board(board.id)?.allMissions.count, 2, "Milestones are never imported as missions")
    }

    func testMoveInLinearToAnUnmirroredMilestoneWinsEvenWithNoRecordedMilestone() throws {
        let (store, sync, board, _) = setUp()
        let a = addMission(store, board, title: "A", milestone: "ms-1")
        // Put in the mission locally, its milestone never recorded (not pushed yet).
        let id = syncedCard(store, board, issue: "x", mission: a.id, milestone: nil)
        sync.pull(boardID: board.id, issues: try issues([issueJSON("x", milestone: "ms-9", updatedAt: later)]))
        XCTAssertNil(store.card(id)?.missionID, "Linear's move wins: the card isn't dragged back into the mission")
        XCTAssertEqual(store.card(id)?.linear?.milestoneID, "ms-9")
    }

    func testDirtyCardOrUnsyncedMissionDoesNotFollowLinear() throws {
        let (store, sync, board, _) = setUp()
        let a = addMission(store, board, title: "A", milestone: "ms-1")
        let local = addMission(store, board, title: "Local", sync: false)
        let dirty = syncedCard(store, board, issue: "d", mission: a.id, milestone: "ms-1")
        store.syncMutate { data in data.cards[data.cards.firstIndex { $0.id == dirty }!].dirty = true }
        let inLocal = syncedCard(store, board, issue: "l", mission: local.id, milestone: "ms-2")
        sync.pull(boardID: board.id, issues: try issues([issueJSON("d", milestone: nil, updatedAt: later),
                                                        issueJSON("l", milestone: nil, updatedAt: later)]))
        XCTAssertEqual(store.card(dirty)?.missionID, a.id, "Unpushed edits: the card keeps its mission")
        XCTAssertEqual(store.card(inLocal)?.missionID, local.id, "A mission that doesn't sync ignores Linear's milestones")
    }

    func testUnreportedMilestoneDoesNotClearMission() throws {
        let (store, sync, board, _) = setUp()
        let a = addMission(store, board, milestone: "ms-1")
        let id = syncedCard(store, board, issue: "x", mission: a.id, milestone: "ms-1")
        sync.pull(boardID: board.id, issues: try issues([issueJSON("x", milestone: nil, updatedAt: later, unreported: true)]))
        XCTAssertEqual(store.card(id)?.missionID, a.id)
        XCTAssertEqual(store.card(id)?.linear?.milestoneID, "ms-1", "Unknown is not cleared")
    }

    func testMissionFromAnotherProjectGetsANewMilestone() async throws {
        let (store, sync, board, _) = setUp()
        let m = addMission(store, board)
        // The mission's milestone is in another project: a new one is made in this one.
        store.syncMutate { data in
            let bi = data.boards.firstIndex { $0.id == board.id }!
            data.boards[bi].missions![0].linear = MissionLinear(milestoneID: "elsewhere", projectID: "other",
                                                                pushedName: m.title, pushedGoal: m.goal)
        }
        await pass(sync, board)
        XCTAssertEqual(mission(store, board, m.id)?.linear?.projectID, "p")
        XCTAssertEqual(mission(store, board, m.id)?.linear?.milestoneID, "ms-new")
    }

    // MARK: Decoding and demo

    func testOldMissionAndCardJSONDecodeWithSyncOff() throws {
        var m = Mission(title: "Old", goal: "g")
        m.syncToLinear = true
        m.linearNote = "note"
        m.linear = MissionLinear(milestoneID: "ms", projectID: "p", pushedName: "Old", pushedGoal: "g")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(m)) as? [String: Any])
        for k in ["syncToLinear", "linear", "linearNote"] { XCTAssertNotNil(obj.removeValue(forKey: k), k) }
        let old = try AppStore.decoder.decode(Mission.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertFalse(old.syncToLinear)
        XCTAssertNil(old.linear)
        XCTAssertNil(old.linearNote)

        let link = CardLinear(issueID: "i", identifier: "ENG-1", url: "u", milestoneID: "ms")
        var lobj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(link)) as? [String: Any])
        XCTAssertEqual(lobj.removeValue(forKey: "milestoneID") as? String, "ms")
        XCTAssertNil(try AppStore.decoder.decode(CardLinear.self, from: JSONSerialization.data(withJSONObject: lobj)).milestoneID)
    }

    func testDemoNeverReachesLinear() async throws {
        let store = AppStore(fileURL: fileURL)
        let sync = LinearSync(store: store)
        XCTAssertFalse(sync.isDemo, "Tests aren't a demo run")
        sync.useOAuthForTesting(LinearOAuthTokens(accessToken: "fake", refreshToken: nil, expiresAt: nil, clientID: "c"))
        XCTAssertNotNil(sync.client)
        sync.isDemo = true
        XCTAssertNil(sync.client)
        XCTAssertFalse(sync.isConfigured)
        guard sync.client == nil else { return }
        await sync.syncAll()  // returns at once: no client
        XCTAssertNil(sync.lastSyncedAt, "No pass ran")
    }
}
