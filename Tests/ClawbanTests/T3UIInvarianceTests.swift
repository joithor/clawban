import XCTest
@testable import Clawban

final class T3UIInvarianceTests: XCTestCase {
    func testZeroSubprocessProbesWhenRexDisabled() async {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var called = false
            func mark() { lock.withLock { called = true } }
            var wasCalled: Bool { lock.withLock { called } }
        }
        let flag = Flag()

        let result = await RexReadinessSnapshot.probeIfEnabled(
            rexEnabled: false,
            runner: { _, _, _, _, _, _ in
                flag.mark()
                return ProcessOutput(status: 0, stdout: "", stderr: "")
            },
            locateRex: { flag.mark(); return "/usr/local/bin/rex" },
            locateClove: { flag.mark(); return "/usr/local/bin/clove" },
            locateCLI: { _ in flag.mark(); return "/usr/local/bin/claude" }
        )

        XCTAssertNil(result)
        XCTAssertFalse(flag.wasCalled, "When rexEnabled == false, zero binary locates or subprocess probes may execute (D1).")
    }

    func testReadinessProbesAllFiveItemsAndSurfacesCodexUntrustedHint() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rex-ready-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let hookPaths = RexHookInstaller.ConfigPaths(
            claudeSettings: tmp.appendingPathComponent(".claude/settings.json"),
            codexHooks: tmp.appendingPathComponent(".codex/hooks.json"),
            codexConfigTOML: tmp.appendingPathComponent(".codex/config.toml"),
            agyHooks: tmp.appendingPathComponent(".gemini/config/hooks.json")
        )
        try RexHookInstaller.install(for: .codex, hookBinaryPath: "/Applications/Clawban.app/Contents/MacOS/clawban-rex-hook", paths: hookPaths)

        let snapshot = await RexReadinessSnapshot.probeIfEnabled(
            rexEnabled: true,
            runner: { exe, args, _, _, _, _ in
                if exe.hasSuffix("/rex"), args == ["version", "--json"] {
                    return ProcessOutput(status: 0, stdout: #"{"rex_version":"1.0.2-preview.2","api_revision":37}"#, stderr: "")
                }
                if exe.hasSuffix("/rex"), args == ["--autostart=false", "ls", "--json"] {
                    return ProcessOutput(status: 0, stdout: #"{"sessions":[{"session_id":"session:abcd","label":"clawban-app"}]}"#, stderr: "")
                }
                if exe.hasSuffix("/rex"), args == ["--autostart=false", "client", "ls", "--json"] {
                    return ProcessOutput(status: 0, stdout: #"{"clients":[]}"#, stderr: "")
                }
                if exe.hasSuffix("/clove"), args == ["--version"] {
                    return ProcessOutput(status: 0, stdout: "clove 0.1.48", stderr: "")
                }
                return ProcessOutput(status: 1, stdout: "", stderr: "unexpected")
            },
            locateRex: { "/usr/local/bin/rex" },
            locateClove: { "/usr/local/bin/clove" },
            locateCLI: { cli in cli == .claude || cli == .codex ? "/usr/local/bin/\(cli.rawValue)" : nil },
            hookPaths: hookPaths
        )

        let r = try XCTUnwrap(snapshot)
        XCTAssertEqual(r.rexCLI, .ok("v1.0.2-preview.2 (API rev 37)"))
        if case .warning(let serverMsg) = r.rexServer {
            XCTAssertTrue(serverMsg.contains("Enable Remote Control"))
        } else {
            XCTFail("Expected Remote Control warning when no app client is connected; got \(r.rexServer)")
        }
        XCTAssertEqual(r.clove, .ok("v0.1.48"))
        XCTAssertEqual(r.codexTrust, .untrusted(hint: RexHookInstaller.codexUntrustedHint))
        XCTAssertEqual(r.hooksInstalled[.codex], true)
        XCTAssertEqual(r.hooksInstalled[.claude], false)
        XCTAssertGreaterThan(r.probeCount, 0)
    }

    func testT3BoardSettingsHideRexUIWhenRexDisabled() {
        var t3Board = Board(name: "Core", columns: Board.personalColumns())
        t3Board.t3 = T3Link(projectID: "p1", projectTitle: "Core", workspaceRoot: "/tmp/core")

        XCTAssertFalse(BoardSettingsLogic.showsRexUI(rexEnabled: false, existing: t3Board, prefill: nil))
        XCTAssertFalse(BoardSettingsLogic.showsRexUI(rexEnabled: false, existing: nil, prefill: nil))
        XCTAssertTrue(BoardSettingsLogic.showsRexUI(rexEnabled: true, existing: t3Board, prefill: nil))

        // Settle toggle copy matches runtime cleanly.
        XCTAssertEqual(
            BoardSettingsLogic.settleToggleTitle(runtime: .t3, showsRexUI: false),
            "Settle T3 threads when cards move to Done"
        )
        XCTAssertEqual(
            BoardSettingsLogic.settleToggleTitle(runtime: .t3, showsRexUI: true),
            "Settle T3 threads when cards move to Done"
        )
        XCTAssertEqual(
            BoardSettingsLogic.settleToggleTitle(runtime: .rex, showsRexUI: true),
            "Settle Rex panes when cards move to Done"
        )
    }

    func testT3SectionCollapseAndMissingModelsWarningGating() {
        // When T3 is installed (T3-only or mixed Mac): never collapse T3 section, keep missing-models warning behavior.
        XCTAssertFalse(RexSettingsSection.shouldCollapseT3Section(t3Installed: true, rexEnabled: false))
        XCTAssertFalse(RexSettingsSection.shouldCollapseT3Section(t3Installed: true, rexEnabled: true))
        XCTAssertTrue(ModelSettingsSection.showsMissingT3ModelsWarning(providersEmpty: true, t3Installed: true, rexEnabled: false))
        XCTAssertTrue(ModelSettingsSection.showsMissingT3ModelsWarning(providersEmpty: true, t3Installed: true, rexEnabled: true))

        // When T3 is NOT installed and Rex IS enabled (Rex-only Mac): collapse T3 section and hide T3 warning.
        XCTAssertTrue(RexSettingsSection.shouldCollapseT3Section(t3Installed: false, rexEnabled: true))
        XCTAssertFalse(ModelSettingsSection.showsMissingT3ModelsWarning(providersEmpty: true, t3Installed: false, rexEnabled: true))

        // When T3 is NOT installed and Rex is disabled: keep default T3 warning so T3-only users see setup guidance.
        XCTAssertFalse(RexSettingsSection.shouldCollapseT3Section(t3Installed: false, rexEnabled: false))
        XCTAssertTrue(ModelSettingsSection.showsMissingT3ModelsWarning(providersEmpty: true, t3Installed: false, rexEnabled: false))
    }
}
