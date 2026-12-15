import XCTest
@testable import Clawban

/// Verifies `REQ-1` and `REQ-2`: v0.1.147 T3 `store.json` files decode cleanly with `effectiveRuntime == .t3`
/// and re-encode with zero Rex keys while preserving legacy `"master"` / `"masterHandsOff"` keys.
final class T3StoreBackwardCompatibilityTests: XCTestCase {
    private static let legacyStoreJSON = """
    {
      "version": 1,
      "boards": [
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Web App",
          "symbol": "square.grid.3x1.below.line.grid.1x2",
          "columns": [
            { "id": "22222222-2222-2222-2222-222222222222", "name": "To Do", "role": "todo", "hidden": false },
            { "id": "33333333-3333-3333-3333-333333333333", "name": "In Progress", "role": "inProgress", "hidden": false },
            { "id": "44444444-4444-4444-4444-444444444444", "name": "Done", "role": "done", "hidden": false }
          ],
          "t3": {
            "projectID": "proj-web",
            "projectTitle": "web-app",
            "workspaceRoot": "/Users/sid/vitalize/web-app",
            "baseBranch": "main",
            "autoMoveCards": true
          },
          "master": {
            "threadID": "mcp:mate-111",
            "link": "https://app.t3.codes/threads/mate-111",
            "startedAt": 790000000
          },
          "minion": {
            "threadID": "mcp:minion-222",
            "startedAt": 790000000
          },
          "notifyMaster": true,
          "masterInstructions": "Keep cards concise.",
          "createdAt": 790000000,
          "sortOrder": 0
        }
      ],
      "cards": [
        {
          "id": "55555555-5555-5555-5555-555555555555",
          "boardID": "11111111-1111-1111-1111-111111111111",
          "columnID": "33333333-3333-3333-3333-333333333333",
          "title": "Fix login timeout",
          "notes": "See issue",
          "priority": 2,
          "labels": ["bug"],
          "sortOrder": 0,
          "createdAt": 790000000,
          "updatedAt": 790000000,
          "dirty": false,
          "pendingArchive": false,
          "masterHandsOff": true,
          "agent": {
            "threadID": "mcp:9a7c2b1e-1234",
            "link": "https://app.t3.codes/threads/9a7c2b1e-1234",
            "status": "running",
            "pendingRequestCount": 0,
            "branch": "clawban/eng-412-fix-timeout",
            "worktreePath": "/Users/sid/vitalize/web-app/.t3/worktrees/eng-412",
            "pullRequests": [
              { "number": 26510, "url": "https://github.com/vitalizecare/web-app/pull/26510", "state": "open" }
            ],
            "startedAt": 790000000
          }
        }
      ]
    }
    """

    private func collectKeys(_ obj: Any, into keys: inout Set<String>) {
        if let dict = obj as? [String: Any] {
            for (k, v) in dict {
                keys.insert(k)
                collectKeys(v, into: &keys)
            }
        } else if let arr = obj as? [Any] {
            for item in arr { collectKeys(item, into: &keys) }
        }
    }

    func testLegacyV01147StoreDecodesAsT3AndReencodesWithZeroRexKeys() throws {
        let data = Data(Self.legacyStoreJSON.utf8)
        let decoded = try JSONDecoder().decode(AppData.self, from: data)

        XCTAssertEqual(decoded.boards.count, 1)
        let board = try XCTUnwrap(decoded.boards.first)
        XCTAssertEqual(board.effectiveRuntime, .t3)
        XCTAssertTrue(board.hasAgentWorkspace)
        XCTAssertNil(board.rex)
        XCTAssertEqual(board.mate?.effectiveRuntime, .t3)
        XCTAssertEqual(board.minion?.effectiveRuntime, .t3)
        XCTAssertEqual(board.mateInstructions, "Keep cards concise.")

        XCTAssertEqual(decoded.cards.count, 1)
        let card = try XCTUnwrap(decoded.cards.first)
        XCTAssertEqual(card.effectiveRuntime, .t3)
        XCTAssertEqual(card.agent?.effectiveRuntime, .t3)
        XCTAssertNil(card.rex)
        XCTAssertNil(card.allowSlashPassthrough)
        XCTAssertTrue(card.isHandsOff)
        XCTAssertEqual(AppStore.effectiveWorkspaceRoot(card, board), "/Users/sid/vitalize/web-app")

        let reencoded = try JSONEncoder().encode(decoded)
        let jsonObj = try JSONSerialization.jsonObject(with: reencoded)
        var allKeys = Set<String>()
        collectKeys(jsonObj, into: &allKeys)

        XCTAssertFalse(allKeys.contains("rex"), "Re-encoded T3 store must emit zero 'rex' keys")
        XCTAssertFalse(allKeys.contains("runtime"), "Re-encoded T3 store must emit zero 'runtime' keys")
        XCTAssertFalse(allKeys.contains("allowSlashPassthrough"), "Re-encoded T3 store must emit zero 'allowSlashPassthrough' keys")
        XCTAssertTrue(allKeys.contains("master"), "Legacy 'master' key must remain intact")
        XCTAssertTrue(allKeys.contains("notifyMaster"), "Legacy 'notifyMaster' key must remain intact")
        XCTAssertTrue(allKeys.contains("masterInstructions"), "Legacy 'masterInstructions' key must remain intact")
        XCTAssertTrue(allKeys.contains("masterHandsOff"), "Legacy 'masterHandsOff' key must remain intact")
    }

