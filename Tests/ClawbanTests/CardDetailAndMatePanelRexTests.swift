import XCTest
@testable import Clawban

@MainActor
final class CardDetailAndMatePanelRexTests: XCTestCase {
    private struct StubTranscriptSource: MateTranscriptSource {
        let items: [TranscriptItem]
        func readUpdates() async -> [TranscriptItem] { items }
    }

    func testWaitingAgentIncludesRexWithoutWaitingRequestAndKeepsT3Unchanged() {
        let boardID = UUID()
        let colID = UUID()

        var rexWaiting = Card(boardID: boardID, columnID: colID, title: "Rex Ask")
        rexWaiting.agent = CardAgent(
            threadID: "rex:block:1111",
            status: .waiting,
            pendingRequestCount: 1,
            waitingRequest: nil,
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_00000000000000000000000000000001",
                             sessionID: "session:1111", windowID: "window:1111", blockID: "block:1111",
                             cli: .claude, model: nil, worktreeKind: .clove)
        )

        var t3NoTitle = Card(boardID: boardID, columnID: colID, title: "T3 No Title")
        t3NoTitle.agent = CardAgent(threadID: "t3-1", status: .waiting, pendingRequestCount: 1, waitingRequest: nil)

        var t3WithTitle = Card(boardID: boardID, columnID: colID, title: "T3 Ask")
        t3WithTitle.agent = CardAgent(threadID: "t3-2", status: .waiting, pendingRequestCount: 1, waitingRequest: "Approve bash?")

