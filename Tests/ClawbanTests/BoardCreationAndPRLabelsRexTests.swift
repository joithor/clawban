import XCTest
@testable import Clawban

final class BoardCreationAndPRLabelsRexTests: XCTestCase {
    func testNewRexBoardPreservesRexModelsAndPRLabelsWhileT3EmitsZeroRexKeys() throws {
        let rexModels = BoardSettingsLogic.buildRexModels(
            mateCLI: .claude, mateModel: "claude-opus-4-6",
            minionCLI: .codex, minionModel: "gpt-5.4",
            agentCLI: .agy, agentModel: "gemini-3.1-pro"
        )
        let rex = RexWorkspaceLink(
            repoPath: "/tmp/my-repo",
            repoTitle: "my-repo",
            baseBranch: "main",
            autoMoveCards: true,
            moveToReviewOnFinish: true,
            projectFolder: nil,
            useClove: true,
            approveCloveSteps: nil,
            autoRemoveCleanWorktree: true,
            sessionName: nil,
            models: rexModels
        )
        let rexBoard = BoardSettingsLogic.buildNewBoard(
            name: "Rex Board",
            symbol: "terminal",
            icon: nil,
            columns: Board.personalColumns(),
            linear: nil,
            t3: nil,
            rex: rex,
            models: BoardModels(),
            prLabels: ["ai-generated", "rex"],
            settleOnDone: true
        )

        XCTAssertTrue(rexBoard.hasAgentWorkspace)
        XCTAssertEqual(rexBoard.rex?.repoPath, "/tmp/my-repo")
        XCTAssertEqual(rexBoard.rex?.models?.mate, RexCLIChoice(cli: .claude, model: "claude-opus-4-6"))
        XCTAssertEqual(rexBoard.rex?.models?.minion, RexCLIChoice(cli: .codex, model: "gpt-5.4"))
        XCTAssertEqual(rexBoard.rex?.models?.agent, RexCLIChoice(cli: .agy, model: "gemini-3.1-pro"))
        XCTAssertEqual(rexBoard.prLabels, ["ai-generated", "rex"])
        XCTAssertEqual(rexBoard.rex?.autoRemovesCleanWorktree, true)
        XCTAssertEqual(rexBoard.rex?.approvesCloveSteps, false)

        // T3 board emits zero Rex keys in JSON.
        let t3 = T3Link(projectID: "p1", projectTitle: "App", workspaceRoot: "/tmp/app")
        let t3Board = BoardSettingsLogic.buildNewBoard(
            name: "T3 Board",
            symbol: "checklist",
            icon: nil,
            columns: Board.personalColumns(),
            linear: nil,
            t3: t3,
            rex: nil,
            models: BoardModels(),
            prLabels: ["t3-pr"],
            settleOnDone: true
        )
        let json = String(decoding: try JSONEncoder().encode(t3Board), as: UTF8.self)
        XCTAssertFalse(json.contains("\"rex\""))
        XCTAssertEqual(t3Board.prLabels, ["t3-pr"])
    }

    @MainActor
    func testDueTodayInheritsAndMergesRexWorkspaceAndModels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("duetoday-rex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let linear = LinearSync(store: store)
        linear.saveKey("test-key-not-real")
        defer { linear.removeKey() }

        let inheritedRex = RexWorkspaceLink(
            repoPath: "/tmp/rex-repo",
            repoTitle: "rex-repo",
            baseBranch: "main",
            useClove: true,
            models: BoardRexModels(
                mate: RexCLIChoice(cli: .claude, model: "claude-opus-4-6"),
                minion: RexCLIChoice(cli: .codex, model: "gpt-5.4"),
                agent: RexCLIChoice(cli: .claude, model: nil)
            )
        )
        var misc = Board(name: "Misc", columns: Board.personalColumns())
        misc.rex = inheritedRex
        _ = store.addBoardQuietly(misc)

        // Verify DueToday.inheritedBoard picks up the Rex Misc board.
        let picked = DueToday.inheritedBoard(in: store.data.boards, excludingDay: "2026-12-15")
        XCTAssertEqual(picked?.id, misc.id)

        let issueJSON = """
        {"id":"iss-1","identifier":"ENG-1","title":"Ship Rex","description":null,"priority":2,
         "url":"https://linear.app/test/issue/ENG-1","updatedAt":"2026-12-15T10:00:00.000Z",
         "state":{"id":"s1","name":"Todo","type":"unstarted"},"team":{"id":"t1","key":"ENG","name":"Engineering"},
         "dueDate":"2026-12-15"}
        """
        let issue = try JSONDecoder().decode(LinearIssueDetail.self, from: Data(issueJSON.utf8))

        let auto = DueTodayAutomation(store: store, linear: linear)
        auto.today = { "2026-12-15" }
        auto.fetch = { _, _, _ in [issue] }
        auto.fetchStates = { _, _ in [:] }
        var mateStartedFor: UUID?
        auto.startMate = { id in mateStartedFor = id }

        let overrideModels = BoardRexModels(mate: nil, minion: nil, agent: RexCLIChoice(cli: .agy, model: "gemini-3.1-pro"))
        let outcome = try await auto.run(
            day: "2026-12-15",
            instructions: "Triage today's tickets",
            rexModels: overrideModels,
            startMateIfNew: true
        )

        XCTAssertTrue(outcome.created)
        XCTAssertEqual(outcome.board.rex?.repoPath, "/tmp/rex-repo")
        XCTAssertEqual(outcome.board.rex?.models?.mate, RexCLIChoice(cli: .claude, model: "claude-opus-4-6"))
        XCTAssertEqual(outcome.board.rex?.models?.minion, RexCLIChoice(cli: .codex, model: "gpt-5.4"))
        XCTAssertEqual(outcome.board.rex?.models?.agent, RexCLIChoice(cli: .agy, model: "gemini-3.1-pro"))
        XCTAssertEqual(mateStartedFor, outcome.board.id)
    }

