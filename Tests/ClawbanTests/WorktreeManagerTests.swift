import Foundation
import XCTest
@testable import Clawban

/// Verifies `TP-7`: unified ref validator, `-C <repo>` / `--no-setup` / `--no-teardown` / `--` args,
/// existing-branch collision suffix, forked-clone handling, dirty-worktree refusal, and SIGTERM->SIGKILL timeout.
final class WorktreeManagerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-wt-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testUnifiedRefValidatorRejectsUnsafeRefs() {
        XCTAssertTrue(WorktreeManager.isValidRef("main"))
        XCTAssertTrue(WorktreeManager.isValidRef("clawban/eng-412-fix-timeout"))
        XCTAssertTrue(WorktreeManager.isValidRef("feat/rex_runtime.v1"))

        XCTAssertFalse(WorktreeManager.isValidRef(""))
        XCTAssertFalse(WorktreeManager.isValidRef("-flag"))
        XCTAssertFalse(WorktreeManager.isValidRef("--exec=evil"))
        XCTAssertFalse(WorktreeManager.isValidRef("a..b"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat/@{1}"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat//bar"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat/foo.lock"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat/.hidden"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat/trailing/"))
        XCTAssertFalse(WorktreeManager.isValidRef("feat/trailing."))
        XCTAssertFalse(WorktreeManager.isValidRef("bad space"))
        XCTAssertFalse(WorktreeManager.isValidRef("main\n"), "Trailing newline must be rejected")
        XCTAssertFalse(WorktreeManager.isValidRef(String(repeating: "a", count: 121)))
    }

    func testCloveCreateArgsBranchCollisionRetryAndForkRefusal() async throws {
        final class CallLog: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls: [[String]] = []
            func append(_ args: [String]) { lock.withLock { _calls.append(args) } }
            var calls: [[String]] { lock.withLock { _calls } }
        }
        let log = CallLog()

        let created = try await WorktreeManager.create(
            repoRoot: tempDir.path,
            branch: "clawban/task-1",
            baseBranch: "main",
            useClove: true,
            approveCloveSteps: false,
            cloveInitialized: true,
            clovePath: "/opt/homebrew/bin/clove",
            gitPath: "/usr/bin/git",
            suffixGenerator: { "ab12" },
            runner: { _, args, _, _, _, _ in
                log.append(args)
                if log.calls.count == 1 {
                    return ProcessOutput(status: 1, stdout: "", stderr: "error: branch 'clawban/task-1' already exists")
                }
                return ProcessOutput(status: 0, stdout: #"{"path":"/tmp/repo.clove/task-1-ab12"}"#, stderr: "")
            }
        )

        XCTAssertEqual(created.kind, .clove)
        XCTAssertEqual(created.branch, "clawban/task-1-ab12")
        XCTAssertEqual(created.path, "/tmp/repo.clove/task-1-ab12")
        XCTAssertEqual(log.calls.count, 2)
        XCTAssertTrue(log.calls[0].contains("-C"))
        XCTAssertTrue(log.calls[0].contains("--no-setup"))
        XCTAssertTrue(log.calls[1].contains("clawban/task-1-ab12"))

        // Remove with dirty check passing -> Clove reports forked clone -> WorktreeError.forkedClone
        let removeLog = CallLog()
        do {
            try await WorktreeManager.remove(
                repoRoot: tempDir.path,
                worktreePath: "/tmp/repo.clove/task-1-ab12",
                kind: .clove,
                approveCloveSteps: false,
                force: false,
                keepForks: false,
                clovePath: "/opt/homebrew/bin/clove",
                gitPath: "/usr/bin/git",
                runner: { exe, args, _, _, _, _ in
                    removeLog.append(args)
                    if exe.hasSuffix("git") {
                        return ProcessOutput(status: 0, stdout: "", stderr: "") // clean
                    }
                    return ProcessOutput(status: 1, stdout: "", stderr: "Clone has dependent forks; pass --keep-forks")
                }
            )
            XCTFail("Expected forkedClone error")
        } catch let err as WorktreeManager.WorktreeError {
            if case .forkedClone = err {} else { XCTFail("Expected forkedClone, got \(err)") }
        }
        let cloveRmArgs = try XCTUnwrap(removeLog.calls.last)
        XCTAssertTrue(cloveRmArgs.contains("--no-teardown"))
        XCTAssertTrue(cloveRmArgs.contains("--"))
    }

    func testRealGitWorktreeCreateDirtyRefusalAndForceRemove() async throws {
        let repo = tempDir.appendingPathComponent("real-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        func git(_ args: [String]) async {
            let out = await ProcessRunner.run("/usr/bin/git", arguments: ["-C", repo.path] + args, timeout: 10)
            XCTAssertEqual(out.status, 0, "git \(args) failed: \(out.stderr)")
        }
        await git(["init", "-b", "main", "-q"])
        await git(["config", "user.email", "test@example.com"])
        await git(["config", "user.name", "Test"])
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        await git(["add", "README.md"])
        await git(["commit", "-m", "init", "-q"])

        let created = try await WorktreeManager.create(
            repoRoot: repo.path,
            branch: "clawban/wt-test",
            baseBranch: "main",
            useClove: false,
            gitPath: "/usr/bin/git"
        )
        XCTAssertEqual(created.kind, .git)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))

        // Dirty the worktree -> non-forced remove must refuse.
        try "dirty\n".write(to: URL(fileURLWithPath: created.path).appendingPathComponent("dirty.txt"),
                           atomically: true, encoding: .utf8)
        do {
            try await WorktreeManager.remove(repoRoot: repo.path, worktreePath: created.path, kind: .git,
                                             force: false, gitPath: "/usr/bin/git")
            XCTFail("Dirty worktree must be refused when force == false")
        } catch let err as WorktreeManager.WorktreeError {
            if case .dirtyWorktree = err {} else { XCTFail("Expected dirtyWorktree, got \(err)") }
        }

        // Forced remove succeeds.
        try await WorktreeManager.remove(repoRoot: repo.path, worktreePath: created.path, kind: .git,
                                         force: true, gitPath: "/usr/bin/git")
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
    }

    func testProcessRunnerSIGTERMToSIGKILLTimeout() async {
        // Trap TERM so SIGKILL fallback is exercised cleanly and returns promptly (< 2s) without waiting on sleep.
        let start = Date()
        let out = await ProcessRunner.run("/bin/sh",
                                          arguments: ["-c", "trap '' TERM; sleep 10"],
                                          timeout: 0.2,
                                          killGrace: 0.2)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(out.timedOut)
        XCTAssertEqual(out.status, -1)
        XCTAssertLessThan(elapsed, 2.0, "SIGKILL timeout must not hang waiting on orphaned child pipes")
    }
}