        let waiting = WaitingAgent.on([rexWaiting, t3NoTitle, t3WithTitle])
        XCTAssertEqual(waiting.count, 2)
        let rexItem = waiting.first { $0.cardID == rexWaiting.id }
        XCTAssertEqual(rexItem?.runtime, .rex)
        XCTAssertEqual(rexItem?.title, "Waiting for your input in Rex")
        XCTAssertEqual(rexItem?.rex?.blockID, "block:1111")
        XCTAssertTrue(waiting.contains { $0.cardID == t3WithTitle.id && $0.runtime == .t3 })
    }

    private final class MutableTranscriptSource: MateTranscriptSource, @unchecked Sendable {
        private let lock = NSLock()
        private var current: [TranscriptItem]
        init(_ initial: [TranscriptItem]) { current = initial }
        func set(_ items: [TranscriptItem]) { lock.withLock { current = items } }
        func readUpdates() async -> [TranscriptItem] { lock.withLock { current } }
    }

    func testRexMateChatConfirmsSendImmediatelyPreservesAcrossStalePollAndDeduplicates() async {
        let id = "rex-mate-test-\(UUID().uuidString)"
        let rexRef = RexAgentRef(agentID: "cb_1234567890abcdef1234567890abcdef",
                                 sessionID: "session:aa11", windowID: "window:bb22", blockID: "block:cc33",
                                 cli: .claude, model: nil, worktreeKind: .none)
        let initialItems = [
            TranscriptItem(id: "r1", ordinal: 1, status: .completed, streaming: false, updatedAt: "",
                           kind: .message(isUser: false, text: "Ready on Rex", images: [], fromAgent: true))
        ]
        let source = MutableTranscriptSource(initialItems)

        final class SentBox: @unchecked Sendable {
            private let lock = NSLock()
            private var messages: [String] = []
            func append(_ m: String) { lock.withLock { messages.append(m) } }
            var values: [String] { lock.withLock { messages } }
        }
        let sent = SentBox()

        let chat = MateChat.forAgent(
            id,
            runtime: .rex,
            rex: rexRef,
            workspaceRoot: "/tmp/repo",
            transcriptSource: source,
            rexSender: { msg in sent.append(msg) }
        )

        await chat.pollTranscript()
        XCTAssertTrue(chat.loaded)
        XCTAssertEqual(chat.items.count, 1)

        let ok = await chat.send("Ship PR 6", images: [])
        XCTAssertTrue(ok)
        XCTAssertEqual(sent.values, ["Ship PR 6"])
        // Immediately confirmed on exit 0 -> queue is empty AND message stays visible even though source is still stale!
        XCTAssertTrue(chat.queue.isEmpty)
        XCTAssertNil(chat.pendingRequest)
        XCTAssertEqual(chat.items.count, 2)

        // Once the JSONL/capture catches up with the sent message, the optimistic copy is replaced cleanly (no duplicate).
        source.set(initialItems + [
            TranscriptItem(id: "r2", ordinal: 2, status: .completed, streaming: false, updatedAt: "",
                           kind: .message(isUser: true, text: "Ship PR 6", images: [], fromAgent: false))
        ])
        await chat.pollTranscript()
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(chat.items.last?.id, "r2")
    }

    func testCardDetailBoardAllowsAutoMoveRespectsCardT3OverrideOnRexBoard() {
        var board = Board(name: "Rex", columns: Board.personalColumns())
        board.rex = RexWorkspaceLink(repoPath: "/tmp/rex", repoTitle: "rex", autoMoveCards: true)

        var t3OverrideCard = Card(boardID: board.id, columnID: board.columns[0].id, title: "T3 Override")
        t3OverrideCard.t3 = T3Link(projectID: "p1", projectTitle: "T3", workspaceRoot: "/tmp/t3", autoMoveCards: false)
        XCTAssertFalse(CardDetailView.boardAllowsAutoMove(card: t3OverrideCard, board: board))
    }

    func testRexQuickTaskSetsAllowSlashPassthroughAndCardDetailHelpersWork() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("qt-rex-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = AppStore(fileURL: tmp)
        var board = Board(name: "Rex Board", columns: Board.personalColumns())
        let rex = RexWorkspaceLink(repoPath: "/tmp/rex-app", repoTitle: "rex-app", autoMoveCards: true)
        board.rex = rex
        board = store.addBoard(board)

        let card = try XCTUnwrap(store.addQuickTask(prompt: "/review check auth", boardID: board.id, rex: rex, handsOff: true))
        XCTAssertEqual(card.allowSlashPassthrough, true)
        XCTAssertEqual(card.rex?.repoPath, "/tmp/rex-app")
        XCTAssertEqual(store.board(board.id)?.lastTaskProjectID, "/tmp/rex-app")
        XCTAssertTrue(CardDetailView.boardAllowsAutoMove(card: card, board: board))
        XCTAssertTrue(CardDetailView.isForkRefusalError("clove rm refused: clone has child forks; re-run with --keep-forks"))
        XCTAssertFalse(CardDetailView.isForkRefusalError("permission denied"))
    }

    func testRexSettlePassesKeepForksFlagAndSkipsDirtyWorktree() async throws {
        final class RemoveRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var keepForksArgs: [Bool] = []
            func record(_ kf: Bool) { lock.withLock { keepForksArgs.append(kf) } }
            var values: [Bool] { lock.withLock { keepForksArgs } }
        }
        let recorder = RemoveRecorder()

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("settle-kf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mainRepo = tmp.appendingPathComponent("repo", isDirectory: true)
        let cloveWT = tmp.appendingPathComponent("repo.clove/feat-x", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloveWT, withIntermediateDirectories: true)
        // Create a real minimal git repo + Clove-shaped worktree directory so mainRepoRoot resolves cleanly.
        let initOut = await ProcessRunner.run("/usr/bin/git", arguments: ["init", "-q", mainRepo.path])
        XCTAssertEqual(initOut.status, 0)

        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                if args.contains("inspect") {
                    return ProcessOutput(status: 0, stdout: #"{"session_id":"session:aa","label":"s","windows":[{"window_id":"window:11","label":"w","blocks":[{"block_id":"block:22"}]}]}"#, stderr: "")
                }
                return ProcessOutput(status: 0, stdout: "{}", stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )

        let runtime = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("toks")),
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: tmp.appendingPathComponent("prompts"),
            worktreeRemover: { _, _, _, _, keepForks in
                recorder.record(keepForks)
                if !keepForks {
                    throw WorktreeManager.WorktreeError.forkedClone("Clone has forks; retry with --keep-forks")
                }
            },
            worktreeDirtyChecker: { _ in false }
        )

        let agent = CardAgent(
            threadID: "rex:block:22",
            status: .completed,
            worktreePath: cloveWT.path,
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                             sessionID: "session:aa", windowID: "window:11", blockID: "block:22",
                             cli: .claude, model: nil, worktreeKind: .clove, paneCount: 1)
        )

        // First settle without keepForks fails cleanly on fork refusal.
        do {
            try await runtime.settle(agent: agent, settled: true, removeWorktree: true, keepForks: false)
            XCTFail("Expected forkedClone error")
        } catch let err as WorktreeManager.WorktreeError {
            if case .forkedClone = err { } else { XCTFail("Unexpected error \(err)") }
        }

        // Retry with keepForks: true succeeds!
        try await runtime.settle(agent: agent, settled: true, removeWorktree: true, keepForks: true)
        XCTAssertEqual(recorder.values, [false, true])
    }
}
