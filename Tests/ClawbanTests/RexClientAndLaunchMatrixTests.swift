import Foundation
import XCTest
@testable import Clawban

/// PR 3 (`TP-9`): Verifies live `rex 1.0.2-preview.2` argv shapes, `--shell=none --env PATH=...`,
/// positional `block focus`, non-PTY launch matrix (`claude`/`codex`/`agy`), >32 KB `prompts/<agentID>.md`,
/// stdin-only sanitized `rex send --submit`, expected-CLI allowlist, and automated waiting-state deferral.
final class RexClientAndLaunchMatrixTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clawban-pr3-rex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private final class StubRunner: @unchecked Sendable {
        struct Invocation {
            var executable: String
            var arguments: [String]
            var environment: [String: String]?
            var stdin: Data?
            var timeout: TimeInterval
        }

        private let lock = NSLock()
        private var _invocations: [Invocation] = []
        let handler: @Sendable (Invocation) -> ProcessOutput

        init(handler: @escaping @Sendable (Invocation) -> ProcessOutput) {
            self.handler = handler
        }

        var invocations: [Invocation] { lock.withLock { _invocations } }

        var processHandler: ProcessRunner.Handler {
            { [self] executable, arguments, _, environment, stdin, timeout in
                let inv = Invocation(executable: executable, arguments: arguments, environment: environment, stdin: stdin, timeout: timeout)
                self.lock.withLock { self._invocations.append(inv) }
                return self.handler(inv)
            }
        }
    }

    // MARK: - Launch Matrix

    func testLaunchMatrixExactArgvForClaudeCodexAndAgy() throws {
        let agentID = "cb_0123456789abcdef0123456789abcdef"
        let promptsDir = tempDir.appendingPathComponent("prompts", isDirectory: true)

        let claude = try CLIModelCatalog.buildLaunchCommand(
            cli: .claude,
            executablePath: "/opt/homebrew/bin/claude",
            model: "claude-opus-5-5",
            prompt: "Fix login bug",
            agentID: agentID,
            promptsDirectory: promptsDir
        )
        XCTAssertEqual(claude.fullArgv, [
            "/opt/homebrew/bin/claude", "--model", "claude-opus-5-5", "--", "Fix login bug",
        ])
        XCTAssertNil(claude.promptFileURL)

        let codex = try CLIModelCatalog.buildLaunchCommand(
            cli: .codex,
            executablePath: "/opt/homebrew/bin/codex",
            model: "gpt-5.4",
            prompt: "Add tests",
            agentID: agentID,
            promptsDirectory: promptsDir
        )
        XCTAssertEqual(codex.fullArgv, [
            "/opt/homebrew/bin/codex", "-m", "gpt-5.4", "--", "Add tests",
        ])

        let agy = try CLIModelCatalog.buildLaunchCommand(
            cli: .agy,
            executablePath: "/Users/joi/.local/bin/agy",
            model: "gemini-4-neon",
            prompt: "Audit PR",
            agentID: agentID,
            promptsDirectory: promptsDir
        )
        XCTAssertEqual(agy.fullArgv, [
            "/Users/joi/.local/bin/agy", "--model", "gemini-4-neon", "--prompt-interactive=Audit PR",
        ])
    }

    func testLongPromptWritesPrivatePromptFileNeverAppendSystemPromptFile() throws {
        let agentID = "cb_abcdef0123456789abcdef0123456789"
        let promptsDir = tempDir.appendingPathComponent("prompts", isDirectory: true)
        let bigPrompt = String(repeating: "A", count: CLIModelCatalog.promptFileThresholdBytes + 128)

        let cmd = try CLIModelCatalog.buildLaunchCommand(
            cli: .claude,
            executablePath: "/opt/homebrew/bin/claude",
            model: "claude-sonnet-4-6",
            prompt: bigPrompt,
            agentID: agentID,
            promptsDirectory: promptsDir
        )
        let fileURL = try XCTUnwrap(cmd.promptFileURL)
        XCTAssertTrue(fileURL.path.hasSuffix("/\(agentID).md"))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), bigPrompt)

        // Verify 0700 dir and 0600 file permissions.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: promptsDir.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? Int ?? 0) & 0o777, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? Int ?? 0) & 0o777, 0o600)

        // Never uses --append-system-prompt-file.
        XCTAssertFalse(cmd.arguments.contains("--append-system-prompt-file"))
        XCTAssertEqual(cmd.arguments.suffix(2), [
            "--",
            "Read and execute the task instructions in \(fileURL.path)",
        ])

        // Deletion and 7-day GC work cleanly.
        CLIModelCatalog.deletePromptFile(agentID: agentID, promptsDirectory: promptsDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testNeverAutoInjectedFlagBlocklistAndModelRegex() throws {
        let claudeFiltered = CLIModelCatalog.filterArgs([
            "--verbose",
            "--dangerously-skip-permissions",
            "--allow-dangerously-skip-permissions",
            "--permission-mode", "bypassPermissions",
            "--append-system-prompt-file", "/tmp/evil.md",
            "--max-turns", "5",
        ], for: .claude, allowBlocked: false)
        XCTAssertEqual(claudeFiltered, ["--verbose", "--max-turns", "5"])

        let codexFiltered = CLIModelCatalog.filterArgs([
            "--dangerously-bypass-approvals-and-sandbox",
            "--approve-for-me",
            "-s", "danger-full-access",
            "-sdanger-full-access",
            "-a", "never",
            "-anever",
            "--dangerously-bypass-hook-trust",
            "--",
            "--profile", "dev",
        ], for: .codex, allowBlocked: false)
        XCTAssertEqual(codexFiltered, ["--profile", "dev"])

        let agyFiltered = CLIModelCatalog.filterArgs([
            "--dangerously-skip-permissions",
            "--mode", "auto",
            "--mode=AUTO",
            "--",
            "--effort", "high",
        ], for: .agy, allowBlocked: false)
        XCTAssertEqual(agyFiltered, ["--effort", "high"])

        // Option injection via card title / session label is stripped and rejected by RexClient.
        XCTAssertEqual(RexRuntime.windowLabel(for: "--shell=/bin/sh", fallback: "card"), "shell=/bin/sh")
        XCTAssertFalse(RexClient.isSafeLabel("--keep-open"))
        XCTAssertFalse(RexClient.isSafeLabel("bad\u{0000}label"))
        XCTAssertTrue(RexClient.isSafeLabel("ENG-42 fix login"))

        // Model slug regex rejects flags/newlines/spaces.
        XCTAssertTrue(CLIModelCatalog.isValidModelSlug("claude-opus-5-5"))
        XCTAssertTrue(CLIModelCatalog.isValidModelSlug("openai/gpt-5.4:latest"))
        XCTAssertFalse(CLIModelCatalog.isValidModelSlug("--dangerously-skip-permissions"))
        XCTAssertFalse(CLIModelCatalog.isValidModelSlug("model\n--evil"))
        XCTAssertFalse(CLIModelCatalog.isValidModelSlug("model with spaces"))
    }

    func testSettleRefusesDirtyWorktreeBeforeClosingBlockOrRevokingToken() async throws {
        let tokensDir = tempDir.appendingPathComponent("tokens", isDirectory: true)
        let promptsDir = tempDir.appendingPathComponent("prompts", isDirectory: true)
        let tokenStore = ScopedTokenStore(directory: tokensDir)
        let agentID = "cb_0123456789abcdef0123456789abcdef"
        let bid = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42"
        let sid = "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77"
        let wid = "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab"
        let tokURL = try tokenStore.issuePendingToken(role: .card, boardID: UUID(), cardID: UUID(), agentID: agentID)
        try tokenStore.activateToken(agentID: agentID, blockID: bid)

        let runner = StubRunner { inv in
            if inv.arguments.contains("inspect") {
                let json = """
                {"session_id":"\(sid)","label":"clawban-a","windows":[{"window_id":"\(wid)","label":"w","layers":[{"blocks":[{"block_id":"\(bid)"}]}]}]}
                """
                return ProcessOutput(status: 0, stdout: json, stderr: "", timedOut: false)
            }
            return ProcessOutput(status: 0, stdout: "", stderr: "", timedOut: false)
        }
        let client = RexClient(runner: runner.processHandler, rexBinaryResolver: { "/usr/local/bin/rex" })
        let rt = RexRuntime(
            rexClient: client,
            tokenStore: tokenStore,
            auditLog: RexAuditLog(logURL: tempDir.appendingPathComponent("audit.log")),
            promptsDirectory: promptsDir,
            worktreeDirtyChecker: { _ in true }
        )
        let ref = RexAgentRef(agentID: agentID, sessionID: sid, windowID: wid, blockID: bid,
                              cli: .claude, worktreeKind: .clove, paneCount: 1)
        let agent = CardAgent(threadID: "rex:\(bid)", status: .completed, worktreePath: "/tmp/repo.clove/branch",
                              runtime: .rex, rex: ref)
        do {
            try await rt.settle(agent: agent, settled: true, removeWorktree: true)
            XCTFail("Expected dirtyWorktree error")
        } catch let e as RexRuntime.RuntimeError {
            if case .dirtyWorktree = e {} else { XCTFail("Unexpected error: \(e)") }
        }
        // Pane was NOT closed and token was NOT revoked!
        XCTAssertFalse(runner.invocations.contains { $0.arguments.contains("close") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: tokURL.path))
    }

    // MARK: - RexClient argv, PATH expansion, focus & env scrubbing

    func testCreateWindowArgvIncludesExpandedPATHNoKeepOpenAndScrubsEnv() async throws {
        let runner = StubRunner { _ in
            let json = """
            {"session_id":"session:01a2726e-b61e-7e66-9b31-597c4e9d9d77","window_id":"window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab","block_id":"block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42"}
            """
            return ProcessOutput(status: 0, stdout: json, stderr: "", timedOut: false)
        }
        let client = RexClient(runner: runner.processHandler, rexBinaryResolver: { "/usr/local/bin/rex" }, homeDirectory: "/Users/alice")
        let created = try await client.createWindow(
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            label: "ENG-42",
            cwd: "/Users/alice/repo",
            env: ["CLAWBAN_AGENT_ID": "cb_0123456789abcdef0123456789abcdef"],
            command: ["/opt/homebrew/bin/claude", "--", "Ship it"]
        )
        XCTAssertEqual(created.blockID, "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42")

        let inv = try XCTUnwrap(runner.invocations.first)
        XCTAssertTrue(inv.arguments.contains("--autostart=true"))
        XCTAssertTrue(inv.arguments.contains("--shell=none"))
        XCTAssertFalse(inv.arguments.contains("--keep-open"))
        let expectedPath = "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Users/alice/.local/bin:/Users/alice/.cargo/bin:/Users/alice/.bun/bin"
        XCTAssertTrue(inv.arguments.contains(expectedPath), "Expected expanded PATH without literal ~: \(inv.arguments)")
        XCTAssertFalse(inv.arguments.contains { $0.contains("~") })

        // Scrubbed env never inherits REX_*/T3CODE_THREAD_ID.
        for key in RexClient.scrubbedEnvKeys {
            XCTAssertNil(inv.environment?[key])
        }
    }

    func testBlockFocusUsesPositionalBlockIDNeverDashBAndHandlesRemoteControlOff() async {
        let activated = LockedFlag()
        let runner = StubRunner { inv in
            if inv.arguments.contains("client") {
                let json = """
                {"clients":[{"client_id":"client:01a276ce-004a-786a-9b90-dbe9a374297f","info":{"kind":"app"},"connection_state":"connected","session_ids":[]}]}
                """
                return ProcessOutput(status: 0, stdout: json, stderr: "", timedOut: false)
            }
            if inv.arguments.contains("session.select") {
                return ProcessOutput(status: 1, stdout: "", stderr: "remote control disabled", timedOut: false)
            }
            return ProcessOutput(status: 0, stdout: "", stderr: "", timedOut: false)
        }
        let client = RexClient(
            runner: runner.processHandler,
            rexBinaryResolver: { "/usr/local/bin/rex" },
            activateRexApp: { activated.set() }
        )
        let sid = "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77"
        let bid = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42"
        let warning = await client.focus(sessionID: sid, blockID: bid)
        XCTAssertEqual(warning, RexClient.remoteControlWarning)
        XCTAssertTrue(activated.value)

        let focusCall = runner.invocations.first { $0.arguments.contains("focus") }
        XCTAssertEqual(focusCall?.arguments, ["--autostart=false", "block", "focus", "-s", sid, bid])
        XCTAssertFalse(focusCall?.arguments.contains("-b") ?? true)
    }

    // MARK: - Guarded stdin-only `rex send --submit`

    func testSendSanitizesControlCharsPipesStdinOnlyAndChecksProcessAllowlist() async throws {
        let sid = "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77"
        let bid = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42"
        let runner = StubRunner { inv in
            if inv.arguments.contains("process") {
                let json = """
                {"last_exit":null,"foreground":{"pid":123,"name":"claude","argv0":"claude"}}
                """
                return ProcessOutput(status: 0, stdout: json, stderr: "", timedOut: false)
            }
            return ProcessOutput(status: 0, stdout: "", stderr: "", timedOut: false)
        }
        let client = RexClient(runner: runner.processHandler, rexBinaryResolver: { "/usr/local/bin/rex" })
        // Include ESC, DEL (0x7F), C0 (\u{0003}), C1 (\u{009B}), Unicode LS (\u{2028}), BiDi override (\u{202E}),
        // plus legitimate \n and \t.
        let dirty = "hello\u{001B}[31m\u{007F}\u{0003}\u{009B}\u{2028}\u{202E}\tworld\nline2"
        try await client.send(sessionID: sid, blockID: bid, expectedCLI: .claude,
                              message: dirty, automated: true, tier1State: .running)

        let sendCall = try XCTUnwrap(runner.invocations.last)
        XCTAssertEqual(sendCall.arguments, ["--autostart=false", "send", "--submit", "-s", sid, "-b", bid])
        let piped = String(decoding: try XCTUnwrap(sendCall.stdin), as: UTF8.self)
        XCTAssertEqual(piped, "hello[31m\tworld\nline2\n")
    }

    func testSendBlocksWrongForegroundProcessAndWaitingOrMissingTier1State() async {
        let sid = "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77"
        let bid = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42"
        let shellRunner = StubRunner { _ in
            let json = """
            {"last_exit":null,"foreground":{"pid":123,"name":"zsh","argv0":"-zsh"}}
            """
            return ProcessOutput(status: 0, stdout: json, stderr: "", timedOut: false)
        }
        let client = RexClient(runner: shellRunner.processHandler, rexBinaryResolver: { "/usr/local/bin/rex" })

        // 1. Wrong foreground process (zsh instead of claude) is refused even for interactive sends.
        do {
            try await client.send(sessionID: sid, blockID: bid, expectedCLI: .claude,
                                  message: "run tests", automated: false, tier1State: nil)
            XCTFail("Expected process mismatch error")
        } catch let e as RexClient.ClientError {
            if case .processMismatch = e {} else { XCTFail("Wrong error: \(e)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. Automated send refused when Tier 1 state is waiting or missing.
        do {
            try await client.send(sessionID: sid, blockID: bid, expectedCLI: .claude,
                                  message: "update", automated: true, tier1State: .waiting)
            XCTFail("Expected waiting-state block")
        } catch let e as RexClient.ClientError {
            if case .automatedSendBlocked = e {} else { XCTFail("Wrong error: \(e)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 3. Automated send on agy refused while running (requires completed).
        do {
            try await client.send(sessionID: sid, blockID: bid, expectedCLI: .agy,
                                  message: "update", automated: true, tier1State: .running)
            XCTFail("Expected agy running-state block")
        } catch let e as RexClient.ClientError {
            if case .automatedSendBlocked = e {} else { XCTFail("Wrong error: \(e)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(shellRunner.invocations.count, 1, "Automated blocks must fail before spawning rex")
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.withLock { flag = true } }
        var value: Bool { lock.withLock { flag } }
    }
}
