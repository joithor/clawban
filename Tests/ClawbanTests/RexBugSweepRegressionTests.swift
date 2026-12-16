import XCTest
@testable import Clawban

@MainActor
final class RexBugSweepRegressionTests: XCTestCase {
    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var value: Bool {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private final class StringBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = ""
        var value: String {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    /// Ph9 High #1: `lastError` clears automatically when `rexReachable` recovers from false -> true.
    func testLastErrorClearsWhenRexDaemonRecovers() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ph9-recover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "Recover", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(repoPath: tmp.path, repoTitle: "recover", sessionName: "clawban-recover")
        board = store.addBoard(board)
        let col = try XCTUnwrap(board.column(for: .inProgress))
        var card = try XCTUnwrap(store.addCard(title: "Work", boardID: board.id, columnID: col.id))
        let agentID = "cb_0123456789abcdef0123456789abcdef"
        card.agent = CardAgent(
            threadID: "rex:\(agentID)",
            status: .running,
            runtime: .rex,
            rex: RexAgentRef(agentID: agentID, sessionID: "session:0001", windowID: "window:0001", blockID: "block:0001", cli: .claude, worktreeKind: .none, paneCount: 1)
        )
        store.updateCard(card)

        let online = FlagBox()
        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                guard online.value else {
                    return ProcessOutput(status: 1, stdout: "", stderr: "connection refused: rex daemon not running")
                }
                if args.contains("inspect") {
                    return ProcessOutput(status: 0, stdout: #"{"session_id":"session:0001","label":"clawban-recover","windows":[{"window_id":"window:0001","label":"w","blocks":[{"block_id":"block:0001"}]}]}"#, stderr: "")
                }
                return ProcessOutput(status: 0, stdout: #"{"last_exit":null}"#, stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        let rexRT = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("tokens")),
            telemetry: RexTelemetry(stateDirectory: tmp.appendingPathComponent("state")),
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: tmp.appendingPathComponent("prompts")
        )
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), rexRT], rexEnabledChecker: { true }))
        var clock = Date()
        monitor.now = { clock }
        monitor.isAppActive = { true }

        // Poll 1: daemon offline -> rexReachable == false, lastError populated.
        await monitor.pollOnce()
        XCTAssertEqual(monitor.rexReachable, false)
        XCTAssertNotNil(monitor.lastError)

        // Poll 2: daemon comes back -> rexReachable == true, lastError cleared!
        online.value = true
        clock.addTimeInterval(10)
        await monitor.pollOnce()
        XCTAssertEqual(monitor.rexReachable, true)
        XCTAssertNil(monitor.lastError)
    }

    /// Ph9 High #2: Second & subsequent Rex `PermissionRequest` notifications with `lastMessage == nil` are NOT dropped.
    func testSecondRexPermissionRequestNotificationIsNotDropped() {
        var state = MateNotifications()
        let cardID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let rex = RexAgentRef(agentID: "cb_11111111111111111111111111111111", sessionID: "session:0001", windowID: "window:0001", blockID: "block:0001", cli: .claude, worktreeKind: .none)

        let running1 = CardAgent(threadID: "rex:1", status: .running, updatedAt: t0, runtime: .rex, rex: rex)
        state.setBaseline(cardID: cardID, agent: running1)

        let wait1 = CardAgent(threadID: "rex:1", status: .waiting, waitingRequest: "Approve Bash in Rex", lastMessage: nil, updatedAt: t0.addingTimeInterval(5), runtime: .rex, rex: rex)
        let ev1 = state.observe(cardID: cardID, agent: wait1)
        XCTAssertEqual(ev1.count, 1)

        let running2 = CardAgent(threadID: "rex:1", status: .running, updatedAt: t0.addingTimeInterval(10), runtime: .rex, rex: rex)
        _ = state.observe(cardID: cardID, agent: running2)

        let wait2 = CardAgent(threadID: "rex:1", status: .waiting, waitingRequest: "Approve Bash in Rex", lastMessage: nil, updatedAt: t0.addingTimeInterval(20), runtime: .rex, rex: rex)
        let ev2 = state.observe(cardID: cardID, agent: wait2)
        XCTAssertEqual(ev2.count, 1, "Second PermissionRequest with nil lastMessage must fire")
    }

    /// Ph9 High #3: Rex mate started when minion exists receives the `.mateWithMinion` prompt (`clawban_tell_minion`).
    func testRexMateStartWithMinionUsesMateWithMinionPrompt() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ph9-mate-minion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let promptsDir = tmp.appendingPathComponent("prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: promptsDir, withIntermediateDirectories: true)

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "Coord", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(repoPath: tmp.path, repoTitle: "coord", sessionName: "clawban-coord")
        board.minion = MateLink(
            threadID: "rex:minion",
            startedAt: .now,
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_22222222222222222222222222222222", sessionID: "session:0001", windowID: "window:0001", blockID: "block:0001", cli: .claude, worktreeKind: .none)
        )
        board = store.addBoard(board)

        let capturedArgs = StringBox()
        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                if args.contains("ls") {
                    return ProcessOutput(status: 0, stdout: #"{"sessions":[{"session_id":"session:0001","label":"clawban-coord"}]}"#, stderr: "")
                }
                capturedArgs.value = args.joined(separator: " ")
                return ProcessOutput(status: 0, stdout: #"{"session_id":"session:0001","window_id":"window:0002","block_id":"block:0002"}"#, stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        let rexRT = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("tokens")),
            telemetry: RexTelemetry(stateDirectory: tmp.appendingPathComponent("state")),
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: promptsDir,
            cliBinaryResolver: { _ in "/usr/local/bin/claude" }
        )

        let mate = try await MateSession.start(boardID: board.id, store: store, rexRuntime: rexRT)
        let mateAgentID = try XCTUnwrap(mate.rex?.agentID)
        let promptFile = promptsDir.appendingPathComponent("\(mateAgentID).prompt.txt")
        let promptText = (try? String(contentsOf: promptFile, encoding: .utf8)) ?? capturedArgs.value
        XCTAssertTrue(promptText.contains("clawban_tell_minion"), "Rex mate on board with minion must receive mateWithMinion prompt")
    }

    /// Ph9 High #4: `MateChat` deduplicates optimistic Rex sends on single-item capture transcripts (Codex/agy)
    /// and clears `rexRuntime` when Rex is disabled.
    func testMateChatRexCaptureDedupAndDisableTransition() async throws {
        let captureText = StringBox()
        captureText.value = "Codex ready >"

        struct StubSource: MateTranscriptSource {
            let box: StringBox
            func readUpdates() async -> [TranscriptItem] {
                [TranscriptItem(
                    id: "rex-capture-1",
                    ordinal: 1,
                    status: .completed,
                    streaming: false,
                    updatedAt: "",
                    kind: .message(isUser: false, text: box.value, images: [], fromAgent: true)
                )]
            }
        }

        let rex = RexAgentRef(agentID: "cb_33333333333333333333333333333333", sessionID: "session:0001", windowID: "window:0001", blockID: "block:0001", cli: .codex, worktreeKind: .none)
        let chat = MateChat(
            threadID: "rex:codex-dedup",
            runtime: .rex,
            rex: rex,
            workspaceRoot: "/tmp",
            transcriptSource: StubSource(box: captureText),
            rexSender: { _ in }
        )
        await chat.pollTranscript()
        XCTAssertEqual(chat.items.count, 1)

        // Send a message while capture hasn't updated yet -> optimistic send preserved (count == 2).
        let ok = await chat.send("ship the fix", images: [])
        XCTAssertTrue(ok)
        XCTAssertEqual(chat.items.count, 2)

        // Next capture reflects the sent message -> optimistic duplicate dropped (count == 1).
        captureText.value = "Codex ready >\nship the fix\nOn it."
        await chat.pollTranscript()
        XCTAssertEqual(chat.items.count, 1, "Confirmed Rex send must deduplicate once capture updates")

        // Disabling Rex sets error instead of silently no-oping.
        await chat.refresh()
        XCTAssertEqual(chat.error, "Rex runtime is disabled in Settings.")
    }

    /// Ph9 Medium: `send(cardID:message:)` on completed Rex card stays `.running` across stale pre-send Stop hook,
    /// `startRefusal` is runtime-aware, `settle` forwards `approvesCloveSteps`, `BoardCompletion` uses Rex wording,
    /// and `IntegrationStatus.rex` offers `.retryRex` when unreachable.
    func testRexSendNoRegressionRestartPreservesMetadataAndApproveCloveSteps() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ph9-misc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let repoDir = tmp.appendingPathComponent("misc-repo", isDirectory: true)
        let cloveDir = tmp.appendingPathComponent("misc-repo.clove/task", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloveDir, withIntermediateDirectories: true)
        _ = await ProcessRunner.run("/usr/bin/git", arguments: ["init", "-q", repoDir.path])
        _ = await ProcessRunner.run("/usr/bin/git", arguments: ["init", "-q", cloveDir.path])

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "Misc Rex", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(repoPath: repoDir.path, repoTitle: "misc", approveCloveSteps: true, sessionName: "clawban-misc")
        board = store.addBoard(board)
        let col = try XCTUnwrap(board.column(for: .inProgress))
        var card = try XCTUnwrap(store.addCard(title: "Task", boardID: board.id, columnID: col.id))

        let agentID = "cb_44444444444444444444444444444444"
        let oldTime = Date(timeIntervalSince1970: 1_700_000_000)
        // Write stale pre-send Stop hook state file.
        try Data(#"{"agent_id":"\#(agentID)","block_id":"block:0001","provider":"claude","event":"Stop","state":"completed","updated_at_epoch":1700000000}"#.utf8)
            .write(to: stateDir.appendingPathComponent("\(agentID).block_0001.json"))

        card.agent = CardAgent(
            threadID: "rex:\(agentID)",
            status: .completed,
            branch: "clawban/task",
            worktreePath: cloveDir.path,
            pullRequests: [PullRequestRef(number: 99, url: "https://github.com/o/r/pull/99", state: "open")],
            updatedAt: oldTime,
            runtime: .rex,
            rex: RexAgentRef(agentID: agentID, sessionID: "session:0001", windowID: "window:0001", blockID: "block:0001", cli: .claude, worktreeKind: .clove, paneCount: 1)
        )
        store.updateCard(card)

        let passedApprove = FlagBox()
        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                if args.contains("inspect") {
                    return ProcessOutput(status: 0, stdout: #"{"session_id":"session:0001","label":"clawban-misc","windows":[{"window_id":"window:0001","label":"w","blocks":[{"block_id":"block:0001"}]}]}"#, stderr: "")
                }
                if args.contains("process") {
                    return ProcessOutput(status: 0, stdout: #"{"last_exit":null,"foreground":{"name":"claude","argv0":"claude","path":"/usr/local/bin/claude"}}"#, stderr: "")
                }
                return ProcessOutput(status: 0, stdout: "{}", stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        let rexRT = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("tokens")),
            telemetry: RexTelemetry(stateDirectory: stateDir),
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: tmp.appendingPathComponent("prompts"),
            worktreeRemover: { _, _, _, approve, _ in
                passedApprove.value = approve
            },
            worktreeDirtyChecker: { _ in false }
        )
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), rexRT], rexEnabledChecker: { true }))
        var clock = Date(timeIntervalSince1970: 1_700_000_100)
        monitor.now = { clock }
        monitor.isAppActive = { true }

        // Sending on completed Rex card transitions to .running and does NOT regress to stale pre-send .completed.
        await monitor.send(cardID: card.id, message: "Keep going")
        XCTAssertEqual(store.card(card.id)?.agent?.status, .running)
        clock.addTimeInterval(10)
        await monitor.pollOnce()
        XCTAssertEqual(store.card(card.id)?.agent?.status, .running, "Stale pre-send Stop hook must not clobber optimistic running state")

        // Runtime-aware startRefusal mentions Rex, not T3.
        let refusal = monitor.startRefusal(cardID: card.id)
        XCTAssertEqual(refusal, "This card's agent is already running; open it in Rex.")

        // Settle forwards `approvesCloveSteps == true` to worktreeRemover.
        let settleErr = await monitor.setSettled(true, cardID: card.id, removeWorktree: true)
        XCTAssertNil(settleErr)
        XCTAssertTrue(passedApprove.value, "Rex settle must forward RexWorkspaceLink.approvesCloveSteps to worktreeRemover")

        // BoardCompletion plan & message use Rex terminology and omit Rex coordinators from T3 thread count.
        board.mate = MateLink(threadID: "rex:mate", startedAt: .now, runtime: .rex,
                              rex: RexAgentRef(agentID: "cb_55555555555555555555555555555555", sessionID: "session:0001", windowID: "window:0009", blockID: "block:0009", cli: .claude, worktreeKind: .none))
        let plan = BoardCompletion.plan(board: board, cards: [])
        XCTAssertTrue(plan.coordinatorThreads.isEmpty)
        XCTAssertTrue(BoardCompletion.completeMessage(plan, runtime: .rex).contains("No Rex panes to settle."))

        // IntegrationStatus.rex offers Retry when unreachable.
        let offline = IntegrationStatus.rex(installed: true, enabled: true, reachable: false)
        XCTAssertEqual(offline.action, .retryRex)
        XCTAssertEqual(offline.actionTitle, "Retry")
    }
}
