import Foundation
import XCTest
@testable import Clawban

/// PR 4 (`TP-14`): Verifies Rex macOS waiting notifications (`rexSession`/`rexBlock` userInfo + `"answer in Rex"`),
/// T3 notification byte-identity (`D1`), `SecretRedactor` scrubbing of active scoped tokens + provider secrets + ANSI SGR,
/// `RexTranscriptReader` strict project-subdir confinement + symlink refusal + throttled capture fallback, and `MateDebug`.
final class RexNotificationsAndRedactionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clawban-pr4-notify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Rex waiting notifications & T3 non-regression

    @MainActor
    func testRexWaitingFiresMacOSNotificationWithRexUserInfoWhileT3PathStaysIdentical() {
        let board = Board(name: "Rex", columns: Board.projectColumns(),
                          rex: RexWorkspaceLink(repoPath: "/tmp/repo", repoTitle: "repo"))
        let rexRef = RexAgentRef(
            agentID: "cb_0123456789abcdef0123456789abcdef",
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .claude,
            worktreeKind: .clove
        )
        let rexWaiting = CardAgent(threadID: "rex:\(rexRef.blockID)", status: .waiting, pendingRequestCount: 0,
                                   waitingRequest: nil, runtime: .rex, rex: rexRef)
        let rexNotifs = MateNotifications.userNotifications(for: [.needsInput(lastMessage: nil)], agent: rexWaiting)
        XCTAssertEqual(rexNotifs.count, 1)
        XCTAssertEqual(rexNotifs.first?.id, "input")
        XCTAssertEqual(rexNotifs.first?.title, "Agent needs your input")

        // T3 waiting without pendingRequestCount/waitingRequest stays silent (byte-identical D1 behavior).
        let t3WaitingNoReq = CardAgent(threadID: "t3-1", status: .waiting, pendingRequestCount: 0, waitingRequest: nil)
        XCTAssertTrue(MateNotifications.userNotifications(for: [.needsInput(lastMessage: nil)], agent: t3WaitingNoReq).isEmpty)

        // Mate line branches to "answer in Rex" for Rex cards and keeps the T3 `clawban_answer_agent` path for T3 cards.
        var rexCard = Card(boardID: board.id, columnID: board.columns[0].id, title: "Fix auth")
        rexCard.agent = rexWaiting
        XCTAssertTrue(MateNotifications.line(for: rexCard, .needsInput(lastMessage: nil)).contains("answer in Rex"))

        var t3Card = Card(boardID: board.id, columnID: board.columns[0].id, title: "Fix auth")
        t3Card.agent = t3WaitingNoReq
        let t3Line = MateNotifications.line(for: t3Card, .needsInput(lastMessage: nil))
        XCTAssertTrue(t3Line.contains("clawban_answer_agent"))
        XCTAssertFalse(t3Line.contains("answer in Rex"))

        // Notification content carries rexSession & rexBlock in userInfo.
        let content = AgentMonitor.notificationContent(
            title: "Agent needs your input",
            body: "Fix auth",
            link: .card(rexCard.id),
            urgent: false,
            rexSession: rexRef.sessionID,
            rexBlock: rexRef.blockID
        )
        XCTAssertEqual(content.userInfo["rexSession"] as? String, rexRef.sessionID)
        XCTAssertEqual(content.userInfo["rexBlock"] as? String, rexRef.blockID)
    }

    // MARK: - SecretRedactor

    func testSecretRedactorStripsScopedTokensProviderSecretsPEMURLUserinfoAndANSI() {
        let redactor = SecretRedactor()
        let scopedTok = "f4e3d2c1b0a9f8e7d6c5b4a39281706f"
        redactor.registerSecret(scopedTok)

        let sample = """
        \u{001B}[32mToken:\u{001B}[0m \(scopedTok)
        AWS=\u{001B}[31mAKIAIOSFODNN7EXAMPLE\u{001B}[0m
        GH=ghp_1234567890abcdefghijklmnopQRSTUV
        ANT=sk-ant-api03-abcdefghijklmnopqrstuvwx123456
        URL=https://alice:s3cr3tpass@db.example.com/path
        GOOGLE=AIzaSyA1234567890123456789012345678901-
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAtokenbody
        -----END RSA PRIVATE KEY-----
        """
        let clean = redactor.redact(sample)
        XCTAssertFalse(clean.contains("\u{001B}["), "ANSI SGR codes must be stripped")
        XCTAssertFalse(clean.contains(scopedTok))
        XCTAssertFalse(clean.contains("AKIAIOSFODNN7EXAMPLE"))
        XCTAssertFalse(clean.contains("ghp_1234567890abcdefghijklmnopQRSTUV"))
        XCTAssertFalse(clean.contains("sk-ant-api03-abcdefghijklmnopqrstuvwx123456"))
        XCTAssertFalse(clean.contains("AIzaSyA1234567890123456789012345678901-"), "Google key ending in '-' must be redacted")
        XCTAssertFalse(clean.contains("s3cr3tpass"))
        XCTAssertFalse(clean.contains("MIIEowIBAAKCAQEAtokenbody"))
        XCTAssertTrue(clean.contains("https://[REDACTED]@db.example.com/path"))
    }

    func testRexTranscriptReaderSupportsCloveWorktreeEncodingRejectsSymlinkedSubdirAndSkipsOversizedLine() async throws {
        // Clove worktrees live under `<repo>.clove/<branch>`: `.` and `_` must encode to `-` matching Claude Code.
        let cloveWT = tempDir.appendingPathComponent("web_app.clove/fix-auth", isDirectory: true)
        try FileManager.default.createDirectory(at: cloveWT, withIntermediateDirectories: true)
        let encoded = RexTranscriptReader.claudeProjectSubdirName(forWorkspaceRoot: cloveWT.path)
        XCTAssertFalse(encoded.contains("."), "Encoded Claude subdir must replace '.' with '-': \(encoded)")
        XCTAssertFalse(encoded.contains("_"), "Encoded Claude subdir must replace '_' with '-': \(encoded)")
        XCTAssertTrue(encoded.hasSuffix("web-app-clove-fix-auth"), encoded)

        // Symlinked `<projectSubdir>` pointing outside `~/.claude/projects` must be rejected by O_NOFOLLOW.
        let projectsRoot = tempDir.appendingPathComponent("claude-projects-sym", isDirectory: true)
        let outsideDir = tempDir.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideFile = outsideDir.appendingPathComponent("session.jsonl")
        try Data("{\"uuid\":\"x\"}\n".utf8).write(to: outsideFile)
        let symSubdir = projectsRoot.appendingPathComponent(encoded)
        try FileManager.default.createSymbolicLink(at: symSubdir, withDestinationURL: outsideDir)
        XCTAssertNil(RexTranscriptReader.openConfinedClaudeTranscript(
            candidatePath: symSubdir.appendingPathComponent("session.jsonl").path,
            workspaceRoot: cloveWT.path,
            claudeProjectsRoot: projectsRoot
        ), "Symlinked project subdir must be rejected")

        // Oversized (> 1 MB) line must be skipped without wedging subsequent lines.
        let realProjects = tempDir.appendingPathComponent("claude-projects-big", isDirectory: true)
        let realSubdir = realProjects.appendingPathComponent(encoded, isDirectory: true)
        try FileManager.default.createDirectory(at: realSubdir, withIntermediateDirectories: true)
        let bigFile = realSubdir.appendingPathComponent("big.jsonl")
        let hugeLine = Data(repeating: 0x41, count: RexTranscriptReader.maxChunkBytes + 50_000) + Data("\n".utf8)
        let goodLine = Data(#"{"uuid":"after-big","timestamp":"2026-12-15T12:00:00Z","type":"assistant","message":{"role":"assistant","content":"Recovered after oversized line"}}"#.utf8) + Data("\n".utf8)
        try (hugeLine + goodLine).write(to: bigFile)

        let reader = RexTranscriptReader(
            workspaceRoot: cloveWT.path,
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .claude,
            claudeProjectsRoot: realProjects,
            transcriptPathProvider: { bigFile.path }
        )
        _ = await reader.readUpdates() // advances past first 1 MB chunk of oversized line
        let after = await reader.readUpdates() // skips remainder of oversized line and parses goodLine!
        XCTAssertEqual(after.count, 1)
        if case .message(_, let text, _, _) = after.first?.kind {
            XCTAssertEqual(text, "Recovered after oversized line")
        } else {
            XCTFail("Expected recovered message after >1 MB line")
        }
    }

    // MARK: - RexTranscriptReader confinement, JSONL tailing, and throttled capture

    func testRexTranscriptReaderConfinesToCardProjectSubdirAndRejectsCrossProjectAndSymlinks() async throws {
        let workspace = tempDir.appendingPathComponent("my-repo", isDirectory: true)
        let otherWorkspace = tempDir.appendingPathComponent("other-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherWorkspace, withIntermediateDirectories: true)

        let projectsRoot = tempDir.appendingPathComponent("claude-projects", isDirectory: true)
        let ownSubdir = projectsRoot.appendingPathComponent(
            RexTranscriptReader.claudeProjectSubdirName(forWorkspaceRoot: workspace.path),
            isDirectory: true
        )
        let otherSubdir = projectsRoot.appendingPathComponent(
            RexTranscriptReader.claudeProjectSubdirName(forWorkspaceRoot: otherWorkspace.path),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: ownSubdir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherSubdir, withIntermediateDirectories: true)

        // Write a cross-project transcript and a symlink inside ownSubdir pointing to it.
        let otherFile = otherSubdir.appendingPathComponent("secret.jsonl")
        let line1 = #"{"uuid":"u1","timestamp":"2026-12-15T12:00:00Z","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Hello with AKIAIOSFODNN7EXAMPLE"}]}}"# + "\n"
        try Data(line1.utf8).write(to: otherFile)
        let symInOwn = ownSubdir.appendingPathComponent("escape.jsonl")
        try FileManager.default.createSymbolicLink(at: symInOwn, withDestinationURL: otherFile)

        // Cross-project path and symlink escape MUST be rejected.
        XCTAssertNil(RexTranscriptReader.openConfinedClaudeTranscript(
            candidatePath: otherFile.path, workspaceRoot: workspace.path, claudeProjectsRoot: projectsRoot
        ))
        XCTAssertNil(RexTranscriptReader.openConfinedClaudeTranscript(
            candidatePath: symInOwn.path, workspaceRoot: workspace.path, claudeProjectsRoot: projectsRoot
        ))

        // Valid own-project JSONL tails incrementally and redacts secrets.
        let ownFile = ownSubdir.appendingPathComponent("session.jsonl")
        try Data(line1.utf8).write(to: ownFile)
        let reader = RexTranscriptReader(
            workspaceRoot: workspace.path,
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .claude,
            claudeProjectsRoot: projectsRoot,
            transcriptPathProvider: { ownFile.path }
        )
        let first = await reader.readUpdates()
        XCTAssertEqual(first.count, 1)
        if case .message(let isUser, let text, _, _) = first[0].kind {
            XCTAssertFalse(isUser)
            XCTAssertFalse(text.contains("AKIAIOSFODNN7EXAMPLE"))
            XCTAssertTrue(text.contains("[REDACTED]"))
        } else {
            XCTFail("Expected message item")
        }

        // Append second line and verify incremental tail picks it up without duplicating line 1.
        let line2 = #"{"uuid":"u2","timestamp":"2026-12-15T12:00:05Z","type":"user","message":{"role":"user","content":"Follow up"}}"# + "\n"
        let fh = try FileHandle(forWritingTo: ownFile)
        try fh.seekToEnd()
        try fh.write(contentsOf: Data(line2.utf8))
        try fh.close()

        let second = await reader.readUpdates()
        XCTAssertEqual(second.count, 2)
    }

    func testRexTranscriptReaderThrottlesAndRedactsCaptureFallback() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            var clock = Date(timeIntervalSince1970: 1_700_000_000)
            func inc() { lock.withLock { count += 1 } }
            func get() -> Int { lock.withLock { count } }
            func advance(_ s: TimeInterval) { lock.withLock { clock = clock.addingTimeInterval(s) } }
            func now() -> Date { lock.withLock { clock } }
        }
        let counter = Counter()
        let reader = RexTranscriptReader(
            workspaceRoot: "/tmp/repo",
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .codex,
            captureProvider: { _, _ in
                counter.inc()
                return "\u{001B}[33mkey=ghp_1234567890abcdefghijklmnopQRSTUV\u{001B}[0m"
            },
            now: { counter.now() }
        )

        let a = await reader.readUpdates()
        let b = await reader.readUpdates() // within 2 s throttle window -> cached
        XCTAssertEqual(counter.get(), 1)
        XCTAssertEqual(a, b)
        if case .message(_, let text, _, _) = a.first?.kind {
            XCTAssertFalse(text.contains("ghp_1234567890"))
            XCTAssertTrue(text.contains("[REDACTED]"))
        } else {
            XCTFail("Expected redacted capture message")
        }

        counter.advance(2.5)
        _ = await reader.readUpdates()
        XCTAssertEqual(counter.get(), 2)
    }

    func testMateDebugReportIncludesRexDiagnosticsWithZeroSecrets() {
        var board = Board(name: "RexBoard", columns: Board.projectColumns(),
                          rex: RexWorkspaceLink(repoPath: "/tmp/repo", repoTitle: "repo"))
        board.mate = MateLink(
            threadID: "rex:block:01a2726e-b61e-7f43-9f7e-50d7a73c0001",
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_11111111111111111111111111111111",
                             sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                             windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
                             blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0001",
                             cli: .codex, worktreeKind: .none)
        )
        let ctx = MateDebug.Context(
            now: .now,
            t3Reachable: nil,
            canMessage: true,
            lastDigestCheck: nil,
            lastDigestAttempt: nil,
            mateRun: nil,
            minionRun: nil,
            rexReachable: true,
            rexRemoteControlWarning: RexClient.remoteControlWarning,
            rexTelemetryTier: "tier1",
            rexHookUpdatedAt: .now.addingTimeInterval(-12),
            codexTrustStatus: .untrusted(hint: RexHookInstaller.codexUntrustedHint),
            ghPausedUntil: .now.addingTimeInterval(600)
        )
        let text = MateDebug.report(board: board, chatItems: [], context: ctx)
        XCTAssertTrue(text.contains("Rex reachable: yes · tier: tier1"))
        XCTAssertTrue(text.contains("Rex Remote Control:"))
        XCTAssertTrue(text.contains("Codex /hooks trust: untrusted"))
        XCTAssertTrue(text.contains("GitHub gh backoff until:"))
    }
}
