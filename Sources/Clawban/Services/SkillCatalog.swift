import Foundation

/// Multi-CLI skill catalog for Rex boards.
///
/// Scans the 5 documented skill roots in strict deduplication priority (first of a name wins):
/// 1. `<repo>/.claude/skills` (project-local skills)
/// 2. `~/.claude/skills` (or `$CLAUDE_CONFIG_DIR/skills` when provided)
/// 3. `~/.agents/skills` (shared cross-CLI skills)
/// 4. `~/.gemini/config/skills` (Antigravity `agy` skills)
/// 5. `~/.codex/skills` (Codex skills)
///
/// Followed by project and user `.claude/commands/*.md` slash commands so commands never shadow skills.
/// For `.t3` boards, delegates directly to `T3Skills.discover` with zero behavioral change (`D1`).
enum SkillCatalog {
    struct RootSpec: Equatable, Sendable {
        var directory: String
        var source: T3Skill.Source
    }

    private static func resolvedClaudeConfigDir(
        explicit: String?,
        home: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let dir = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            return (dir as NSString).expandingTildeInPath
        }
        if let envDir = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envDir.isEmpty {
            return (envDir as NSString).expandingTildeInPath
        }
        return join(home, ".claude")
    }

    /// Ordered skill roots for Rex boards, highest priority first.
    static func rexSkillRoots(
        workspaceRoot: String?,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        claudeConfigDir: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [RootSpec] {
        var roots: [RootSpec] = []
        if let workspaceRoot, !workspaceRoot.isEmpty {
            roots.append(RootSpec(
                directory: join(join(workspaceRoot, ".claude"), "skills"),
                source: .project
            ))
        }
        let claudeRoot = resolvedClaudeConfigDir(explicit: claudeConfigDir, home: home, environment: environment)
        roots.append(RootSpec(directory: join(claudeRoot, "skills"), source: .user))
        roots.append(RootSpec(directory: join(join(home, ".agents"), "skills"), source: .user))
        roots.append(RootSpec(directory: join(join(join(home, ".gemini"), "config"), "skills"), source: .user))
        roots.append(RootSpec(directory: join(join(home, ".codex"), "skills"), source: .user))
        return roots
    }

    /// Dispatches skill discovery by runtime. T3 calls `T3Skills.discover` unchanged (`D1`).
    static func discover(
        for runtime: AgentRuntimeKind,
        workspaceRoot: String?,
        t3ConfigDir: String? = nil,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager fm: FileManager = .default
    ) -> [T3Skill] {
        switch runtime {
        case .t3:
            let dir = t3ConfigDir ?? T3Skills.configDir(home: home)
            return T3Skills.discover(configDir: dir, workspaceRoot: workspaceRoot, fileManager: fm)
        case .rex:
            return discoverForRex(workspaceRoot: workspaceRoot, home: home, claudeConfigDir: t3ConfigDir, fileManager: fm)
        }
    }

    /// Discovers skills across all 5 Rex skill roots in strict priority order, plus `.claude/commands`.
    /// Blocking file reads: call off the main thread for large setups.
    static func discoverForRex(
        workspaceRoot: String?,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        claudeConfigDir: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager fm: FileManager = .default
    ) -> [T3Skill] {
        let claudeRoot = resolvedClaudeConfigDir(explicit: claudeConfigDir, home: home, environment: environment)
        let overrides = readSkillOverrides(claudeConfigDir: claudeRoot, workspaceRoot: workspaceRoot, fm: fm)

        var out: [T3Skill] = []
        var seen = Set<String>()
        func add(_ skill: T3Skill) {
            guard !skill.name.isEmpty,
                  !seen.contains(skill.name),
                  overrides[skill.name] != "off" else { return }
            seen.insert(skill.name)
            out.append(skill)
        }

        for root in rexSkillRoots(workspaceRoot: workspaceRoot, home: home, claudeConfigDir: claudeRoot, environment: environment) {
            for skill in scanSkills(in: root.directory, source: root.source, fm: fm) {
                add(skill)
            }
        }

        if let workspaceRoot, !workspaceRoot.isEmpty {
            let projectCommands = join(join(workspaceRoot, ".claude"), "commands")
            for cmd in scanCommands(in: projectCommands, source: .project, fm: fm) { add(cmd) }
        }
        for cmd in scanCommands(in: join(claudeRoot, "commands"), source: .user, fm: fm) { add(cmd) }

        return out
    }

    // MARK: - Helpers

    private static func readSkillOverrides(claudeConfigDir: String, workspaceRoot: String?, fm: FileManager) -> [String: String] {
        var paths = [join(claudeConfigDir, "settings.json")]
        if let root = workspaceRoot, !root.isEmpty {
            paths += [join(root, ".claude/settings.json"), join(root, ".claude/settings.local.json")]
        }
        var overrides: [String: String] = [:]
        for path in paths {
            guard let data = fm.contents(atPath: path),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let map = obj["skillOverrides"] as? [String: String] else { continue }
            for (k, v) in map { overrides[k] = v }
        }
        return overrides
    }

    private static func scanSkills(in dir: String, source: T3Skill.Source, fm: FileManager) -> [T3Skill] {
        let children = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted()
        var found: [T3Skill] = []
        for child in children where !child.hasPrefix(".") {
            let skillPath = join(join(dir, child), "SKILL.md")
            guard fm.fileExists(atPath: skillPath),
                  let text = try? String(contentsOfFile: skillPath, encoding: .utf8) else { continue }
            let fields = T3Skills.frontmatter(text)
            if fields["user-invocable"]?.lowercased() == "false" { continue }
            let name = fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? child
            let description = fields["description"] ?? firstLine(body(text))
            found.append(T3Skill(name: name, description: description, kind: .skill, source: source))
        }
        return found
    }

    private static func scanCommands(in dir: String, source: T3Skill.Source, fm: FileManager) -> [T3Skill] {
        let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { $0.hasSuffix(".md") && !$0.hasPrefix(".") }
            .sorted()
        return files.compactMap { file in
            let path = join(dir, file)
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
            let fields = T3Skills.frontmatter(text)
            if fields["user-invocable"]?.lowercased() == "false" { return nil }
            let name = String(file.dropLast(3))
            return T3Skill(name: name, description: fields["description"] ?? firstLine(body(text)), kind: .command, source: source)
        }
    }

    private static func body(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return text }
        return lines[(end + 1)...].joined(separator: "\n")
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let trimmed = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 120 ? String(trimmed.prefix(119)) + "…" : trimmed
    }

    private static func join(_ a: String, _ b: String) -> String {
        (a as NSString).appendingPathComponent(b)
    }
}
