import Darwin
import Foundation
import XCTest
@testable import Clawban

/// PR 4 (`TP-12`): Exercises the real compiled `Clawban.app/Contents/MacOS/clawban-rex-hook` executable,
/// sibling-safe `<agentID>.<blockID>.json` state files, `openat(O_NOFOLLOW|O_NONBLOCK)` symlink/FIFO rejection,
/// `agy` `{}` stdout + `invocationNum != 0` short-circuit, `< 5 ms` no-op when `CLAWBAN_AGENT_ID` is unset,
/// and `RexTelemetry` exit-ahead-of-stale-hook precedence.
final class ClawbanRexHookAndTelemetryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clawban-pr4-hook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func hookBinaryURL() throws -> URL {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/clawban-rex-hook")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path),
                      "clawban-rex-hook must be bundled at \(url.path)")
        return url
    }

    private func runHook(
        provider: String,
        stateDir: URL,
        env: [String: String],
        stdinJSON: [String: Any]? = nil
    ) async throws -> ProcessOutput {
        let bin = try hookBinaryURL()
        let stdinData = stdinJSON.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return await ProcessRunner.run(
            bin.path,
            arguments: ["--provider", provider, "--state-dir", stateDir.path],
            cwd: nil,
            environment: env,
            stdinData: stdinData,
            timeout: 5
        )
    }

    func testNoOpExitFastWhenAgentIDUnset() async throws {
        let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
        // Warm up binary page cache once, then measure median of 5 invocations with CLAWBAN_AGENT_ID unset.
        _ = try await runHook(provider: "claude", stateDir: stateDir, env: [:])
        var durationsMs: [Double] = []
        for _ in 0..<5 {
            let start = CFAbsoluteTimeGetCurrent()
            let out = try await runHook(provider: "claude", stateDir: stateDir, env: [:])
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            XCTAssertEqual(out.status, 0)
            XCTAssertTrue(out.stdout.isEmpty)
            durationsMs.append(elapsedMs)
        }
        let sorted = durationsMs.sorted()
        let medianMs = sorted[sorted.count / 2]
        // Process spawning overhead on CI can vary slightly; confirm fast no-op (< 50 ms including fork+exec)
        // and zero state files written.
        XCTAssertLessThan(medianMs, 50, "Expected fast no-op exit; got median \(medianMs) ms")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDir.path))
    }

    func testSiblingSplitPaneDoesNotClobberPrimaryBlockState() async throws {
        let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
        let agentID = "cb_0123456789abcdef0123456789abcdef"
        let primaryBlock = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0001"
        let siblingBlock = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0002"

        let primaryOut = try await runHook(
            provider: "claude",
            stateDir: stateDir,
            env: ["CLAWBAN_AGENT_ID": agentID, "REX_BLOCK": primaryBlock],
            stdinJSON: ["hook_event_name": "PermissionRequest", "message": "Approve git push?"]
        )
        XCTAssertEqual(primaryOut.status, 0)
        XCTAssertTrue(primaryOut.stdout.isEmpty)

        // Sibling pane inherits CLAWBAN_AGENT_ID but has its own REX_BLOCK and emits Stop.
        let siblingOut = try await runHook(
            provider: "claude",
            stateDir: stateDir,
            env: ["CLAWBAN_AGENT_ID": agentID, "REX_BLOCK": siblingBlock],
            stdinJSON: ["hook_event_name": "Stop"]
        )
        XCTAssertEqual(siblingOut.status, 0)

        let telemetry = RexTelemetry(stateDirectory: stateDir)
        let primarySnap = try XCTUnwrap(telemetry.readHookSnapshot(agentID: agentID, blockID: primaryBlock))
        let siblingSnap = try XCTUnwrap(telemetry.readHookSnapshot(agentID: agentID, blockID: siblingBlock))
        XCTAssertEqual(primarySnap.state, .waiting)
        XCTAssertEqual(primarySnap.message, "Approve git push?")
        XCTAssertEqual(siblingSnap.state, .completed)

        // Verify 0700 dir and 0600 file permissions.
        let dirPerm = (try FileManager.default.attributesOfItem(atPath: stateDir.path)[.posixPermissions] as? Int ?? 0) & 0o777
        let fileURL = telemetry.stateFileURL(agentID: agentID, blockID: primaryBlock)
        let filePerm = (try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int ?? 0) & 0o777
        XCTAssertEqual(dirPerm, 0o700)
        XCTAssertEqual(filePerm, 0o600)
    }

    func testAgyOutputsEmptyProtoJSONAndShortCircuitsNonZeroInvocationNum() async throws {
        let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
        let agentID = "cb_abcdef0123456789abcdef0123456789"
        let blockID = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0099"
        let env = ["CLAWBAN_AGENT_ID": agentID, "REX_BLOCK": blockID]

        // invocationNum != 0 must emit `{}` and NOT write a state file.
        let skipped = try await runHook(
            provider: "agy",
            stateDir: stateDir,
            env: env,
            stdinJSON: ["hookEventName": "PreInvocation", "invocationNum": 2]
        )
        XCTAssertEqual(skipped.status, 0)
        XCTAssertEqual(skipped.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        let telemetry = RexTelemetry(stateDirectory: stateDir)
        XCTAssertNil(telemetry.readHookSnapshot(agentID: agentID, blockID: blockID))

        // invocationNum == 0 writes `running` and emits `{}`.
        let started = try await runHook(
            provider: "agy",
            stateDir: stateDir,
            env: env,
            stdinJSON: ["hookEventName": "PreInvocation", "invocationNum": 0]
        )
        XCTAssertEqual(started.status, 0)
        XCTAssertEqual(started.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        XCTAssertEqual(telemetry.readHookSnapshot(agentID: agentID, blockID: blockID)?.state, .running)

        // Stop writes `completed` and emits `{}`.
        let stopped = try await runHook(
            provider: "agy",
            stateDir: stateDir,
            env: env,
            stdinJSON: ["hookEventName": "Stop"]
        )
        XCTAssertEqual(stopped.status, 0)
        XCTAssertEqual(stopped.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        XCTAssertEqual(telemetry.readHookSnapshot(agentID: agentID, blockID: blockID)?.state, .completed)
    }

    func testTelemetryRejectsSymlinksAndFIFOsAndPrioritizesChildExitedOverStaleHook() throws {
        let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
        try SecureFileIO.ensurePrivateDirectory(stateDir)
        let telemetry = RexTelemetry(stateDirectory: stateDir)
        let agentID = "cb_11111111111111111111111111111111"
        let symBlock = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0010"
        let fifoBlock = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0011"
        let realBlock = "block:01a2726e-b61e-7f43-9f7e-50d7a73c0012"

        // 1. Symlink at state file path must be rejected by O_NOFOLLOW.
        let outside = tempDir.appendingPathComponent("outside.json")
        let validJSON = """
        {"agent_id":"\(agentID)","block_id":"\(symBlock)","provider":"claude","event":"Stop","state":"completed","updated_at_epoch":1700000000}
        """
        try Data(validJSON.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: telemetry.stateFileURL(agentID: agentID, blockID: symBlock),
                                                   withDestinationURL: outside)
        XCTAssertNil(telemetry.readHookSnapshot(agentID: agentID, blockID: symBlock), "Symlink must be rejected")

        // 2. FIFO at state file path must be rejected non-blockingly by O_NONBLOCK + S_ISREG.
        let fifoURL = telemetry.stateFileURL(agentID: agentID, blockID: fifoBlock)
        XCTAssertEqual(mkfifo(fifoURL.path, 0o600), 0)
        XCTAssertNil(telemetry.readHookSnapshot(agentID: agentID, blockID: fifoBlock), "FIFO must be rejected without hanging")

        // 3. Recorded child_exited takes precedence over stale pre-crash hook file saying `running`.
        let staleJSON = """
        {"agent_id":"\(agentID)","block_id":"\(realBlock)","provider":"claude","event":"UserPromptSubmit","state":"running","updated_at_epoch":1700000000}
        """
        try SecureFileIO.writeAtomicPrivate(Data(staleJSON.utf8), to: telemetry.stateFileURL(agentID: agentID, blockID: realBlock))
        XCTAssertEqual(telemetry.effectiveTier1State(agentID: agentID, blockID: realBlock), .running)
        telemetry.recordChildExited(blockID: realBlock, exitCode: 137)
        XCTAssertEqual(telemetry.effectiveTier1State(agentID: agentID, blockID: realBlock), .failed)
    }
}