    func testRexAdditiveFieldsRoundTripAndScopeIsolation() throws {
        var board = Board(name: "Rex Work", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(
            repoPath: "/Users/joi/tools/clawban",
            repoTitle: "clawban",
            baseBranch: "main",
            autoMoveCards: true,
            useClove: true,
            sessionName: "clawban-rex-work",
            models: BoardRexModels(
                mate: RexCLIChoice(cli: .claude, model: "claude-opus-4-6"),
                minion: RexCLIChoice(cli: .codex, model: "gpt-5.4"),
                agent: RexCLIChoice(cli: .agy, model: nil)
            )
        )
        board.mate = MateLink(
            threadID: "rex:block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            runtime: .rex,
            rex: RexAgentRef(
                agentID: "cb_7f3a9c2e1b4d8065e4a1f9c02d8b7e34",
                sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
                blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
                cli: .claude,
                model: "claude-opus-4-6",
                worktreeKind: .none
            )
        )
        let colID = try XCTUnwrap(board.column(for: .inProgress)?.id)
        var card = Card(boardID: board.id, columnID: colID, title: "Add Rex runtime")
        card.allowSlashPassthrough = true
        card.agent = CardAgent(
            threadID: "rex:block:01a2726e-b61e-7f43-9f7e-50d7a73c0b99",
            status: .running,
            branch: "clawban/rex",
            worktreePath: "/Users/joi/tools/clawban.clove/rex",
            runtime: .rex,
            rex: RexAgentRef(
                agentID: "cb_11112222333344445555666677778888",
                sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ac",
                blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b99",
                cli: .codex,
                model: "gpt-5.4",
                worktreeKind: .clove,
                paneCount: 2
            )
        )

        let data = AppData(boards: [board], cards: [card])
        let encoded = try JSONEncoder().encode(data)
        let decoded = try JSONDecoder().decode(AppData.self, from: encoded)

        let rb = try XCTUnwrap(decoded.boards.first)
        let rc = try XCTUnwrap(decoded.cards.first)
        XCTAssertEqual(rb.effectiveRuntime, .rex)
        XCTAssertTrue(rb.hasAgentWorkspace)
        XCTAssertEqual(rb.rex?.models?.minion?.cli, .codex)
        XCTAssertEqual(rc.effectiveRuntime, .rex)
        XCTAssertEqual(rc.allowSlashPassthrough, true)
        XCTAssertEqual(rc.agent?.rex?.paneCount, 2)
        XCTAssertEqual(AppStore.effectiveWorkspaceRoot(rc, rb), "/Users/joi/tools/clawban")

        // T3Import.claims must ignore Rex agents and Rex mates/minions.
        XCTAssertTrue(T3Import.claims(decoded).isEmpty)

        // Moving a Rex card to a different board preserves its original Rex workspace.
        let otherBoard = Board(name: "Other", columns: Board.projectColumns())
        let moved = try AppStore.moved(rc, from: rb, to: otherBoard, cards: [rc])
        XCTAssertEqual(moved.rex?.repoPath, "/Users/joi/tools/clawban")

        // BoardSummary recognizes card.rex as having an agent workspace.
        var cardOnlyRex = Card(boardID: otherBoard.id, columnID: try XCTUnwrap(otherBoard.column(for: .todo)?.id), title: "Solo")
        cardOnlyRex.rex = board.rex
        let summary = BoardSummary.Values(board: otherBoard, cards: [cardOnlyRex])
        XCTAssertTrue(summary.hasAgentOrT3)
    }

    func testInteractiveRuntimeDefaultsToT3WhenRexDisabled() {
        let suiteName = "clawban-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let unlinked = Board(name: "Chores", columns: Board.personalColumns())
        XCTAssertFalse(RuntimeRegistry.rexEnabled(defaults: defaults, t3Installed: true))
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: unlinked, defaults: defaults, t3Installed: true), .t3)

        defaults.set(true, forKey: RuntimeRegistry.rexEnabledKey)
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: unlinked, defaults: defaults, t3Installed: true), .rex)

        var t3Board = Board(name: "T3", columns: Board.personalColumns())
        t3Board.t3 = T3Link(projectID: "p1", projectTitle: "p", workspaceRoot: "/tmp")
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: t3Board, defaults: defaults, t3Installed: true), .t3)

        var rexBoard = Board(name: "Rex", columns: Board.personalColumns())
        rexBoard.rex = RexWorkspaceLink(repoPath: "/tmp", repoTitle: "tmp")
        defaults.set(false, forKey: RuntimeRegistry.rexEnabledKey)
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: rexBoard, defaults: defaults, t3Installed: true), .rex)
    }
}
