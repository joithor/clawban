import Darwin
import Foundation

/// Opt-in hook installer & uninstaller for Claude Code, Codex, and Antigravity (`agy`).
///
/// Security & safety invariants:
/// - Invokes the signed `Clawban.app/Contents/MacOS/clawban-rex-hook` executable with single-quoted path.
/// - Enforces `O_NOFOLLOW` + `0600` atomic writes (`SecureFileIO.writeAtomicPrivate`) on BOTH targets and backups.
/// - Preserves all existing third-party hooks (including `agentic-workflow`).
/// - Uninstall strips ONLY entries invoking `clawban-rex-hook`.
enum RexHookInstaller {
    static let hookBinaryName = "clawban-rex-hook"
    static let agyGroupKey = "clawban:rex"
    static let codexUntrustedHint = "Run /hooks in codex to trust Clawban's hooks"

    static var defaultHookBinaryPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(hookBinaryName)").path
    }

    enum InstallError: LocalizedError, Equatable {
        case invalidJSON(String)
        case unsafeFile(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidJSON(let detail): "Invalid JSON in hook config: \(detail)"
            case .unsafeFile(let path): "Refused symlink or non-regular file at \(path)."
            case .writeFailed(let detail): "Couldn't write hook config: \(detail)"
            }
        }
    }

    enum CodexTrustStatus: Equatable, Sendable {
        case notInstalled
        case trusted
        case untrusted(hint: String)
    }

    struct ConfigPaths: Sendable {
        var claudeSettings: URL
        var codexHooks: URL
        var codexConfigTOML: URL
        var agyHooks: URL

        static func `default`(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ConfigPaths {
            ConfigPaths(
                claudeSettings: home.appendingPathComponent(".claude/settings.json"),
                codexHooks: home.appendingPathComponent(".codex/hooks.json"),
                codexConfigTOML: home.appendingPathComponent(".codex/config.toml"),
                agyHooks: home.appendingPathComponent(".gemini/config/hooks.json")
            )
        }
    }

    /// Shell-safe single-quoted path so spaces or special chars in `/Applications/...` never split.
    static func singleQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func hookCommand(for cli: RexCLIProvider, hookBinaryPath: String = defaultHookBinaryPath) -> String {
        "\(singleQuoted(hookBinaryPath)) --provider \(cli.rawValue)"
    }

    static func isClawbanHookCommand(_ command: String?) -> Bool {
        guard let command else { return false }
        return command.contains(hookBinaryName)
    }

    // MARK: - Safe O_NOFOLLOW read & atomic 0600 write + backup

    private static func readJSONObjectSafely(at url: URL) throws -> ([String: Any], Data?) {
        let fm = FileManager.default
        // Check with lstat first so dangling symlinks are explicitly rejected too.
        var lst = stat()
        if lstat(url.path, &lst) == 0 {
            guard (lst.st_mode & S_IFMT) == S_IFREG else {
                throw InstallError.unsafeFile(url.path)
            }
        } else {
            if !fm.fileExists(atPath: url.path) { return ([:], nil) }
        }

        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw InstallError.unsafeFile(url.path)
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= 4 * 1024 * 1024 else {
            throw InstallError.unsafeFile(url.path)
        }
        let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readDataToEndOfFile()
        if data.isEmpty { return ([:], data) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InstallError.invalidJSON(url.path)
        }
        return (obj, data)
    }

    private static func writeJSONWithBackup(_ object: [String: Any], originalData: Data?, to url: URL) throws {
        guard JSONSerialization.isValidJSONObject(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            throw InstallError.invalidJSON("Failed to serialize updated JSON for \(url.path)")
        }
        // Validate round-trip JSON before touching target file.
        guard (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) != nil else {
            throw InstallError.invalidJSON("Serialized JSON failed validation for \(url.path)")
        }
        do {
            if let originalData {
                let backupURL = url.appendingPathExtension("clawban.bak")
                try SecureFileIO.writeAtomicPrivate(originalData, to: backupURL, ensureDirMode: false)
            }
            try SecureFileIO.writeAtomicPrivate(encoded + Data("\n".utf8), to: url, ensureDirMode: false)
        } catch {
            throw InstallError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - Install

    static func install(
        for cli: RexCLIProvider,
        hookBinaryPath: String = defaultHookBinaryPath,
        paths: ConfigPaths = .default()
    ) throws {
        let cmd = hookCommand(for: cli, hookBinaryPath: hookBinaryPath)
        switch cli {
        case .claude:
            try installMatcherSchema(
                at: paths.claudeSettings,
                events: ["UserPromptSubmit", "PermissionRequest", "Notification", "Stop"],
                command: cmd
            )
        case .codex:
            try installMatcherSchema(
                at: paths.codexHooks,
                events: ["UserPromptSubmit", "PermissionRequest", "Stop"],
                command: cmd
            )
        case .agy:
            try installAgySchema(at: paths.agyHooks, command: cmd)
        }
    }

    private static func installMatcherSchema(at url: URL, events: [String], command: String) throws {
        var (root, original) = try readJSONObjectSafely(at: url)
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        let entry: [String: Any] = [
            "matcher": "",
            "hooks": [
                ["type": "command", "command": command],
            ],
        ]
        for event in events {
            var groups = (hooks[event] as? [[String: Any]]) ?? []
            // Remove any prior clawban-rex-hook entry for idempotency while preserving all third-party hooks.
            groups = stripClawbanFromMatcherGroups(groups)
            groups.append(entry)
            hooks[event] = groups
        }
        root["hooks"] = hooks
        try writeJSONWithBackup(root, originalData: original, to: url)
    }

    private static func installAgySchema(at url: URL, command: String) throws {
        var (root, original) = try readJSONObjectSafely(at: url)
        let group: [String: Any] = [
            "PreInvocation": [
                ["type": "command", "command": command],
            ],
            "Stop": [
                ["type": "command", "command": command],
            ],
        ]
        root[agyGroupKey] = group
        try writeJSONWithBackup(root, originalData: original, to: url)
    }

    // MARK: - Uninstall

    static func uninstall(for cli: RexCLIProvider, paths: ConfigPaths = .default()) throws {
        switch cli {
        case .claude:
            try uninstallMatcherSchema(at: paths.claudeSettings)
        case .codex:
            try uninstallMatcherSchema(at: paths.codexHooks)
        case .agy:
            var (root, original) = try readJSONObjectSafely(at: paths.agyHooks)
            guard original != nil, root[agyGroupKey] != nil else { return }
            root.removeValue(forKey: agyGroupKey)
            try writeJSONWithBackup(root, originalData: original, to: paths.agyHooks)
        }
    }

    private static func uninstallMatcherSchema(at url: URL) throws {
        var (root, original) = try readJSONObjectSafely(at: url)
        guard original != nil, var hooks = root["hooks"] as? [String: Any] else { return }
        var changed = false
        for (event, rawValue) in hooks {
            guard let groups = rawValue as? [[String: Any]] else { continue }
            let cleaned = stripClawbanFromMatcherGroups(groups)
            if cleaned.count != groups.count || !JSONEqual(cleaned, groups) {
                changed = true
                if cleaned.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = cleaned
                }
            }
        }
        guard changed else { return }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        try writeJSONWithBackup(root, originalData: original, to: url)
    }

    private static func stripClawbanFromMatcherGroups(_ groups: [[String: Any]]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for var group in groups {
            if let inner = group["hooks"] as? [[String: Any]] {
                let kept = inner.filter { !isClawbanHookCommand($0["command"] as? String) }
                if !kept.isEmpty {
                    group["hooks"] = kept
                    result.append(group)
                }
            } else if !isClawbanHookCommand(group["command"] as? String) {
                result.append(group)
            }
        }
        return result
    }

    private static func JSONEqual(_ a: Any, _ b: Any) -> Bool {
        guard let da = try? JSONSerialization.data(withJSONObject: a, options: [.sortedKeys]),
              let db = try? JSONSerialization.data(withJSONObject: b, options: [.sortedKeys]) else { return false }
        return da == db
    }

    // MARK: - Installation & Codex trust inspection

    static func isInstalled(for cli: RexCLIProvider, paths: ConfigPaths = .default()) -> Bool {
        switch cli {
        case .claude:
            return hasClawbanInMatcherSchema(at: paths.claudeSettings, events: ["UserPromptSubmit", "PermissionRequest", "Notification", "Stop"])
        case .codex:
            return hasClawbanInMatcherSchema(at: paths.codexHooks, events: ["UserPromptSubmit", "PermissionRequest", "Stop"])
        case .agy:
            guard let (root, _) = try? readJSONObjectSafely(at: paths.agyHooks),
                  let group = root[agyGroupKey] as? [String: Any],
                  let pre = group["PreInvocation"] as? [[String: Any]],
                  let stop = group["Stop"] as? [[String: Any]] else { return false }
            return pre.contains(where: { isClawbanHookCommand($0["command"] as? String) })
                && stop.contains(where: { isClawbanHookCommand($0["command"] as? String) })
        }
    }

    private static func hasClawbanInMatcherSchema(at url: URL, events: [String]) -> Bool {
        guard let (root, _) = try? readJSONObjectSafely(at: url),
              let hooks = root["hooks"] as? [String: Any] else { return false }
        for event in events {
            guard let groups = hooks[event] as? [[String: Any]] else { return false }
            let found = groups.contains { group in
                let inner = group["hooks"] as? [[String: Any]] ?? []
                return inner.contains { isClawbanHookCommand($0["command"] as? String) }
            }
            if !found { return false }
        }
        return true
    }

    /// Inspects `~/.codex/config.toml` `[hooks.state."<abs-path>:<snake_case_event>:<group_idx>:<hook_idx>"]`
    /// to verify whether every Clawban hook entry in `~/.codex/hooks.json` is trusted by Codex.
    static func codexTrustStatus(paths: ConfigPaths = .default()) -> CodexTrustStatus {
        guard let (root, _) = try? readJSONObjectSafely(at: paths.codexHooks),
              let hooks = root["hooks"] as? [String: Any] else {
            return .notInstalled
        }
        let absHooksPath = TrustedBinaryLocator.canonicalPath(paths.codexHooks.path) ?? paths.codexHooks.path
        let eventMap: [(pascal: String, snake: String)] = [
            ("UserPromptSubmit", "user_prompt_submit"),
            ("PermissionRequest", "permission_request"),
            ("Stop", "stop"),
        ]
        var expectedKeys: [String] = []
        for (pascal, snake) in eventMap {
            guard let groups = hooks[pascal] as? [[String: Any]] else { continue }
            for (gIdx, group) in groups.enumerated() {
                let inner = group["hooks"] as? [[String: Any]] ?? []
                for (hIdx, hook) in inner.enumerated() where isClawbanHookCommand(hook["command"] as? String) {
                    expectedKeys.append("\(absHooksPath):\(snake):\(gIdx):\(hIdx)")
                }
            }
        }
        guard !expectedKeys.isEmpty else { return .notInstalled }

        let fd = Darwin.open(paths.codexConfigTOML.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .untrusted(hint: codexUntrustedHint) }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= 2 * 1024 * 1024 else {
            return .untrusted(hint: codexUntrustedHint)
        }
        let toml = String(decoding: FileHandle(fileDescriptor: fd, closeOnDealloc: false).readDataToEndOfFile(), as: UTF8.self)
        let trustedKeys = parseCodexTrustedHookKeys(from: toml)
        for key in expectedKeys where !trustedKeys.contains(key) {
            return .untrusted(hint: codexUntrustedHint)
        }
        return .trusted
    }

    /// Parses `[hooks.state."<key>"]` sections (with `trusted = true` or `enabled = true` and not `trusted = false`) from config.toml.
    static func parseCodexTrustedHookKeys(from toml: String) -> Set<String> {
        var trusted: Set<String> = []
        var currentKey: String?
        var sawTrustValue = false
        var isTrusted = false

        func flush() {
            if let k = currentKey, sawTrustValue, isTrusted {
                trusted.insert(k)
            }
            currentKey = nil
            sawTrustValue = false
            isTrusted = false
        }

        for rawLine in toml.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                flush()
                // Match [hooks.state."<key>"]
                let inner = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if inner.hasPrefix("hooks.state.\"") && inner.hasSuffix("\"") {
                    let key = String(inner.dropFirst("hooks.state.\"".count).dropLast())
                    currentKey = key
                }
                continue
            }
            if currentKey != nil {
                if let eq = line.firstIndex(of: "=") {
                    let k = line[..<eq].trimmingCharacters(in: .whitespaces)
                    let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
                    if k == "trusted" || k == "enabled" || k == "approved" {
                        sawTrustValue = true
                        isTrusted = (v == "true")
                    } else if k == "status" {
                        sawTrustValue = true
                        isTrusted = (v == "\"trusted\"" || v == "\"approved\"" || v == "\"enabled\"")
                    }
                }
            }
        }
        flush()
        return trusted
    }
}
