import XCTest
@testable import Clawban

final class SkillCatalogTests: XCTestCase {
    private func writeSkill(root: URL, dirName: String, content: String) throws {
        let dir = root.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: dir.appendingPathComponent("SKILL.md"))
    }

    func testDeduplicationPriorityAcrossAllFiveRoots() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("skill-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)

        let r1 = repo.appendingPathComponent(".claude/skills", isDirectory: true)
        let r2 = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let r3 = home.appendingPathComponent(".agents/skills", isDirectory: true)
        let r4 = home.appendingPathComponent(".gemini/config/skills", isDirectory: true)
        let r5 = home.appendingPathComponent(".codex/skills", isDirectory: true)

        // Same skill name "shared" in all 5 roots: <repo>/.claude/skills must win.
        try writeSkill(root: r1, dirName: "shared", content: "---\nname: shared\ndescription: from-project\n---\n")
        try writeSkill(root: r2, dirName: "shared", content: "---\nname: shared\ndescription: from-claude\n---\n")
        try writeSkill(root: r3, dirName: "shared", content: "---\nname: shared\ndescription: from-agents\n---\n")
        try writeSkill(root: r4, dirName: "shared", content: "---\nname: shared\ndescription: from-gemini\n---\n")
        try writeSkill(root: r5, dirName: "shared", content: "---\nname: shared\ndescription: from-codex\n---\n")

        // "tier2" in roots 2..5 -> ~/.claude/skills wins.
        try writeSkill(root: r2, dirName: "tier2", content: "---\ndescription: claude-wins\n---\n")
        try writeSkill(root: r3, dirName: "tier2", content: "---\ndescription: agents-loses\n---\n")

        // "tier3" in roots 3..5 -> ~/.agents/skills wins.
        try writeSkill(root: r3, dirName: "tier3", content: "---\ndescription: agents-wins\n---\n")
        try writeSkill(root: r4, dirName: "tier3", content: "---\ndescription: gemini-loses\n---\n")

        // "tier4" in roots 4..5 -> ~/.gemini/config/skills wins.
        try writeSkill(root: r4, dirName: "tier4", content: "---\ndescription: gemini-wins\n---\n")
        try writeSkill(root: r5, dirName: "tier4", content: "---\ndescription: codex-loses\n---\n")

        // "codex-only" only in root 5.
        try writeSkill(root: r5, dirName: "codex-only", content: "---\ndescription: from-codex-only\n---\n")

        // Hidden / non-invocable skill should be excluded.
        try writeSkill(root: r2, dirName: "hidden-skill", content: "---\nuser-invocable: false\ndescription: nope\n---\n")

        let skills = SkillCatalog.discoverForRex(workspaceRoot: repo.path, home: home.path)
        let byName = Dictionary(uniqueKeysWithValues: skills.map { ($0.name, $0) })

        XCTAssertEqual(byName["shared"]?.description, "from-project")
        XCTAssertEqual(byName["shared"]?.source, .project)
        XCTAssertEqual(byName["tier2"]?.description, "claude-wins")
        XCTAssertEqual(byName["tier3"]?.description, "agents-wins")
        XCTAssertEqual(byName["tier4"]?.description, "gemini-wins")
        XCTAssertEqual(byName["codex-only"]?.description, "from-codex-only")
        XCTAssertNil(byName["hidden-skill"])
    }

    func testT3DiscoverIsByteIdentical() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("skill-t3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)

        try writeSkill(root: claudeDir.appendingPathComponent("skills"), dirName: "alpha",
                       content: "---\ndescription: user-alpha\n---\n")
        try writeSkill(root: repo.appendingPathComponent(".claude/skills"), dirName: "alpha",
                       content: "---\ndescription: project-alpha\n---\n")
        try writeSkill(root: home.appendingPathComponent(".codex/skills"), dirName: "codex-only",
                       content: "---\ndescription: codex-only\n---\n")

        let direct = T3Skills.discover(configDir: claudeDir.path, workspaceRoot: repo.path)
        let routed = SkillCatalog.discover(for: .t3, workspaceRoot: repo.path, t3ConfigDir: claudeDir.path, home: home.path)
        XCTAssertEqual(routed, direct)
        // T3Skills must NOT pick up ~/.codex/skills.
        XCTAssertFalse(direct.contains { $0.name == "codex-only" })
        // Rex catalog DOES pick up ~/.codex/skills.
        let rex = SkillCatalog.discover(for: .rex, workspaceRoot: repo.path, t3ConfigDir: claudeDir.path, home: home.path)
        XCTAssertTrue(rex.contains { $0.name == "codex-only" })
    }
}
