import XCTest
@testable import Clawban

@MainActor
final class OnboardingAndImportRexTests: XCTestCase {
    func testZeroBoardImportAutoCreatesRexSessionsBoardAndDeduplicates() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rex-imp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = AppStore(fileURL: tmp)
        // Clear seeded Chores board to simulate 0-board install.
        for b in store.data.boards { store.deleteBoard(b.id) }
        XCTAssertTrue(store.data.boards.isEmpty)

        let card = try store.importRexSession(
            sessionID: "session:a1b2",
            windowID: "window:c3d4",
            blockID: "block:e5f6",
            title: "Fix auth",
            repoPath: "/tmp/my-app",
            cli: .claude,
            boardID: nil
        )

        XCTAssertEqual(store.data.boards.count, 1)
        XCTAssertEqual(store.data.boards.first?.name, "Rex Sessions")
        XCTAssertTrue(card.isHandsOff)
        XCTAssertEqual(card.agent?.effectiveRuntime, .rex)
        XCTAssertEqual(card.agent?.rex?.sessionID, "session:a1b2")
        XCTAssertEqual(card.agent?.rex?.blockID, "block:e5f6")

        // Deduplication helper reports "Rex Sessions" and second import throws.
        XCTAssertEqual(
            RexImportLogic.existingBoardName(sessionID: "session:a1b2", blockID: "block:e5f6", in: store.data),
            "Rex Sessions"
        )
        XCTAssertThrowsError(try store.importRexSession(
            sessionID: "session:a1b2",
            windowID: "window:c3d4",
            blockID: "block:e5f6",
            title: "Duplicate",
            repoPath: "/tmp/my-app",
            cli: .claude,
            boardID: nil
        ))

        // Invalid Rex IDs and relative paths are rejected; empty repoPath normalizes to nil worktreePath.
        XCTAssertThrowsError(try store.importRexSession(
            sessionID: "--bad-flag", windowID: "window:1111", blockID: "block:2222",
            title: "Bad", repoPath: nil
        ))
        XCTAssertThrowsError(try store.importRexSession(
            sessionID: "session:1111", windowID: "window:2222", blockID: "block:3333",
            title: "Bad Path", repoPath: "relative/path"
        ))
        let emptyPathCard = try store.importRexSession(
            sessionID: "session:1111", windowID: "window:2222", blockID: "block:3333",
            title: "No CWD", repoPath: "   "
        )
        XCTAssertNil(emptyPathCard.agent?.worktreePath)
    }

    func testFooterStatusesAndOnboardingGatingPreserveT3Invariance() {
        // 1. T3 installed + Rex off: zero Rex offer, zero Rex status row (D1).
        XCTAssertFalse(IntegrationsFooter.showsRexDetectedOffer(t3Installed: true, rexEnabled: false, rexInstalled: true))
        let t3Only = IntegrationsFooter.buildStatuses(
            t3Installed: true, t3Reachable: true, t3Control: .connected,
            rexEnabled: false, rexInstalled: true, rexReachable: nil,
            linearConfigured: false, linearNeeded: false, linearSyncing: false, linearError: nil, linearSyncedAt: nil,
            grafana: .off
        )
        XCTAssertEqual(t3Only.map(\.kind), [.t3, .linear, .grafana])

        // 2. T3 absent + Rex off + Rex installed: clickable Rex detected offer + seeded Chores banner.
        XCTAssertTrue(IntegrationsFooter.showsRexDetectedOffer(t3Installed: false, rexEnabled: false, rexInstalled: true))
        let chores = Board(name: "Chores", columns: Board.personalColumns())
        XCTAssertTrue(ContentView.showsSeededRexBanner(board: chores, t3Installed: false, rexEnabled: false, dismissed: false, rexInstalled: true))
        XCTAssertFalse(ContentView.showsSeededRexBanner(board: chores, t3Installed: true, rexEnabled: false, dismissed: false, rexInstalled: true))
        XCTAssertFalse(ContentView.showsSeededRexBanner(board: chores, t3Installed: false, rexEnabled: false, dismissed: true, rexInstalled: true))

        // 3. T3 absent + Rex enabled: Rex status row replaces missing T3 row.
        let rexOnly = IntegrationsFooter.buildStatuses(
            t3Installed: false, t3Reachable: nil, t3Control: nil,
            rexEnabled: true, rexInstalled: true, rexReachable: true,
            linearConfigured: false, linearNeeded: false, linearSyncing: false, linearError: nil, linearSyncedAt: nil,
            grafana: .off
        )
        XCTAssertEqual(rexOnly.map(\.kind), [.rex, .linear, .grafana])
        XCTAssertEqual(rexOnly.first?.level, .ok)
    }

    func testRexImportFilterAndInteractiveRuntimeConsistency() {
        let candidates = [
            RexImportLogic.PaneCandidate(sessionID: "session:1", sessionLabel: "clawban-api", windowID: "window:1",
                                         windowLabel: "fix-login", blockID: "block:1", blockLabel: nil,
                                         creatorName: "claude", inferredCLI: .claude, cwd: "/Users/joi/api"),
            RexImportLogic.PaneCandidate(sessionID: "session:2", sessionLabel: "clawban-web", windowID: "window:2",
                                         windowLabel: "lint", blockID: "block:2", blockLabel: "codex-lint",
                                         creatorName: "codex", inferredCLI: .codex, cwd: "/Users/joi/web"),
        ]
        XCTAssertEqual(RexImportLogic.filter(candidates, query: "codex").map(\.blockID), ["block:2"])
        XCTAssertEqual(RexImportLogic.filter(candidates, query: "/api").map(\.blockID), ["block:1"])
        XCTAssertEqual(RexImportLogic.inferCLI(creatorName: "agy-cli", blockLabel: nil, windowLabel: nil), .agy)

        let defaults = UserDefaults(suiteName: "rex-interactive-\(UUID().uuidString)")!
        defaults.set(true, forKey: RuntimeRegistry.rexEnabledKey)
        let unlinked = Board(name: "Personal", columns: Board.personalColumns())
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: unlinked, defaults: defaults), .rex)
        defaults.set(false, forKey: RuntimeRegistry.rexEnabledKey)
        XCTAssertEqual(RuntimeRegistry.interactiveRuntime(for: unlinked, defaults: defaults), .t3)
    }
}