    @MainActor
    func testSuggestedMatesPrefillsRexBoardOnRexOnlySetup() {
        let team = LinearTeam(id: "team-1", key: "ENG", name: "Engineering")
        let project = LinearMyProject(id: "proj-2", name: "Rex Migration", url: nil, teams: .init(nodes: [team]))
        var rexBoard = Board(name: "Core", columns: Board.personalColumns())
        rexBoard.linear = LinearLink(teamID: "team-1", teamKey: "ENG", teamName: "Engineering")
        rexBoard.rex = RexWorkspaceLink(repoPath: "/tmp/core", repoTitle: "core")

        let prefill = SuggestedMates.prefill(for: project, boards: [rexBoard], rexEnabled: true)
        XCTAssertNil(prefill.t3)
        XCTAssertEqual(prefill.rex?.repoPath, "/tmp/core")
        XCTAssertTrue(prefill.startMate)

        // When Rex is disabled, SuggestedMates must not prefill an older Rex board.
        let disabledPrefill = SuggestedMates.prefill(for: project, boards: [rexBoard], rexEnabled: false)
        XCTAssertNil(disabledPrefill.rex)
        XCTAssertNil(disabledPrefill.t3)
    }

    func testGitHubLabelsCardReposAndPRLabelsShowSettingsResolveRex() {
        let boardID = UUID()
        let colID = UUID()
        var rexCard = Card(boardID: boardID, columnID: colID, title: "Fix Rex")
        rexCard.rex = RexWorkspaceLink(repoPath: "/tmp/rex-service", repoTitle: "rex-service")

        var hybridCard = Card(boardID: boardID, columnID: colID, title: "Fallback T3")
        hybridCard.t3 = T3Link(projectID: "p-fb", projectTitle: "Fallback", workspaceRoot: "/tmp/fallback")
        hybridCard.agent = CardAgent(threadID: "rx-1", status: .running, runtime: .rex)

        let repos = GitHubLabelLogic.cardRepos(cards: [rexCard, hybridCard], lastProjectID: nil)
        XCTAssertEqual(Set(repos.map(\.root)), Set(["/tmp/rex-service", "/tmp/fallback"]))
        XCTAssertTrue(repos.contains { $0.title == "rex-service" })

        // Effective workspace root resolves card.rex and board.rex for CardPRLabelsSheet.
        var rexBoard = Board(id: boardID, name: "Rex", columns: [BoardColumn(id: colID, name: "Todo", role: .todo, colorHex: "#888")])
        rexBoard.rex = RexWorkspaceLink(repoPath: "/tmp/board-repo", repoTitle: "board-repo")
        let plainCard = Card(boardID: boardID, columnID: colID, title: "Plain")
        XCTAssertEqual(AppStore.effectiveWorkspaceRoot(rexCard, rexBoard), "/tmp/rex-service")
        XCTAssertEqual(AppStore.effectiveWorkspaceRoot(plainCard, rexBoard), "/tmp/board-repo")

        // PRLabelLogic shows settings for Rex board or Rex card.
        XCTAssertTrue(PRLabelLogic.showsSettings(boardHasAgentWorkspace: true, labels: [], cards: []))
        XCTAssertTrue(PRLabelLogic.showsSettings(boardHasAgentWorkspace: false, labels: [], cards: [rexCard]))
        XCTAssertFalse(PRLabelLogic.showsSettings(boardHasAgentWorkspace: false, labels: [], cards: [plainCard]))
    }

    func testLiveAgentSwitchGuardAndModelSlugValidation() {
        let boardID = UUID()
        let colID = UUID()
        let board = Board(id: boardID, name: "B", columns: [BoardColumn(id: colID, name: "Todo", role: .todo, colorHex: "#888")])
        var runningCard = Card(boardID: boardID, columnID: colID, title: "Active")
        runningCard.agent = CardAgent(threadID: "t1", status: .running)
        var doneCard = Card(boardID: boardID, columnID: colID, title: "Done")
        doneCard.agent = CardAgent(threadID: "t2", status: .completed)

        XCTAssertFalse(BoardSettingsLogic.hasLiveAgents(on: board, cards: [doneCard]))
        XCTAssertTrue(BoardSettingsLogic.hasLiveAgents(on: board, cards: [runningCard]))

        XCTAssertTrue(BoardSettingsLogic.isValidOptionalModelSlug(""))
        XCTAssertTrue(BoardSettingsLogic.isValidOptionalModelSlug("claude-sonnet-4-5"))
        XCTAssertFalse(BoardSettingsLogic.isValidOptionalModelSlug("--dangerously-skip-permissions"))
        XCTAssertFalse(BoardSettingsLogic.isValidOptionalModelSlug("bad model\n"))
    }
}
