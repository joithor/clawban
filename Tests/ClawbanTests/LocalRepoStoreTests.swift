import Foundation
import XCTest
@testable import Clawban

/// Verifies `TP-6`: `LocalRepoDefaults` `UserDefaults` persistence, `realpath` symlink deduplication,
/// `clove repos --json` parsing, and refusal of non-git folders.
final class LocalRepoStoreTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-repos-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "clawban-repos-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func initGitRepo(named name: String) throws -> URL {
        let dir = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path, "init", "-b", "main", "-q"]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return dir
    }

    func testPersistenceSymlinkDeduplicationAndNonGitRefusal() throws {
        // Non-git folder must be refused.
        let plainDir = tempDir.appendingPathComponent("not-a-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try LocalRepoDefaults.register(folderPath: plainDir.path, defaults: defaults))

        // Real git repo + symlink to the same repo must deduplicate via realpath.
        let repoDir = try initGitRepo(named: "sample-app")
        let linkDir = tempDir.appendingPathComponent("sample-link")
        try FileManager.default.createSymbolicLink(atPath: linkDir.path, withDestinationPath: repoDir.path)

        let first = try LocalRepoDefaults.register(folderPath: repoDir.path, defaults: defaults,
                                                   detectDefaultBranch: { _ in "main" })
        let second = try LocalRepoDefaults.register(folderPath: linkDir.path, defaults: defaults,
                                                    cloveRepos: [first.repoPath],
                                                    detectDefaultBranch: { _ in "main" })

        XCTAssertEqual(first.repoPath, second.repoPath)
        XCTAssertEqual(second.isCloveInitialized, true)

        let loaded = LocalRepoDefaults.load(defaults: defaults)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.title, "sample-app")
        XCTAssertEqual(loaded.first?.defaultBranch, "main")
        XCTAssertEqual(loaded.first?.isCloveInitialized, true)
    }

    func testCloveReposJSONParsing() {
        let arrayOfStrings = Data(#"["/tmp/a", "/tmp/b"]"#.utf8)
        XCTAssertEqual(LocalRepoDefaults.parseCloveReposJSON(arrayOfStrings).count, 2)

        let arrayOfObjects = Data(#"[{"path":"/tmp/x"},{"repo_path":"/tmp/y"}]"#.utf8)
        XCTAssertEqual(LocalRepoDefaults.parseCloveReposJSON(arrayOfObjects).count, 2)

        let wrapped = Data(#"{"repos":[{"root":"/tmp/z"}]}"#.utf8)
        XCTAssertEqual(LocalRepoDefaults.parseCloveReposJSON(wrapped).count, 1)

        XCTAssertTrue(LocalRepoDefaults.parseCloveReposJSON(Data("[]".utf8)).isEmpty)
    }
}
