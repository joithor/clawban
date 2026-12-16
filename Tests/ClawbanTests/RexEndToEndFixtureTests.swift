import Darwin
import XCTest
@testable import Clawban

@MainActor
final class RexEndToEndFixtureTests: XCTestCase {
    private func writeExecutable(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
    }

    func testFullRexLifecycleWithExecutableStubsRestartAndRoleAllowlists() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rex-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
        let repoDir = tmp.appendingPathComponent("my-repo", isDirectory: true)
        let cloveDir = tmp.appendingPathComponent("my-repo.clove/feat-e2e", isDirectory: true)
        let stateDir = tmp.appendingPathComponent("rex-state", isDirectory: true)
        let tokensDir = tmp.appendingPathComponent("tokens", isDirectory: true)
        let promptsDir = tmp.appendingPathComponent("prompts", isDirectory: true)
        let traceFile = tmp.appendingPathComponent("trace.log")
        let paneCountFile = tmp.appendingPathComponent("pane-count.txt")
        let blockClosedFile = tmp.appendingPathComponent("block-closed.txt")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: paneCountFile)

        // Initialize a real git repo with GitHub origin remote so WorktreeManager & GitHubPRDiscovery resolve cleanly.
        let initRes = await ProcessRunner.run("/usr/bin/git", arguments: ["init", "-q", repoDir.path])
        XCTAssertEqual(initRes.status, 0)
        let remoteRes = await ProcessRunner.run("/usr/bin/git", arguments: ["-C", repoDir.path, "remote", "add", "origin", "https://github.com/octo/my-repo.git"])
        XCTAssertEqual(remoteRes.status, 0)
        // Initialize the stub Clove worktree dir as a clean git repo so WorktreeManager.remove's fail-closed dirty check passes when clean.
        let cloveGitInit = await ProcessRunner.run("/usr/bin/git", arguments: ["init", "-q", cloveDir.path])
        XCTAssertEqual(cloveGitInit.status, 0)

        // 1. Executable stub `claude` binary
        let stubClaude = binDir.appendingPathComponent("claude")
        try writeExecutable("#!/bin/sh\nexit 0\n", to: stubClaude)

        // 2. Executable stub `clove` binary
        let stubClove = binDir.appendingPathComponent("clove")
        try writeExecutable("""
        #!/bin/sh
        echo "clove $*" >> "\(traceFile.path)"
        for arg in "$@"; do
          if [ "$arg" = "--version" ]; then
            echo "clove 0.1.48"
            exit 0
          fi
          if [ "$arg" = "new" ]; then
            echo '{"path":"\(cloveDir.path)"}'
            exit 0
          fi
          if [ "$arg" = "rm" ]; then
            exit 0
          fi
        done
        exit 0
        """, to: stubClove)

        // 3. Executable stub `rex` binary
        let stubRex = binDir.appendingPathComponent("rex")
        try writeExecutable("""
        #!/bin/sh
        echo "rex $*" >> "\(traceFile.path)"
        case "$*" in
          *"version --json"*)
            echo '{"rex_version":"1.0.2-preview.2","api_revision":37}'
            exit 0
            ;;
          *"ls --json"*)
            echo '{"sessions":[{"session_id":"session:e2e1","label":"clawban-rex-e2e"}]}'
            exit 0
            ;;
          *"window new"*)
            echo '{"session_id":"session:e2e1","window_id":"window:a001","block_id":"block:b001"}'
            exit 0
            ;;
          *"session inspect"*)
            PCOUNT=$(cat "\(paneCountFile.path)" 2>/dev/null || echo 1)
            if [ -f "\(blockClosedFile.path)" ]; then
              echo '{"session_id":"session:e2e1","label":"clawban-rex-e2e","windows":[]}'
            elif [ "$PCOUNT" = "2" ]; then
              echo '{"session_id":"session:e2e1","label":"clawban-rex-e2e","windows":[{"window_id":"window:a001","label":"w","blocks":[{"block_id":"block:b001"},{"block_id":"block:b002"}]}]}'
            else
              echo '{"session_id":"session:e2e1","label":"clawban-rex-e2e","windows":[{"window_id":"window:a001","label":"w","blocks":[{"block_id":"block:b001"}]}]}'
            fi
            exit 0
            ;;
          *"block call process"*)
            echo '{"last_exit":null,"foreground":{"name":"claude","argv0":"claude","path":"\(stubClaude.path)","cwd":"\(cloveDir.path)"}}'
            exit 0
            ;;
          *"send --submit"*)
            STDIN_BODY=$(cat)
            echo "rex-stdin:$STDIN_BODY" >> "\(traceFile.path)"
            exit 0
            ;;
          *"block close"*)
            touch "\(blockClosedFile.path)"
            echo '{}'
            exit 0
            ;;
        esac
        echo '{}'
        exit 0
        """, to: stubRex)

        // 4. Executable stub `gh` binary returning GraphQL PR for branch
        let stubGH = binDir.appendingPathComponent("gh")
        try writeExecutable("""
        #!/bin/sh
        echo "gh $*" >> "\(traceFile.path)"
        echo '{"data":{"repository":{"p0":{"nodes":[{"number":404,"url":"https://github.com/octo/my-repo/pull/404","state":"OPEN","isDraft":false,"headRefName":"clawban/feat-e2e","title":"Ship Rex E2E"}]}}}}'
        exit 0
        """, to: stubGH)

        // Verify stub versions via TrustedBinaryLocator.
        let rexVer = try await TrustedBinaryLocator.verifyRex(at: stubRex.path)
        XCTAssertGreaterThanOrEqual(rexVer.apiRevision, 37)
        let cloveVer = try await TrustedBinaryLocator.verifyClove(at: stubClove.path)
        XCTAssertEqual(cloveVer, "0.1.48")

        // Build vertical stack with real stubs.
        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "Rex E2E", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(
            repoPath: repoDir.path,
            repoTitle: "my-repo",
            baseBranch: "main",
            autoMoveCards: true,
            useClove: true,
            approveCloveSteps: nil,
            autoRemoveCleanWorktree: nil,
            sessionName: "clawban-rex-e2e"
        )
        board = store.addBoard(board)
        let todoCol = try XCTUnwrap(board.column(for: .todo))
        let card = try XCTUnwrap(store.addCard(title: "Ship E2E", boardID: board.id, columnID: todoCol.id, notes: "Implement feature"))

        let tokenStore = ScopedTokenStore(directory: tokensDir)
        let telemetry = RexTelemetry(stateDirectory: stateDir)
        let rexClient = RexClient(rexBinaryResolver: { stubRex.path })
        let dirtyBox = DirtyBox()
        let suiteName = "clawban.e2e.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let rexRuntime = RexRuntime(
            rexClient: rexClient,
            tokenStore: tokenStore,
            telemetry: telemetry,
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: promptsDir,
            cliBinaryResolver: { _ in stubClaude.path },
            defaults: isolatedDefaults,
            worktreeCreator: { repo, branch, base, useClove, approve in
                try await WorktreeManager.create(
                    repoRoot: repo, branch: branch, baseBranch: base,
                    useClove: useClove, approveCloveSteps: approve,
                    clovePath: stubClove.path
                )
            },
            worktreeRemover: { repo, wt, kind, approve, keepForks in
                try await WorktreeManager.remove(
                    repoRoot: repo, worktreePath: wt, kind: kind,
                    approveCloveSteps: approve, keepForks: keepForks,
                    clovePath: stubClove.path
                )
            },
            worktreeDirtyChecker: { _ in dirtyBox.isDirty }
        )

        let runtimes = RuntimeRegistry(runtimes: [T3Runtime(), rexRuntime], rexEnabledChecker: { true })
        let monitor = AgentMonitor(store: store, runtimes: runtimes)
        var clock = Date()
        monitor.now = { clock }
        monitor.isAppActive = { true }
        var rexNotifs: [(session: String, block: String)] = []
        monitor.postRexNotification = { _, _, _, _, sid, bid in
            rexNotifs.append((sid, bid))
        }

        // Step 1: Non-PTY start via AgentMonitor -> RexRuntime -> stub clove + stub rex.
        await monitor.startAgent(cardID: card.id)
        XCTAssertNil(monitor.lastError, "startAgent failed: \(monitor.lastError ?? "")")
        let startedCard = try XCTUnwrap(store.card(card.id))
        let startedAgent = try XCTUnwrap(startedCard.agent)
        let startedRex = try XCTUnwrap(startedAgent.rex)
        XCTAssertEqual(startedAgent.effectiveRuntime, .rex)
        XCTAssertEqual(startedRex.sessionID, "session:e2e1")
        XCTAssertEqual(startedRex.blockID, "block:b001")
        XCTAssertEqual(startedCard.columnID, board.column(for: .inProgress)?.id)

        let traceAfterStart = try String(contentsOf: traceFile, encoding: .utf8)
        XCTAssertTrue(traceAfterStart.contains("--no-setup"), "Clove must default to --no-setup")
        XCTAssertTrue(traceAfterStart.contains("--autostart=true"))
        XCTAssertTrue(traceAfterStart.contains("--shell=none"))
        XCTAssertFalse(traceAfterStart.contains("--keep-open"))

        // Step 2: Execute real compiled `clawban-rex-hook` (if embedded in app bundle) or write hook state file,
        // verify waiting status + macOS waiting notification fire on pollOnce.
        let hookBin = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/clawban-rex-hook")
        if FileManager.default.isExecutableFile(atPath: hookBin.path) {
            let hookOut = await ProcessRunner.run(
                hookBin.path,
                arguments: ["--provider", "claude", "--state-dir", stateDir.path],
                environment: [
                    "CLAWBAN_AGENT_ID": startedRex.agentID,
                    "REX_BLOCK": startedRex.blockID,
                ],
                stdinData: Data(#"{"hook_event_name":"PermissionRequest","message":"Allow bash?"}"#.utf8)
            )
            XCTAssertEqual(hookOut.status, 0)
        } else {
            let stateFile = stateDir.appendingPathComponent("\(startedRex.agentID).block_b001.json")
            try Data(#"{"agent_id":"\#(startedRex.agentID)","block_id":"\#(startedRex.blockID)","state":"waiting","event":"PermissionRequest","updated_at_epoch":\#(Date.now.timeIntervalSince1970)}"#.utf8).write(to: stateFile)
        }

        clock.addTimeInterval(10)
        await monitor.pollOnce()
        XCTAssertEqual(store.card(card.id)?.agent?.status, .waiting)
        XCTAssertEqual(rexNotifs.count, 1)
        XCTAssertEqual(rexNotifs.first?.session, "session:e2e1")
        XCTAssertEqual(rexNotifs.first?.block, "block:b001")

        // Step 3: Guarded user follow-up send via stdin only (never argv), then Stop hook -> completed.
        try await rexRuntime.send(to: try XCTUnwrap(store.card(card.id)?.agent), message: "Approved, go ahead", automated: false)
        let traceAfterSend = try String(contentsOf: traceFile, encoding: .utf8)
        XCTAssertTrue(traceAfterSend.contains("rex-stdin:Approved, go ahead"))

        if FileManager.default.isExecutableFile(atPath: hookBin.path) {
            let stopOut = await ProcessRunner.run(
                hookBin.path,
                arguments: ["--provider", "claude", "--state-dir", stateDir.path],
                environment: [
                    "CLAWBAN_AGENT_ID": startedRex.agentID,
                    "REX_BLOCK": startedRex.blockID,
                ],
                stdinData: Data(#"{"hook_event_name":"Stop","last_assistant_message":"Opened PR #404"}"#.utf8)
            )
            XCTAssertEqual(stopOut.status, 0)
        } else {
            let stateFile = stateDir.appendingPathComponent("\(startedRex.agentID).block_b001.json")
            try Data(#"{"agent_id":"\#(startedRex.agentID)","block_id":"\#(startedRex.blockID)","state":"completed","event":"Stop","message":"Opened PR #404","updated_at_epoch":\#(Date.now.timeIntervalSince1970)}"#.utf8).write(to: stateFile)
        }

        // Step 4: Executable stub `gh` GraphQL PR discovery -> Open PR -> In Review -> Merged -> Done.
        let maybeSlug = await GitHubPRDiscovery.originSlug(repoRoot: repoDir.path)
        let slug = try XCTUnwrap(maybeSlug)
        let discoveryCache = PullRequestCache(runner: { _, args in
            let res = await ProcessRunner.run(stubGH.path, arguments: args)
            return GHOutput(status: res.status, stdout: res.stdout, stderr: res.stderr)
        })
        discoveryCache.activate(urls: { [] })
        let maybeDiscovered = await GitHubPRDiscovery.discover(
            repo: slug,
            branches: ["clawban/feat-e2e"],
            cache: discoveryCache,
            runner: { _, args in
                let res = await ProcessRunner.run(stubGH.path, arguments: args)
                return GHOutput(status: res.status, stdout: res.stdout, stderr: res.stderr)
            }
        )
        let discovered = try XCTUnwrap(maybeDiscovered)
        let discoveredPR = try XCTUnwrap(discovered["clawban/feat-e2e"]?.first)
        XCTAssertEqual(discoveredPR.number, 404)

        // Poll picks up Stop hook -> .completed; applying discovered open PR transitions card -> In Review.
        clock.addTimeInterval(10)
        await monitor.pollOnce()
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed)
        monitor.applyDiscoveredRexPRs(discovered, items: [(cardID: card.id, branch: "clawban/feat-e2e")])
        XCTAssertEqual(store.card(card.id)?.columnID, board.column(for: .review)?.id)

        // Authoritative PRDetails merged sync moves Rex card to Done.
        let mergedDetails = PRDetails(
            url: discoveredPR.url, number: 404, title: "Ship Rex E2E", state: "MERGED",
            isDraft: false, review: .approved, checks: .passing, additions: 50, deletions: 5,
            headRefName: "clawban/feat-e2e", mergedAt: .now
        )
        monitor.prs.onDetailsChanged?(nil, mergedDetails)
        XCTAssertEqual(store.card(card.id)?.agent?.hasMergedPR, true)
        XCTAssertEqual(store.card(card.id)?.columnID, board.column(for: .done)?.id)

        // Step 5: Simulated Clawban restart — fresh ScopedTokenStore reloads 0600 tokens/registry.json & ToolRouter enforces roles.
        let reloadedTokens = ScopedTokenStore(directory: tokensDir)
        let cardTokenFile = tokensDir.appendingPathComponent("\(startedRex.agentID).token")
        let cardToken = try String(contentsOf: cardTokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let authResult = reloadedTokens.authenticate(authorizationHeader: "Bearer \(cardToken)", masterToken: "master-other")
        guard case .scoped(let rec) = authResult else {
            return XCTFail("Expected reloaded token to remain active across restart, got \(authResult)")
        }
        XCTAssertEqual(rec.role, .card)
        XCTAssertEqual(rec.blockID, "block:b001")

        let linear = LinearSync(store: store)
        let router = ToolRouter(store: store, linear: linear, agents: monitor)
        let ctx = ToolContext(
            clawbanAgentID: rec.agentID,
            rexBlockID: rec.blockID,
            authenticatedCaller: AuthenticatedCaller(
                role: rec.role,
                boardID: rec.boardID,
                cardID: rec.cardID,
                agentID: rec.agentID,
                blockID: rec.blockID
            )
        )
        let deniedDelete = await router.call(
            name: "clawban_delete_board",
            arguments: ["board": board.id.uuidString, "confirm_name": board.name],
            context: ctx
        )
        XCTAssertTrue(deniedDelete.isError, "card_agent must be denied clawban_delete_board after restart")
        XCTAssertTrue(deniedDelete.text.localizedCaseInsensitiveContains("restricted to interactive"),
                      "Expected interactive-only auth denial, got: \(deniedDelete.text)")

        // Step 6: Sticky .completed after block auto-close (never downgraded to .missing).
        monitor.applyRexBlockClosed(cardID: card.id, blockID: "block:b001")
        XCTAssertEqual(store.card(card.id)?.agent?.status, .completed)

        // Step 7: Safe settle refuses multi-pane window AND dirty worktree, then succeeds when single-pane & clean.
        try Data("2".utf8).write(to: paneCountFile)
        let multiPaneErr = await monitor.setSettled(true, cardID: card.id, removeWorktree: true)
        XCTAssertNotNil(multiPaneErr)
        XCTAssertFalse(store.card(card.id)?.agent?.isSettled == true)

        try Data("1".utf8).write(to: paneCountFile)
        dirtyBox.setDirty(true)
        let dirtyErr = await monitor.setSettled(true, cardID: card.id, removeWorktree: true)
        XCTAssertNotNil(dirtyErr)
        XCTAssertFalse(store.card(card.id)?.agent?.isSettled == true)

        dirtyBox.setDirty(false)
        let cleanErr = await monitor.setSettled(true, cardID: card.id, removeWorktree: true)
        XCTAssertNil(cleanErr)
        XCTAssertTrue(store.card(card.id)?.agent?.isSettled == true)
    }

    func testRealRexFlagSmokeIfInstalled() async throws {
        guard let rexPath = TrustedBinaryLocator.locateRex() else {
            throw XCTSkip("rex CLI not installed on this runner")
        }
        let info = try await TrustedBinaryLocator.verifyRex(at: rexPath)
        XCTAssertGreaterThanOrEqual(info.apiRevision, TrustedBinaryLocator.minimumRexAPIRevision)

        let helpOut = await ProcessRunner.run(rexPath, arguments: ["--help"], timeout: 5)
        XCTAssertEqual(helpOut.status, 0)
        XCTAssertTrue(helpOut.stdout.contains("--autostart"), "Expected --autostart flag in installed rex CLI")
    }

    /// Verifies live Rex 1.0.2+ nested `session_event` JSON parsing and native Claude `/claude/versions/` matching.
    func testLiveRex102WireFormatsAndClaudeVersionPathMatching() throws {
        // 1. Live `rex new --json` shape (`initial_windows[0].block_ids[0]`).
        let liveNew = Data(#"{"session_id":"session:01a27c4e-50a5-7256-b86f-c4e63618dc73","initial_windows":[{"window_id":"window:01a27c4e-50b9-7f68-af63-5b08e9cd5af2","block_ids":["block:01a27c4e-50a5-738d-a49e-87349343afc1"],"revision":1}]}"#.utf8)
        let parsedNew = try RexClient.parseCreatedWindow(liveNew, fallbackSessionID: nil)
        XCTAssertEqual(parsedNew.sessionID, "session:01a27c4e-50a5-7256-b86f-c4e63618dc73")
        XCTAssertEqual(parsedNew.windowID, "window:01a27c4e-50b9-7f68-af63-5b08e9cd5af2")
        XCTAssertEqual(parsedNew.blockID, "block:01a27c4e-50a5-738d-a49e-87349343afc1")

        // 2. Live `rex window new --json` shape (`window_id` + `block_ids[0]`).
        let liveWin = Data(#"{"window_id":"window:01a27c4e-5386-7aac-aab8-f40bc48afddc","block_ids":["block:01a27c4e-5378-7706-8304-06a724386d0b"],"revision":2}"#.utf8)
        let parsedWin = try RexClient.parseCreatedWindow(liveWin, fallbackSessionID: "session:01a27c4e-50a5-7256-b86f-c4e63618dc73")
        XCTAssertEqual(parsedWin.windowID, "window:01a27c4e-5386-7aac-aab8-f40bc48afddc")
        XCTAssertEqual(parsedWin.blockID, "block:01a27c4e-5378-7706-8304-06a724386d0b")

        // 3. Live `rex events --all --json` nested `session_event` -> `block_event` `child_exited` and `block_closed`.
        let liveExit = Data(#"{"type":"session_event","payload":{"session_id":"session:01a27c4e-89ea-7da5-86aa-12859bd08082","event":{"type":"block_event","payload":{"block_id":"block:01a27c4e-89ea-7e9f-ac35-961b54ff889b","creator_name":"com.superlogical.terminal","name":"child_exited","payload":{"exit_code":7,"error":"exit status 7"}}}}}"#.utf8)
        XCTAssertEqual(
            RexTelemetry.parseEventLine(liveExit),
            .childExited(sessionID: "session:01a27c4e-89ea-7da5-86aa-12859bd08082", blockID: "block:01a27c4e-89ea-7e9f-ac35-961b54ff889b", exitCode: 7)
        )
        let liveClose = Data(#"{"type":"session_event","payload":{"session_id":"session:01a27c4e-fe3a-71ae-b6bf-e5302d6d0080","event":{"type":"block_closed","payload":{"block_id":"block:01a27c4e-fe3a-72a7-81cc-003ab9268102","creator_name":"com.superlogical.terminal","label":"shell","reason":"request"}}}}"#.utf8)
        XCTAssertEqual(
            RexTelemetry.parseEventLine(liveClose),
            .blockClosed(sessionID: "session:01a27c4e-fe3a-71ae-b6bf-e5302d6d0080", blockID: "block:01a27c4e-fe3a-72a7-81cc-003ab9268102")
        )

        // 4. Native Claude Code symlink target `~/.local/share/claude/versions/<semver>` matches `.claude` (and rejects shells).
        let claudeProc = RexClient.ProcessInfoSnapshot(
            lastExitCode: nil,
            foregroundName: "2.1.348",
            foregroundArgv0: "/Users/joi/.local/share/claude/versions/2.1.348",
            foregroundPath: "/Users/joi/.local/share/claude/versions/2.1.348",
            foregroundCwd: "/private/tmp",
            childName: "2.1.348",
            childPath: "/Users/joi/.local/share/claude/versions/2.1.348"
        )
        XCTAssertTrue(RexClient.matchesExpectedCLI(claudeProc, expected: .claude))
        XCTAssertFalse(RexClient.matchesExpectedCLI(claudeProc, expected: .codex))
    }

    /// Exercises real `RexClient` createSession -> createWindow -> inspectSession -> blockProcess -> capture -> closeBlock
    /// against the live local Rex Server when running (skips cleanly on headless CI runners without Rex Server).
    func testLiveRexServerRoundTripIfRunning() async throws {
        guard let rexPath = TrustedBinaryLocator.locateRex() else {
            throw XCTSkip("rex CLI not installed")
        }
        let client = RexClient(rexBinaryResolver: { rexPath })
        guard (try? await client.listSessions()) != nil else {
            throw XCTSkip("Rex Server is not currently running")
        }

        let label = "clawban-live-rt-\(UUID().uuidString.prefix(8).lowercased())"
        let created = try await client.createSession(
            label: label,
            windowLabel: "w1",
            cwd: "/tmp",
            env: ["CLAWBAN_RUNTIME": "rex"],
            command: ["/bin/sh", "-c", "echo CLAWBAN_LIVE_OK; sleep 20"]
        )
        defer {
            Task {
                _ = await ProcessRunner.run(rexPath, arguments: ["--autostart=false", "kill", created.sessionID], timeout: 5)
            }
        }

        XCTAssertTrue(RexClient.isValidSessionID(created.sessionID))
        XCTAssertTrue(RexClient.isValidWindowID(created.windowID))
        XCTAssertTrue(RexClient.isValidBlockID(created.blockID))

        let w2 = try await client.createWindow(
            sessionID: created.sessionID,
            label: "w2",
            cwd: "/tmp",
            env: ["CLAWBAN_RUNTIME": "rex"],
            command: ["/bin/sleep", "20"],
            focus: false
        )
        XCTAssertEqual(w2.sessionID, created.sessionID)
        XCTAssertTrue(RexClient.isValidBlockID(w2.blockID))

        try? await Task.sleep(for: .milliseconds(300))

        let insp = try await client.inspectSession(sessionID: created.sessionID)
        XCTAssertEqual(insp.windows.count, 2)
        XCTAssertNotNil(insp.window(containing: created.blockID))
        XCTAssertNotNil(insp.window(containing: w2.blockID))

        let proc = try await client.blockProcess(sessionID: created.sessionID, blockID: created.blockID)
        XCTAssertNil(proc.lastExitCode)

        let captured = try await client.capture(sessionID: created.sessionID, blockID: created.blockID)
        XCTAssertTrue(captured.contains("CLAWBAN_LIVE_OK"), "Expected captured stdout from live Rex pane, got: \(captured)")

        try await client.closeBlock(sessionID: created.sessionID, blockID: w2.blockID)
        _ = await ProcessRunner.run(rexPath, arguments: ["--autostart=false", "kill", created.sessionID], timeout: 5)
    }
}

private final class DirtyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var dirty = false
    var isDirty: Bool { lock.withLock { dirty } }
    func setDirty(_ value: Bool) { lock.withLock { dirty = value } }
}
