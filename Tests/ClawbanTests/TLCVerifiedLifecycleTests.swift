import XCTest
@testable import Clawban

/// Proves all 8 TLC-verified concurrency & lifecycle invariants from `RexLifecycleR3.tla` plus optional
/// `AgentSnapshot.pullRequests` preservation.
@MainActor
final class TLCVerifiedLifecycleTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-tlc-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private final class MockRexRuntime: AgentRuntime, @unchecked Sendable {
        let kind: AgentRuntimeKind = .rex
        let capabilities: RuntimeCapabilities = [.nativeWorktrees]
        let isInstalled: Bool = true

        private let lock = NSLock()
        private var _snapshotHandler: @Sendable (CardAgent) async throws -> AgentSnapshot
        private var _sendHandler: @Sendable (CardAgent, String, Bool) async throws -> Void = { _, _, _ in }
        private var _settleHandler: @Sendable (CardAgent, Bool, Bool) async throws -> Void = { _, _, _ in }
        private var _concurrentNow = 0
        private var _maxConcurrent = 0
        private var _snapshotCalls = 0
        private var _settleCalls = 0

        init(snapshot: @escaping @Sendable (CardAgent) async throws -> AgentSnapshot) {
            self._snapshotHandler = snapshot
        }

        var maxConcurrentSnapshots: Int { lock.withLock { _maxConcurrent } }
        var snapshotCalls: Int { lock.withLock { _snapshotCalls } }
        var settleCalls: Int { lock.withLock { _settleCalls } }

        func setSnapshotHandler(_ h: @escaping @Sendable (CardAgent) async throws -> AgentSnapshot) {
            lock.withLock { _snapshotHandler = h }
        }

        func setSendHandler(_ h: @escaping @Sendable (CardAgent, String, Bool) async throws -> Void) {
            lock.withLock { _sendHandler = h }
        }

        func start(_ request: AgentStartRequest) async throws -> AgentStartResult {
            AgentStartResult(
                threadID: "rex:block:01a2726e-b61e-7f43-9f7e-50d7a73c0b01",
                link: nil,
                runtime: .rex,
                rex: RexAgentRef(
                    agentID: "cb_00000000000000000000000000000001",
                    sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d01",
                    windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e301",
                    blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b01",
                    cli: request.rexCLI ?? .claude,
                    model: request.rexModel,
                    worktreeKind: request.useWorktree ? .clove : .none,
                    paneCount: 1
                ),
                branch: request.branch,
                worktreePath: "/tmp/worktree"
            )
        }

        func snapshot(for agent: CardAgent) async throws -> AgentSnapshot {
            let handler: @Sendable (CardAgent) async throws -> AgentSnapshot = lock.withLock {
                _snapshotCalls += 1
                _concurrentNow += 1
                if _concurrentNow > _maxConcurrent { _maxConcurrent = _concurrentNow }
                return _snapshotHandler
            }
            defer { lock.withLock { _concurrentNow -= 1 } }
            return try await handler(agent)
        }

        func send(to agent: CardAgent, message: String, automated: Bool) async throws {
            let h = lock.withLock { _sendHandler }
            try await h(agent, message, automated)
        }

        func settle(agent: CardAgent, settled: Bool, removeWorktree: Bool) async throws {
            let h: @Sendable (CardAgent, Bool, Bool) async throws -> Void = lock.withLock {
                _settleCalls += 1
                return _settleHandler
            }
            try await h(agent, settled, removeWorktree)
        }

