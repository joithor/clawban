import XCTest
@testable import Clawban

/// Board configuration via MCP: models, mate instructions, auto-move toggles, update_board, and start_mate.
@MainActor
final class BoardConfigMCPTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-boardcfg-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private let providers = [
        T3Provider(id: "antigravity", name: "Antigravity", models: [
            T3Provider.Model(slug: "gemini-4-neon", name: "Gemini 4 Neon"),
        ]),
        T3Provider(id: "claudeAgent_claude_pool", name: "Claude Pool", models: [
            T3Provider.Model(slug: "claude-opus-5-5", name: "Claude Opus 5.5"),
        ]),
    ]

    private func makeRouter(_ store: AppStore) -> ToolRouter {
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.t3Projects = { [T3Project(id: "proj-web", title: "web-app", workspaceRoot: "/tmp/web-app")] }
        r.t3Providers = { self.providers }
        r.detectBranch = { _ in "main" }
        r.opener = { _ in true }
        return r
    }

    func testCreateBoardSetsModelsInstructionsAutoMoveAndStartsMate() async throws {
        let store = AppStore(fileURL: fileURL)
        let r = makeRouter(store)
        var startedFor: [UUID] = []
        r.startMateWithMinion = { id in
            startedFor.append(id)
            let mate = MateLink(threadID: "mcp:mate-1")
            let minion = MateLink(threadID: "mcp:minion-1")
            store.setMate(mate, for: id)
            store.setMinion(minion, for: id)
            return (mate, nil)
        }

        let res = await r.call(name: "clawban_create_board", arguments: [
            "name": "PR Review",
            "kind": "personal",
            "t3_project": "web-app",
            "auto_move_cards": true,
            "move_to_review_on_finish": true,
            "models": ["all": "antigravity/gemini-4-neon"],
            "mate_instructions": "Review PRs without posting.",
            "start_mate": true,
        ])
        XCTAssertFalse(res.isError, res.text)
        let board = try XCTUnwrap(store.boards.first { $0.name == "PR Review" })
        XCTAssertEqual(startedFor, [board.id])
        XCTAssertEqual(board.t3?.autoMoveCards, true)
        XCTAssertEqual(board.t3?.movesToReviewOnFinish, true)
        XCTAssertEqual(board.models?.mate, T3ModelChoice(provider: "antigravity", model: "gemini-4-neon"))
        XCTAssertEqual(board.models?.minion, T3ModelChoice(provider: "antigravity", model: "gemini-4-neon"))
        XCTAssertEqual(board.models?.agent, T3ModelChoice(provider: "antigravity", model: "gemini-4-neon"))
        XCTAssertEqual(board.mateInstructions, "Review PRs without posting.")
        XCTAssertEqual(board.mate?.threadID, "mcp:mate-1")
        XCTAssertEqual(board.minion?.threadID, "mcp:minion-1")
    }

    func testUpdateBoardAndStartMate() async throws {
        let store = AppStore(fileURL: fileURL)
        let r = makeRouter(store)
        var starts = 0
        r.startMateWithMinion = { id in
            starts += 1
            let mate = MateLink(threadID: "mcp:mate-\(starts)")
            let minion = MateLink(threadID: "mcp:minion-\(starts)")
            store.setMate(mate, for: id)
            store.setMinion(minion, for: id)
            return (mate, nil)
        }

        let created = await r.call(name: "clawban_create_board", arguments: [
            "name": "Triage", "kind": "personal", "make_me_mate": false,
        ])
        XCTAssertFalse(created.isError, created.text)

        // Starting a mate before linking a T3 project is refused.
        let noProject = await r.call(name: "clawban_start_mate", arguments: ["board": "Triage"])
        XCTAssertTrue(noProject.isError)

        // Update project, models, instructions, and finish toggle.
        let updated = await r.call(name: "clawban_update_board", arguments: [
            "board": "Triage",
            "t3_project": "web-app",
            "move_to_review_on_finish": true,
            "models": ["all": "claudeAgent_claude_pool/claude-opus-5-5", "agent": "antigravity/gemini-4-neon"],
            "mate_instructions": "Only run on call.",
        ])
        XCTAssertFalse(updated.isError, updated.text)
        let board = try XCTUnwrap(store.boards.first { $0.name == "Triage" })
        XCTAssertEqual(board.t3?.projectID, "proj-web")
        XCTAssertEqual(board.t3?.movesToReviewOnFinish, true)
        XCTAssertEqual(board.models?.mate, T3ModelChoice(provider: "claudeAgent_claude_pool", model: "claude-opus-5-5"))
        XCTAssertEqual(board.models?.minion, T3ModelChoice(provider: "claudeAgent_claude_pool", model: "claude-opus-5-5"))
        XCTAssertEqual(board.models?.agent, T3ModelChoice(provider: "antigravity", model: "gemini-4-neon"))
        XCTAssertEqual(board.mateInstructions, "Only run on call.")

        // Start mate once, then verify idempotency on second call.
        let s1 = await r.call(name: "clawban_start_mate", arguments: ["board": "Triage"])
        XCTAssertFalse(s1.isError, s1.text)
        XCTAssertEqual(starts, 1)
        let s2 = await r.call(name: "clawban_start_mate", arguments: ["board": "Triage"])
        XCTAssertFalse(s2.isError, s2.text)
        XCTAssertEqual(starts, 1, "Existing mate + minion are kept")

        // Clearing instructions and one role model works.
        let cleared = await r.call(name: "clawban_update_board", arguments: [
            "board": "Triage",
            "mate_instructions": "",
            "models": ["agent": ""],
            "move_to_review_on_finish": false,
        ])
        XCTAssertFalse(cleared.isError, cleared.text)
        let after = try XCTUnwrap(store.board(board.id))
        XCTAssertNil(after.mateInstructions)
        XCTAssertNil(after.models?.agent)
        XCTAssertNotNil(after.models?.mate)
        XCTAssertFalse(after.t3?.movesToReviewOnFinish ?? true)
    }
}
