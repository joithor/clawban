import XCTest
@testable import Clawban

@MainActor
final class T3NonRegressionHarnessTests: XCTestCase {
    private final class SpawnCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var invocations: [String] = []
        func record(_ label: String) { lock.withLock { invocations.append(label) } }
        var all: [String] { lock.withLock { invocations } }
    }

    func testZeroRexCloveGHSpawnsAcrossThreeT3PollCycles() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("t3-zero-spawn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "T3 Core", columns: Board.projectColumns())
        board.t3 = T3Link(projectID: "proj-t3", projectTitle: "core", workspaceRoot: tmp.path, baseBranch: "main")
        board = store.addBoard(board)

        let inProgressCol = try XCTUnwrap(board.column(for: .inProgress))
        var card = try XCTUnwrap(store.addCard(title: "T3 work", boardID: board.id, columnID: inProgressCol.id))
        card.agent = CardAgent(threadID: "t3-thread-1", link: "t3://thread/t3-thread-1", status: .running, branch: "feat/t3")
        store.updateCard(card)

        let counter = SpawnCounter()
        let rexClient = RexClient(
            runner: { exe, args, _, _, _, _ in
                counter.record("rex:\(exe) \(args.joined(separator: " "))")
                return ProcessOutput(status: 0, stdout: "{}", stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        let rexRuntime = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("tokens")),
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: tmp.appendingPathComponent("prompts"),
            worktreeCreator: { _, _, _, _, _ in
                counter.record("clove:create")
                return WorktreeManager.CreatedWorktree(path: tmp.path, branch: "b", kind: .clove)
            },
            worktreeRemover: { _, _, _, _, _ in
                counter.record("clove:remove")
            },
            worktreeDirtyChecker: { _ in
                counter.record("git:dirty")
                return false
            }
        )
        // Rex disabled (`rexEnabledChecker: { false }`) — D1 contract.
        let runtimes = RuntimeRegistry(runtimes: [T3Runtime(), rexRuntime], rexEnabledChecker: { false })
        let monitor = AgentMonitor(store: store, runtimes: runtimes)
        monitor.showThread = { id in
            T3ThreadSnapshot(threadID: id, link: "t3://thread/\(id)", status: .running,
                             pendingRequestCount: 0, branch: "feat/t3", worktreePath: nil,
                             pullRequests: [])
        }
        monitor.waitingRequests = { _ in nil }
        monitor.backgroundWork = { _ in nil }
        monitor.visits = { [:] }
        monitor.unsettledThreads = { [] }
        monitor.failureDetail = { _ in nil }

        for _ in 0..<3 {
            await monitor.pollOnce()
        }

        XCTAssertTrue(counter.all.isEmpty, "Zero rex/clove/git-worktree spawns allowed when rexEnabled == false, got: \(counter.all)")
        XCTAssertEqual(store.card(card.id)?.agent?.status, .running)
        XCTAssertNil(monitor.rexReachable)
    }

    func testV01147StoreUpgradeDowngradeAndT3ByteCompatibility() throws {
        // Strict v0.1.147 legacy decoder with zero Rex/runtime properties.
        struct LegacyStore: Decodable {
            struct LegacyBoard: Decodable {
                var id: UUID
                var name: String
                var t3: T3Link?
            }
            struct LegacyCard: Decodable {
                var id: UUID
                var boardID: UUID
                var title: String
                var t3: T3Link?
            }
            var boards: [LegacyBoard]
            var cards: [LegacyCard]
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("v01147-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let boardID = UUID()
        let colID = UUID()
        let cardID = UUID()
        let v01147JSON = """
        {
          "version": 1,
          "boards": [{
            "id": "\(boardID.uuidString)",
            "name": "Legacy T3",
            "symbol": "checklist",
            "columns": [{"id": "\(colID.uuidString)", "name": "Todo", "role": "todo", "colorHex": "#8E8E93", "hidden": false}],
            "t3": {"projectID": "p1", "projectTitle": "legacy", "workspaceRoot": "/tmp/legacy", "baseBranch": "main", "autoMoveCards": true},
            "createdAt": "2026-01-01T00:00:00Z",
            "sortOrder": 0
          }],
          "cards": [{
            "id": "\(cardID.uuidString)",
            "boardID": "\(boardID.uuidString)",
            "columnID": "\(colID.uuidString)",
            "title": "Existing T3 card",
            "notes": "Keep clean",
            "priority": 0,
            "labels": [],
            "sortOrder": 0,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z",
            "dirty": false,
            "pendingArchive": false,
            "agent": {"threadID": "t3-old-1", "link": "t3://thread/t3-old-1", "status": "completed", "pendingRequestCount": 0, "pullRequests": [], "startedAt": "2026-01-01T00:00:00Z"}
          }]
        }
        """
        try Data(v01147JSON.utf8).write(to: tmp)

        let store = AppStore(fileURL: tmp)
        XCTAssertEqual(store.data.boards.count, 1)
        XCTAssertEqual(store.data.cards.count, 1)
        XCTAssertEqual(store.card(cardID)?.agent?.effectiveRuntime, .t3)

        // Perform T3-only edits and persist immediately.
        var edited = try XCTUnwrap(store.card(cardID))
        edited.title = "Updated T3 card"
        store.updateCard(edited)
        store.saveNow()

        let savedData = try Data(contentsOf: tmp)
        let savedText = String(decoding: savedData, as: UTF8.self)
        XCTAssertFalse(savedText.contains("\"rex\""), "T3-only store.json must emit zero `rex` keys")
        XCTAssertFalse(savedText.contains("\"runtime\""), "T3-only store.json must emit zero `runtime` keys")

        // Verify strict v0.1.147 legacy decoder reads it back cleanly.
        let downgraded = try JSONDecoder().decode(LegacyStore.self, from: savedData)
        XCTAssertEqual(downgraded.boards.first?.name, "Legacy T3")
        XCTAssertEqual(downgraded.cards.first?.title, "Updated T3 card")

        // Adding a Rex board keeps the T3 board & card JSON objects completely free of Rex keys.
        var rexBoard = Board(name: "Rex New", columns: Board.personalColumns())
        rexBoard.rex = RexWorkspaceLink(repoPath: "/tmp/rex", repoTitle: "rex")
        _ = store.addBoard(rexBoard)
        store.saveNow()

        let mixedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: tmp)) as? [String: Any])
        let boardsJSON = try XCTUnwrap(mixedObj["boards"] as? [[String: Any]])
        let t3BoardJSON = try XCTUnwrap(boardsJSON.first { ($0["name"] as? String) == "Legacy T3" })
        XCTAssertNil(t3BoardJSON["rex"], "T3 board must remain free of Rex keys even on mixed installs")
    }

    func testDemoRexFixtureLoadsEveryExpectedStateCleanly() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("demo-rex-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = AppStore(fileURL: tmp)
        DemoData.loadRex(into: store)

        let rexBoard = store.data.boards.first { $0.rex != nil }
        XCTAssertNotNil(rexBoard)
        XCTAssertEqual(rexBoard?.mate?.effectiveRuntime, .rex)
        XCTAssertEqual(rexBoard?.minion?.effectiveRuntime, .rex)
        XCTAssertFalse(rexBoard?.openInbox.isEmpty ?? true)

        let cards = store.cards(in: rexBoard!.id)
        let statuses = Set(cards.compactMap { $0.agent?.status })
        XCTAssertTrue(statuses.contains(.running))
        XCTAssertTrue(statuses.contains(.waiting))
        XCTAssertTrue(statuses.contains(.completed))
        XCTAssertTrue(statuses.contains(.missing))
        XCTAssertTrue(statuses.contains(.failed))
        XCTAssertTrue(cards.contains { ($0.agent?.rex?.paneCount ?? 1) > 1 })
        XCTAssertTrue(cards.contains { $0.agent?.hasOpenPR == true })
        XCTAssertTrue(cards.contains { $0.agent?.hasMergedPR == true && $0.agent?.isSettled == true })
    }
}