        func open(agent: CardAgent) async -> String? { nil }
    }

    private func makeRexCard(
        status: AgentStatus = .running,
        settled: Bool? = nil,
        paneCount: Int = 1,
        prs: [PullRequestRef] = [PullRequestRef(number: 99, url: "https://github.com/o/r/pull/99", state: "open")]
    ) throws -> (AppStore, Board, Card, RexAgentRef) {
        let store = AppStore(fileURL: fileURL)
        var b = Board(name: "Rex", columns: Board.projectColumns())
        b.rex = RexWorkspaceLink(repoPath: "/tmp/repo", repoTitle: "repo")
        let board = store.addBoard(b)
        let col = try XCTUnwrap(board.column(for: .inProgress))
        let card = try XCTUnwrap(store.addCard(title: "Rex Card", boardID: board.id, columnID: col.id))
        let ref = RexAgentRef(
            agentID: "cb_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .claude,
            model: "claude-opus-4-6",
            worktreeKind: .clove,
            paneCount: paneCount
        )
        var agent = CardAgent(
            threadID: "rex:\(ref.blockID)",
            status: status,
            branch: "clawban/rex-card",
            worktreePath: "/tmp/repo.clove/rex-card",
            pullRequests: prs,
            settled: settled,
            runtime: .rex,
            rex: ref
        )
        if status == .failed { agent.failure = "exit 1" }
        store.setAgent(agent, for: card.id)
        return (store, board, try XCTUnwrap(store.card(card.id)), ref)
    }

    /// Invariant `NoWipeOnManualClose`: manual close of a live Rex pane preserves `CardAgent` with `.missing`,
    /// while T3 keeps its existing `store.setAgent(nil)` wipe (D1).
    func testManualClosePreservesRexCardAgentAndWipesT3() async throws {
        let (store, board, rexCard, ref) = try makeRexCard(status: .running)
        let mock = MockRexRuntime { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .missing, rex: ref)
        }
        let registry = RuntimeRegistry(runtimes: [T3Runtime(), mock])
        let monitor = AgentMonitor(store: store, runtimes: registry)

        await monitor.refresh(cardID: rexCard.id)
        let updatedRex = try XCTUnwrap(store.card(rexCard.id)?.agent)
        XCTAssertEqual(updatedRex.status, .missing)
        XCTAssertEqual(updatedRex.branch, "clawban/rex-card")
        XCTAssertEqual(updatedRex.worktreePath, "/tmp/repo.clove/rex-card")
        XCTAssertEqual(updatedRex.pullRequests.count, 1)
        XCTAssertEqual(updatedRex.rex, ref)
        XCTAssertEqual(updatedRex.displayState, "PR open")
        var noPRMissing = updatedRex
        noPRMissing.pullRequests = []
        XCTAssertEqual(noPRMissing.displayState, "Pane missing")

        // Contrast with T3: missing still drops `card.agent`.
        let col = try XCTUnwrap(board.column(for: .inProgress))
        let t3Card = try XCTUnwrap(store.addCard(title: "T3 Card", boardID: board.id, columnID: col.id))
        store.setAgent(CardAgent(threadID: "t3-thread-1", status: .running), for: t3Card.id)
        monitor.showThread = { id in T3ThreadSnapshot(threadID: id, status: .missing, pendingRequestCount: 0, pullRequests: []) }
        await monitor.refresh(cardID: t3Card.id)
        XCTAssertNil(store.card(t3Card.id)?.agent)
    }

    /// Invariants `NoCleanExitClobberedToMissing` & `NoFailedExitClobberedToMissing`:
    /// post-exit block auto-close AND stale pre-crash hook files never clobber `.completed` or `.failed`.
    func testStickyTerminalStatesAcrossAutoCloseAndStalePreCrashHooks() async throws {
        let (store, _, card, ref) = try makeRexCard(status: .running)
        let mock = MockRexRuntime { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .missing, rex: ref)
        }
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), mock]))

        // Clean exit -> sticky .completed across auto-close and periodic missing / stale running snapshot.
        monitor.applyRexTerminalEvent(cardID: card.id, blockID: ref.blockID, exitCode: 0)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed)
        XCTAssertNotNil(store.card(card.id)?.agent?.lastFinishedAt)

        monitor.applyRexBlockClosed(cardID: card.id, blockID: ref.blockID)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed, "Post-exit auto-close must keep .completed sticky")

        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed, "Periodic missing check must keep .completed sticky")
        XCTAssertEqual(store.card(card.id)?.agent?.pullRequests.count, 1, "Optional nil pullRequests must not wipe PRs")

        mock.setSnapshotHandler { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .running, rex: ref)
        }
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed, "Stale running hook must not overwrite .completed")

        // Non-zero crash -> sticky .failed with failure preserved across auto-close & stale pre-crash running hook.
        var reset = try XCTUnwrap(store.card(card.id)?.agent)
        reset.status = .running
        store.setAgent(reset, for: card.id)

        monitor.applyRexTerminalEvent(cardID: card.id, blockID: ref.blockID, exitCode: 137, failure: "Killed (SIGKILL)")
        XCTAssertEqual(store.card(card.id)?.agent?.status, .failed)
        XCTAssertEqual(store.card(card.id)?.agent?.failure, "Killed (SIGKILL)")

        monitor.applyRexBlockClosed(cardID: card.id, blockID: ref.blockID)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .failed)
        XCTAssertEqual(store.card(card.id)?.agent?.failure, "Killed (SIGKILL)")

        // Crash-then-poll-before-auto-close where stale hook file still says running or prior-turn completed/idle:
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .failed)
        XCTAssertEqual(store.card(card.id)?.agent?.failure, "Killed (SIGKILL)")

        mock.setSnapshotHandler { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .completed, rex: ref)
        }
        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .failed, "Stale prior-turn .completed must not overwrite .failed")
        XCTAssertEqual(store.card(card.id)?.agent?.failure, "Killed (SIGKILL)")
    }

    /// Invariant `NoRegressSettled`: settled Rex cards are skipped by `ActivationRefresh`, `shouldPoll`, and `refresh`.
    func testSettledRexCardsAreExcludedFromRefreshAndPolling() async throws {
        let (store, _, card, ref) = try makeRexCard(status: .completed, settled: true)
        let mock = MockRexRuntime { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .missing, rex: ref)
        }
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), mock]))

        XCTAssertTrue(ActivationRefresh.agentTargets([card]).isEmpty)
        XCTAssertFalse(monitor.shouldPoll(try XCTUnwrap(card.agent), cardID: card.id, unsettled: [card.agent!.threadID]))

        await monitor.refresh(cardID: card.id)
        XCTAssertEqual(mock.snapshotCalls, 0)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed)
        XCTAssertEqual(store.card(card.id)?.agent?.isSettled, true)
    }

    /// Invariants `SingleFlightMutex`, `NoStaleConcurrentRefreshRollback`, and `NoStaleWaitingAfterSend`:
    /// concurrent refreshes serialize per card, and `send()` bumps `refreshGeneration` so any earlier in-flight
    /// `.waiting` refresh is discarded.
    func testSingleFlightSerializationAndSendGenerationGuard() async throws {
        let (store, _, card, ref) = try makeRexCard(status: .running)
        let gate = AsyncStream<Void>.makeStream()
        let secondGate = AsyncStream<Void>.makeStream()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let counter = Counter()

        let mock = MockRexRuntime { agent in
            let call = counter.next()
            if call == 1 {
                for await _ in gate.stream { break }
                return AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .waiting, rex: ref)
            } else {
                for await _ in secondGate.stream { break }
                return AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .running, rex: ref)
            }
        }
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), mock]))

        let t1 = Task { @MainActor in await monitor.refresh(cardID: card.id) }
        let t2 = Task { @MainActor in await monitor.refresh(cardID: card.id) }

        // Give t1/t2 a moment to enter refresh; t2 must wait behind t1 (`SingleFlightMutex`).
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(mock.maxConcurrentSnapshots, 1, "SingleFlightMutex must serialize concurrent refreshes per card")

        // Simulate user `send()` while call 1 is still in flight: bumps generation and transitions to .running.
        mock.setSendHandler { _, _, _ in }
        let sendTask = Task { @MainActor in
            // Release gate 1 after send bumps generation so stale .waiting snapshot completes afterward.
            await monitor.send(cardID: card.id, message: "Proceed")
        }
        try await Task.sleep(for: .milliseconds(20))
        // Release stale call 1 (.waiting) and call 2 (.running).
        gate.continuation.yield()
        gate.continuation.finish()
        secondGate.continuation.yield()
        secondGate.continuation.finish()

        await t1.value
        await t2.value
        await sendTask.value

        XCTAssertEqual(mock.maxConcurrentSnapshots, 1)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .running,
                       "Stale pre-send .waiting snapshot must not roll back post-send .running state")
    }

    func testRexUnsettleRefusedAndMultiPaneSkippedOnAutoSettle() async throws {
        let (store, board, card, ref) = try makeRexCard(status: .completed, paneCount: 2)
        let mock = MockRexRuntime { agent in
            AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .completed, rex: ref)
        }
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), mock]))

        // Unsettle is refused on Rex without calling T3.
        let err = await monitor.setSettled(false, cardID: card.id)
        XCTAssertNotNil(err)
        XCTAssertTrue(err!.contains("cannot be unsettled"))

        // Moving multi-pane Rex card to Done skips automatic autoSettleOnDone (REQ-10).
        let doneCol = try XCTUnwrap(board.column(for: .done))
        store.moveCard(card.id, toColumn: doneCol.id)
        await monitor.settleDoneCards()
        XCTAssertEqual(mock.settleCalls, 0, "Multi-pane Rex windows must never auto-settle silently")
    }

    /// Regression for review finding: `pollOnce()`'s `pollRexTargets` must hold `inFlightRefresh` so concurrent
    /// `refresh(cardID:)` / `ActivationRefresh` cannot overlap, and stale events for an older `blockID` must not
    /// bump `refreshGeneration`.
    func testPollOnceAndRefreshSerializeAndStaleBlockEventDoesNotBumpGeneration() async throws {
        let (store, _, card, ref) = try makeRexCard(status: .running)
        let gate = AsyncStream<Void>.makeStream()
        let mock = MockRexRuntime { agent in
            for await _ in gate.stream { break }
            return AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .waiting, rex: ref)
        }
        let monitor = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), mock]))

        let pollTask = Task { @MainActor in await monitor.pollOnce() }
        try await Task.sleep(for: .milliseconds(25))

        // While pollOnce is in flight, a stale block-close for a DIFFERENT blockID must NOT bump generation.
        let genBefore = monitor.currentRefreshGeneration(for: card.id)
        monitor.applyRexBlockClosed(cardID: card.id, blockID: "block:00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(monitor.currentRefreshGeneration(for: card.id), genBefore)

        // Concurrent refresh(cardID:) must serialize behind pollOnce (`maxConcurrentSnapshots == 1`).
        let actTask = Task { @MainActor in await monitor.refresh(cardID: card.id) }
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(mock.maxConcurrentSnapshots, 1)

        gate.continuation.yield()
        gate.continuation.finish()
        await pollTask.value
        await actTask.value

        XCTAssertEqual(mock.maxConcurrentSnapshots, 1)
        XCTAssertEqual(store.card(card.id)?.agent?.status, .waiting)
    }
}
