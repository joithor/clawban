import Foundation
import XCTest
@testable import Clawban

/// PR 4 (`TP-13`): Verifies `RexHookInstaller` install & uninstall across exact live-verified schemas for
/// Claude (`~/.claude/settings.json`), Codex (PascalCase `~/.codex/hooks.json` + `~/.codex/config.toml` trust check),
/// and Antigravity (top-level `"clawban:rex"` group in `~/.gemini/config/hooks.json`), including `O_NOFOLLOW`,
/// `0600` target & backup modes, single-quoted binary path, and zero collateral edits to existing `agentic-workflow` hooks.
final class RexHookInstallerSchemaTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clawban-pr4-installer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makePaths() -> RexHookInstaller.ConfigPaths {
        RexHookInstaller.ConfigPaths.default(home: tempDir)
    }

    func testClaudeInstallAndUninstallPreservesAgenticWorkflowHooksAnd0600Modes() throws {
        let paths = makePaths()
        try FileManager.default.createDirectory(at: paths.claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "theme": "dark",
            "hooks": [
                "Stop": [
                    ["matcher": "", "hooks": [["type": "command", "command": "/Users/joi/.agentic-workflow/hook.sh"]]],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted]).write(to: paths.claudeSettings)

        let hookBin = "/Applications/My Clawban.app/Contents/MacOS/clawban-rex-hook"
        try RexHookInstaller.install(for: .claude, hookBinaryPath: hookBin, paths: paths)
        XCTAssertTrue(RexHookInstaller.isInstalled(for: .claude, paths: paths))

        // Target & backup both have mode 0600.
        let targetMode = (try FileManager.default.attributesOfItem(atPath: paths.claudeSettings.path)[.posixPermissions] as? Int ?? 0) & 0o777
        let backupURL = paths.claudeSettings.appendingPathExtension("clawban.bak")
        let backupMode = (try FileManager.default.attributesOfItem(atPath: backupURL.path)[.posixPermissions] as? Int ?? 0) & 0o777
        XCTAssertEqual(targetMode, 0o600)
        XCTAssertEqual(backupMode, 0o600)

        let installed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.claudeSettings)) as? [String: Any])
        XCTAssertEqual(installed["theme"] as? String, "dark")
        let hooks = try XCTUnwrap(installed["hooks"] as? [String: Any])
        let stopGroups = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])
        XCTAssertEqual(stopGroups.count, 2, "Must preserve existing agentic-workflow hook alongside Clawban hook")
        let commands = stopGroups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
        XCTAssertTrue(commands.contains("/Users/joi/.agentic-workflow/hook.sh"))
        XCTAssertTrue(commands.contains("'\(hookBin)' --provider claude"))

        // Idempotent re-install does not duplicate entries.
        try RexHookInstaller.install(for: .claude, hookBinaryPath: hookBin, paths: paths)
        let reinstalled = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.claudeSettings)) as? [String: Any])
        let stopAfter = try XCTUnwrap((reinstalled["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        XCTAssertEqual(stopAfter.count, 2)

        // Uninstall removes ONLY clawban-rex-hook entries and keeps agentic-workflow intact.
        try RexHookInstaller.uninstall(for: .claude, paths: paths)
        XCTAssertFalse(RexHookInstaller.isInstalled(for: .claude, paths: paths))
        let afterUninstall = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.claudeSettings)) as? [String: Any])
        let remainingStop = try XCTUnwrap((afterUninstall["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        XCTAssertEqual(remainingStop.count, 1)
        let remainingCmd = (remainingStop[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String
        XCTAssertEqual(remainingCmd, "/Users/joi/.agentic-workflow/hook.sh")
    }

    func testCodexPascalCaseSchemaAndConfigTOMLTrustDetection() throws {
        let paths = makePaths()
        try RexHookInstaller.install(for: .codex, hookBinaryPath: "/Applications/Clawban.app/Contents/MacOS/clawban-rex-hook", paths: paths)
        XCTAssertTrue(RexHookInstaller.isInstalled(for: .codex, paths: paths))

        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.codexHooks)) as? [String: Any])
        let hooks = try XCTUnwrap(obj["hooks"] as? [String: Any])
        XCTAssertNotNil(hooks["UserPromptSubmit"])
        XCTAssertNotNil(hooks["PermissionRequest"])
        XCTAssertNotNil(hooks["Stop"])

        // Without config.toml trust entries, codexTrustStatus returns `.untrusted` with exact hint.
        XCTAssertEqual(RexHookInstaller.codexTrustStatus(paths: paths),
                       .untrusted(hint: RexHookInstaller.codexUntrustedHint))

        // Add real Codex `trusted_hash = "sha256:..."` entries -> `.trusted`.
        let absPath = TrustedBinaryLocator.canonicalPath(paths.codexHooks.path) ?? paths.codexHooks.path
        let toml = """
        [hooks.state."\(absPath):user_prompt_submit:0:0"]
        trusted_hash = "sha256:abcdef0123456789" # live codex format

        [hooks.state."\(absPath):permission_request:0:0"]
        trusted_hash = "sha256:1234567890abcdef"

        [hooks.state."\(absPath):stop:0:0"]
        trusted_hash = "sha256:fedcba9876543210"
        """
        try Data(toml.utf8).write(to: paths.codexConfigTOML)
        XCTAssertEqual(RexHookInstaller.codexTrustStatus(paths: paths), .trusted)

        // Explicit `enabled = false` alongside `trusted_hash` must still report `.untrusted`.
        let disabledToml = toml + "\nenabled = false\n"
        try Data(disabledToml.utf8).write(to: paths.codexConfigTOML)
        XCTAssertEqual(RexHookInstaller.codexTrustStatus(paths: paths),
                       .untrusted(hint: RexHookInstaller.codexUntrustedHint))
    }

    func testAgyTopLevelNamedGroupSchemaPreservesOtherGroupsAndRejectsSymlinks() throws {
        let paths = makePaths()
        try FileManager.default.createDirectory(at: paths.agyHooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "agentic-workflow:guard": [
                "PreInvocation": [["type": "command", "command": "/usr/local/bin/aw-guard"]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: existing).write(to: paths.agyHooks)

        try RexHookInstaller.install(for: .agy, hookBinaryPath: "/Applications/Clawban.app/Contents/MacOS/clawban-rex-hook", paths: paths)
        XCTAssertTrue(RexHookInstaller.isInstalled(for: .agy, paths: paths))

        let installed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.agyHooks)) as? [String: Any])
        XCTAssertNotNil(installed["agentic-workflow:guard"])
        let clawbanGroup = try XCTUnwrap(installed["clawban:rex"] as? [String: Any])
        XCTAssertNotNil(clawbanGroup["PreInvocation"] as? [[String: Any]])
        XCTAssertNotNil(clawbanGroup["Stop"] as? [[String: Any]])

        try RexHookInstaller.uninstall(for: .agy, paths: paths)
        XCTAssertFalse(RexHookInstaller.isInstalled(for: .agy, paths: paths))
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.agyHooks)) as? [String: Any])
        XCTAssertNotNil(after["agentic-workflow:guard"])
        XCTAssertNil(after["clawban:rex"])

        // Symlink at target path must be refused (`O_NOFOLLOW`).
        let symlinkTarget = tempDir.appendingPathComponent("real-target.json")
        try Data("{}".utf8).write(to: symlinkTarget)
        try FileManager.default.removeItem(at: paths.agyHooks)
        try FileManager.default.createSymbolicLink(at: paths.agyHooks, withDestinationURL: symlinkTarget)
        XCTAssertThrowsError(try RexHookInstaller.install(for: .agy, paths: paths))
    }
}
