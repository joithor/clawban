import XCTest
@testable import Clawban

final class CloveTests: XCTestCase {
    private let t3codeFile = """
        {
          "$schema": "https://t3.codes/schema/t3.json",
          "iconPath": "assets/dev/icon.png",
          "scripts": [
            {
              "name": "Setup Worktree",
              "command": "node scripts/setup-worktree.ts",
              "runOnWorktreeCreate": true
            }
          ]
        }

        """

    func testLayout() {
        XCTAssertEqual(Clove.layout(of: nil), .none)
        XCTAssertEqual(Clove.layout(of: t3codeFile), .none)
        XCTAssertEqual(Clove.layout(of: "not json"), .invalid)
        XCTAssertEqual(Clove.layout(of: "[1]"), .invalid)
        XCTAssertEqual(Clove.layout(of: #"{"worktreeLayout": {"create": "  clove new x"}}"#), .clove)
        XCTAssertEqual(Clove.layout(of: #"{"worktreeLayout": {"create": "./scripts/layout.sh"}}"#), .other)
        XCTAssertEqual(Clove.layout(of: #"{"worktreeLayout": {"create": "cloverleaf"}}"#), .other)
    }

    func testEnablingANewFile() throws {
        let text = try Clove.enabling(nil)
        XCTAssertEqual(Clove.layout(of: text), .clove)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let layout = try XCTUnwrap(object["worktreeLayout"] as? [String: String])
        XCTAssertEqual(layout["create"], Clove.createCommand)
        XCTAssertEqual(layout["remove"], Clove.removeCommand)
        XCTAssertEqual(object["$schema"] as? String, Clove.schemaURL)
        XCTAssertNil(try Clove.disabling(text), "a file left with only $schema goes")
    }

    func testEnablingKeepsTheRestOfTheFileAsWritten() throws {
        let text = try Clove.enabling(t3codeFile)
        XCTAssertEqual(Clove.layout(of: text), .clove)
        let before = t3codeFile.components(separatedBy: "\n")
        XCTAssertTrue(text.hasPrefix(before.prefix(10).joined(separator: "\n")), "existing members unchanged: \(text)")
        XCTAssertTrue(text.contains("  ],\n  \"worktreeLayout\": {\n    \"create\": \"clove new"), text)
        XCTAssertTrue(text.hasSuffix("  }\n}\n"), text)
        XCTAssertEqual(try Clove.enabling(text), text, "enabling twice changes nothing")
        XCTAssertEqual(try Clove.disabling(text), t3codeFile, "disabling restores the file byte for byte")
    }

    func testIndentationFollowsTheFile() throws {
        let tabbed = "{\n\t\"iconPath\": \"a.png\"\n}"
        let text = try Clove.enabling(tabbed)
        XCTAssertTrue(text.contains("\n\t\"worktreeLayout\": {\n\t\t\"create\""), text)
        XCTAssertEqual(try Clove.disabling(text), tabbed)
    }

    func testEmptyObjectAndOneLineFiles() throws {
        let fromEmpty = try Clove.enabling("{}")
        XCTAssertEqual(Clove.layout(of: fromEmpty), .clove)
        XCTAssertNil(try Clove.disabling(fromEmpty))

        let oneLine = #"{"iconPath":"a.png","scripts":[{"name":"x,}]","command":"echo \"}\""}]}"#
        let text = try Clove.enabling(oneLine)
        XCTAssertEqual(Clove.layout(of: text), .clove)
        XCTAssertEqual(try Clove.disabling(text), oneLine)
    }

    func testDisablingAFirstMemberTakesTheCommaAfterIt() throws {
        let text = """
            {
              "worktreeLayout": { "create": "clove new x", "remove": "clove rm y" },
              "iconPath": "a.png"
            }
            """
        XCTAssertEqual(try Clove.disabling(text), "{\n  \"iconPath\": \"a.png\"\n}")
    }

    func testRefusesOtherLayoutsAndBrokenFiles() throws {
        let custom = #"{"worktreeLayout": {"create": "./layout.sh"}}"#
        XCTAssertThrowsError(try Clove.enabling(custom))
        XCTAssertEqual(try Clove.disabling(custom), custom, "a layout that isn't Clove's is left alone")
        XCTAssertThrowsError(try Clove.enabling("{\"a\": "))
    }

    func testSetEnabledWritesAndRemovesTheFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claw-clove-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = Clove.projectFile(root: root.path)

        try Clove.setEnabled(true, root: root.path)
        XCTAssertEqual(Clove.layout(root: root.path), .clove)
        try Clove.setEnabled(false, root: root.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the file Clawban made goes again")

        try t3codeFile.write(to: file, atomically: true, encoding: .utf8)
        try Clove.setEnabled(true, root: root.path)
        try Clove.setEnabled(false, root: root.path)
        XCTAssertEqual(try Clove.read(root: root.path), t3codeFile)

        let unreadable = Data([0x7B, 0xFF, 0xFE, 0x7D])
        try unreadable.write(to: file)
        XCTAssertEqual(Clove.layout(root: root.path), .invalid)
        XCTAssertThrowsError(try Clove.setEnabled(true, root: root.path))
        XCTAssertEqual(try Data(contentsOf: file), unreadable, "a file that can't be read is never overwritten")
    }

    func testExecutableChecksPathThenUsualFolders() {
        let found = Clove.executable(environment: ["PATH": "/usr/bin:/bin"], home: "/Users/me") {
            $0 == "/Users/me/.cargo/bin/clove"
        }
        XCTAssertEqual(found, "/Users/me/.cargo/bin/clove")
        XCTAssertEqual(Clove.executable(environment: ["PATH": "/custom"], home: "/h") { $0.hasPrefix("/custom/") }, "/custom/clove")
        XCTAssertNil(Clove.executable(environment: [:], home: "/h") { _ in false })
    }

    func testLayoutFailureWording() {
        let unapproved = "Workspace preparation failed: This project lays out its worktrees with its own command "
            + "(worktreeLayout in t3.json), which nobody has approved as it is written now. Review and approve it…"
        XCTAssertEqual(T3Failures.summary(unapproved), "Workspace setup failed: worktree command not approved")
        XCTAssertTrue(T3Failures.suggestedFix(unapproved).contains("Worktree layout"))

        let failed = "Workspace preparation failed: The project's worktree layout command failed: exit 127"
        XCTAssertEqual(T3Failures.summary(failed), "Workspace setup failed: worktree command failed")
        XCTAssertTrue(T3Failures.suggestedFix(failed).contains("clove init"))
    }
}
