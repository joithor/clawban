import Darwin
import Foundation
import XCTest
@testable import Clawban

/// Verifies `TP-5`: `TrustedBinaryLocator` rejects relative paths, group/world-writable targets or parent dirs,
/// and `api_revision < 37`; accepts `uid == 0` (`/usr/bin/git`) and symlinks resolving into trusted dirs; parses `rex version --json`.
final class TrustedBinaryLocatorTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-bin-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeExec(in dir: URL, name: String, mode: Int16 = 0o700) throws -> URL {
        let file = dir.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(file.path, mode_t(mode)), 0)
        return file
    }

    func testAcceptsRootOwnedGitAndTrustedSymlink() throws {
        // `/usr/bin/git` is root-owned (uid 0) and non-world-writable.
        let git = TrustedBinaryLocator.locateGit()
        XCTAssertNotNil(git)
        XCTAssertTrue(git?.hasPrefix("/") == true)

        // Symlink inside a trusted dir pointing to a safe executable in a safe dir succeeds.
        let binDir = tempDir.appendingPathComponent("bin", isDirectory: true)
        let realDir = tempDir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let realExe = try makeExec(in: realDir, name: "tool-real", mode: 0o755)
        let link = binDir.appendingPathComponent("mytool")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: realExe.path)

        let found = TrustedBinaryLocator.locate("mytool", trustedDirectories: [binDir.path])
        XCTAssertEqual(found, TrustedBinaryLocator.canonicalPath(realExe.path))
    }

    func testRejectsRelativePathAndWritableTargetOrParent() throws {
        XCTAssertNil(TrustedBinaryLocator.validatedExecutable(at: "bin/rex"))
        XCTAssertNil(TrustedBinaryLocator.locate("rex", trustedDirectories: ["./relative/bin"]))

        // Group/world-writable executable -> rejected
        let safeDir = tempDir.appendingPathComponent("safe", isDirectory: true)
        try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let writableBin = try makeExec(in: safeDir, name: "bad-bin", mode: 0o777)
        XCTAssertNil(TrustedBinaryLocator.validatedExecutable(at: writableBin.path))
        XCTAssertEqual(chmod(writableBin.path, 0o775), 0)
        XCTAssertNil(TrustedBinaryLocator.validatedExecutable(at: writableBin.path))

        // Group/world-writable parent directory -> rejected even if binary is 0700
        let writableDir = tempDir.appendingPathComponent("writable-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: writableDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(chmod(writableDir.path, 0o777), 0)
        let innerBin = try makeExec(in: writableDir, name: "good-bin", mode: 0o700)
        XCTAssertNil(TrustedBinaryLocator.validatedExecutable(at: innerBin.path))
    }

    func testParsesRexVersionJSONAndEnforcesMinimumAPIRevision() throws {
        let okJSON = Data(#"{"rex_version":"1.0.2-preview.2","api_revision":37}"#.utf8)
        let info = try TrustedBinaryLocator.parseRexVersionJSON(okJSON)
        XCTAssertEqual(info.version, "1.0.2-preview.2")
        XCTAssertEqual(info.apiRevision, 37)

        let oldJSON = Data(#"{"rex_version":"1.0.0","api_revision":36}"#.utf8)
        XCTAssertThrowsError(try TrustedBinaryLocator.parseRexVersionJSON(oldJSON))

        XCTAssertEqual(try TrustedBinaryLocator.parseCloveVersion("clove 0.1.48\n"), "0.1.48")
        XCTAssertThrowsError(try TrustedBinaryLocator.parseCloveVersion("clove 0.1.47\n"))
    }

    func testRexServerAppFallbackPathLocatedWhenNotInTrustedDirs() throws {
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        let fallbackPath = TrustedBinaryLocator.rexServerAppFallbackPath(home: fakeHome.path)
        let fallbackURL = URL(fileURLWithPath: fallbackPath)
        try FileManager.default.createDirectory(at: fallbackURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        _ = try makeExec(in: fallbackURL.deletingLastPathComponent(), name: "rex", mode: 0o755)
        XCTAssertEqual(chmod(fallbackURL.deletingLastPathComponent().path, 0o755), 0)

        let located = TrustedBinaryLocator.locateRex(trustedDirectories: [], home: fakeHome.path)
        XCTAssertEqual(located, TrustedBinaryLocator.canonicalPath(fallbackPath))
    }
}
