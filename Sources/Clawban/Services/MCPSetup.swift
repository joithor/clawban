import Darwin
import Foundation

/// Registers the `clawban-mcp` bridge with Claude Code: once for the config dir T3 Code's Claude provider
/// uses (`providerInstances.claudeAgent.config.homePath` in ~/.t3/userdata/settings.json, passed as
/// CLAUDE_CONFIG_DIR) and once for the user's default Claude config.
enum MCPSetup {
    static let serverName = "clawban"

    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    static func claudePath() -> String? {
        ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The CLAUDE_CONFIG_DIR T3 Code runs Claude with, if T3 is set up with a custom one.
    static func t3ClaudeConfigDir() -> String? {
        let url = URL(fileURLWithPath: "\(home)/.t3/userdata/settings.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = obj["providerInstances"] as? [String: Any],
              let claude = instances["claudeAgent"] as? [String: Any],
              let config = claude["config"] as? [String: Any],
              let path = (config["homePath"] as? String)?.trimmingCharacters(in: .whitespaces), !path.isEmpty
        else { return nil }
        return (path as NSString).expandingTildeInPath
    }

    struct Step: Sendable {
        var label: String
        var ok: Bool
        var output: String
    }

    /// Runs `claude mcp remove` (failure ignored) and `claude mcp add` for each config dir. Blocking: call off the main thread.
    static func register(bridge: String) -> [Step] {
        guard let claude = claudePath() else {
            return [Step(label: "claude", ok: false,
                         output: "Claude Code's CLI wasn't found in ~/.local/bin, /opt/homebrew/bin or /usr/local/bin.")]
        }
        var targets: [(String, String?)] = []
        if let dir = t3ClaudeConfigDir() { targets.append(("T3 Code (CLAUDE_CONFIG_DIR=\(dir.replacingOccurrences(of: home, with: "~")))", dir)) }
        targets.append(("Claude Code (default config)", nil))
        return targets.map { label, dir in
            _ = run(claude, ["mcp", "remove", "--scope", "user", serverName], configDir: dir)
            let (status, out) = run(claude, ["mcp", "add", "--scope", "user", serverName, "--", bridge], configDir: dir)
            return Step(label: label, ok: status == 0, output: out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func run(_ exe: String, _ args: [String], configDir: String?) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_CONFIG_DIR"] = configDir
        // GUI apps get a minimal PATH; claude's launcher may need the usual locations.
        env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""]
            .joined(separator: ":")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func codexSnippet(bridge: String) -> String {
        let escaped = escapeTOMLBasicString(bridge)
        return "[mcp_servers.clawban]\ncommand = \"\(escaped)\""
    }

    static func jsonSnippet(bridge: String) -> String {
        let obj: [String: Any] = ["mcpServers": ["clawban": ["command": bridge]]]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return """
        {
          "mcpServers": {
            "clawban": { "command": "\(bridge)" }
          }
        }
        """
    }

    // MARK: - Opt-in Rex Multi-CLI MCP Writers (Codex TOML & Antigravity JSON)

    enum SetupError: LocalizedError, Equatable {
        case invalidBridgePath(String)
        case unsafeFile(String)
        case invalidJSON(String)
        case invalidTOML(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidBridgePath(let detail): "Invalid MCP bridge path: \(detail)"
            case .unsafeFile(let path): "Refused symlink or non-regular file at \(path)."
            case .invalidJSON(let detail): "Invalid JSON in MCP config: \(detail)"
            case .invalidTOML(let detail): "Invalid or unsupported TOML in MCP config: \(detail)"
            case .writeFailed(let detail): "Couldn't write MCP config: \(detail)"
            }
        }
    }

    static func defaultCodexConfigURL(home: String = home) -> URL {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".codex/config.toml")
    }

    static func defaultAntigravityMCPConfigURL(home: String = home) -> URL {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".gemini/config/mcp_config.json")
    }

    /// Escapes a string for a TOML basic string (`"..."`).
    static func escapeTOMLBasicString(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00...0x1F, 0x7F:
                out += String(format: "\\u%04X", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Validates that `bridge` is a non-empty path without NUL or newline characters.
    private static func validateBridge(_ bridge: String) throws {
        guard !bridge.isEmpty else { throw SetupError.invalidBridgePath("empty path") }
        guard !bridge.utf8.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }) else {
            throw SetupError.invalidBridgePath("contains control characters")
        }
    }

    /// Idempotently inserts or updates `[mcp_servers.clawban]` `command = "..."` in a Codex `config.toml` document,
    /// handling multiline strings/arrays, quoted headers, dotted keys, and inline tables while preserving unrelated
    /// tables, keys, API keys, comments, and blank lines byte-for-byte.
    static func upsertCodexTOML(_ content: String, bridge: String) throws -> String {
        try validateBridge(bridge)
        let escaped = escapeTOMLBasicString(bridge)
        let commandLine = "command = \"\(escaped)\""

        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        let scan = scanTOML(lines)

        // 1. Update an existing `[mcp_servers.clawban]` table in place.
        if let hdrIdx = scan.clawbanHeaderIndex {
            if let range = scan.clawbanCommandLineRange {
                let indent = String(lines[range.lowerBound].prefix { $0 == " " || $0 == "\t" })
                lines.replaceSubrange(range, with: [indent + commandLine])
            } else {
                lines.insert(commandLine, at: hdrIdx + 1)
            }
            return lines.joined(separator: "\n") + "\n"
        }

        // 2. Update an existing dotted-key definition (`mcp_servers.clawban.command = ...` at root
        //    or `clawban.command = ...` inside `[mcp_servers]`) in place to avoid duplicate-table TOML errors.
        if let dotted = scan.dottedClawbanCommand {
            let indent = String(lines[dotted.lineRange.lowerBound].prefix { $0 == " " || $0 == "\t" })
            lines.replaceSubrange(dotted.lineRange, with: ["\(indent)\(dotted.keyPrefix) = \"\(escaped)\""])
            return lines.joined(separator: "\n") + "\n"
        }

        // 3. If `[mcp_servers]` defines an inline table `clawban = { ... }`, refuse corrupting it with a duplicate table.
        if scan.hasInlineClawbanTable {
            throw SetupError.invalidTOML("Existing inline table `clawban = { ... }` under [mcp_servers] must be updated manually.")
        }

        // 4. Otherwise append a new `[mcp_servers.clawban]` table cleanly.
        if !lines.isEmpty && !lines.last!.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("")
        }
        lines.append("[mcp_servers.\(serverName)]")
        lines.append(commandLine)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes `[mcp_servers.clawban]` safely to `~/.codex/config.toml` (`O_NOFOLLOW`, `0600` backup + atomic rename).
    static func writeCodexConfig(bridge: String, configURL: URL = defaultCodexConfigURL()) throws {
        try validateBridge(bridge)
        try verifyNoSymlinkAncestors(for: configURL)
        let originalData = try readRegularFileSafely(at: configURL)
        let existingText = originalData.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let updatedText = try upsertCodexTOML(existingText, bridge: bridge)
        let updatedData = Data(updatedText.utf8)
        try writeWithBackup(updatedData, originalData: originalData, to: configURL)
    }

    /// Opt-in UI helper for registering Clawban MCP in `~/.codex/config.toml`.
    static func registerCodex(bridge: String, configURL: URL = defaultCodexConfigURL()) -> Step {
        let displayPath = configURL.path.replacingOccurrences(of: home, with: "~")
        do {
            try writeCodexConfig(bridge: bridge, configURL: configURL)
            return Step(label: "Codex (\(displayPath))", ok: true, output: "Saved [mcp_servers.clawban] (0600).")
        } catch {
            return Step(label: "Codex (\(displayPath))", ok: false, output: error.localizedDescription)
        }
    }

    /// Writes `mcpServers.clawban` safely to `~/.gemini/config/mcp_config.json` (`O_NOFOLLOW`, `0600` backup + atomic rename).
    static func writeAntigravityConfig(bridge: String, configURL: URL = defaultAntigravityMCPConfigURL()) throws {
        try validateBridge(bridge)
        try verifyNoSymlinkAncestors(for: configURL)
        let originalData = try readRegularFileSafely(at: configURL)
        var root: [String: Any]
        if let originalData {
            let trimmed = String(decoding: originalData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                root = [:]
            } else {
                guard let parsed = try? JSONSerialization.jsonObject(with: originalData) as? [String: Any] else {
                    throw SetupError.invalidJSON(configURL.path)
                }
                root = parsed
            }
        } else {
            root = [:]
        }

        var servers: [String: Any]
        if let existingServers = root["mcpServers"] {
            guard let dict = existingServers as? [String: Any] else {
                throw SetupError.invalidJSON("`mcpServers` must be a JSON object in \(configURL.path)")
            }
            servers = dict
        } else {
            servers = [:]
        }

        var entry: [String: Any]
        if let existingEntry = servers[serverName] {
            guard let dict = existingEntry as? [String: Any] else {
                throw SetupError.invalidJSON("`mcpServers.\(serverName)` must be a JSON object in \(configURL.path)")
            }
            entry = dict
        } else {
            entry = [:]
        }
        entry["command"] = bridge
        servers[serverName] = entry
        root["mcpServers"] = servers

        guard JSONSerialization.isValidJSONObject(root),
              let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) != nil else {
            throw SetupError.invalidJSON("Failed to serialize updated JSON for \(configURL.path)")
        }

        try writeWithBackup(encoded + Data("\n".utf8), originalData: originalData, to: configURL)
    }

    /// Opt-in UI helper for registering Clawban MCP in `~/.gemini/config/mcp_config.json`.
    static func registerAntigravity(bridge: String, configURL: URL = defaultAntigravityMCPConfigURL()) -> Step {
        let displayPath = configURL.path.replacingOccurrences(of: home, with: "~")
        do {
            try writeAntigravityConfig(bridge: bridge, configURL: configURL)
            return Step(label: "Antigravity (\(displayPath))", ok: true, output: "Saved mcpServers.clawban (0600).")
        } catch {
            return Step(label: "Antigravity (\(displayPath))", ok: false, output: error.localizedDescription)
        }
    }

    /// Checks via `O_NOFOLLOW` whether `~/.codex/config.toml` already points `[mcp_servers.clawban]` at `bridge`.
    static func isCodexConfigured(bridge: String, configURL: URL = defaultCodexConfigURL()) -> Bool {
        guard (try? verifyNoSymlinkAncestors(for: configURL)) != nil,
              let data = try? readRegularFileSafely(at: configURL) else { return false }
        let normalized = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let scan = scanTOML(lines)
        return scan.clawbanCommandValue == bridge
    }

    /// Checks via `O_NOFOLLOW` whether `~/.gemini/config/mcp_config.json` already points `mcpServers.clawban.command` at `bridge`.
    static func isAntigravityConfigured(bridge: String, configURL: URL = defaultAntigravityMCPConfigURL()) -> Bool {
        guard (try? verifyNoSymlinkAncestors(for: configURL)) != nil,
              let data = try? readRegularFileSafely(at: configURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let entry = servers[serverName] as? [String: Any],
              let cmd = entry["command"] as? String else { return false }
        return cmd == bridge
    }

    // MARK: - Safe File I/O & Ancestor Symlink Verification

    /// Walks every existing ancestor directory of `url` with `lstat`, refusing symlinks at any level
    /// (allowing only macOS root-owned system links `/var`, `/tmp`, `/etc` -> `private/...`).
    private static func verifyNoSymlinkAncestors(for url: URL) throws {
        let parentPath = url.deletingLastPathComponent().path
        let components = (parentPath as NSString).pathComponents
        var current = ""
        for comp in components {
            if comp == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/\(comp)" : "\(current)/\(comp)"
            var st = stat()
            if lstat(current, &st) == 0 {
                let kind = st.st_mode & S_IFMT
                if kind == S_IFLNK {
                    // Permit only root-owned macOS built-in system symlinks `/var`, `/tmp`, `/etc`.
                    if st.st_uid == 0 && (current == "/var" || current == "/tmp" || current == "/etc") {
                        continue
                    }
                    throw SetupError.unsafeFile(current)
                }
                guard kind == S_IFDIR else {
                    throw SetupError.unsafeFile(current)
                }
            } else if errno == ENOENT {
                // Remaining subdirectories don't exist yet; safe to create.
                break
            } else {
                throw SetupError.unsafeFile(current)
            }
        }
    }

    /// Creates any missing parent directories component-by-component via `mkdirat` after verifying no symlink ancestors.
    private static func ensureParentDirectoriesSafely(for url: URL) throws {
        try verifyNoSymlinkAncestors(for: url)
        let parent = url.deletingLastPathComponent()
        let components = (parent.path as NSString).pathComponents
        var current = ""
        for comp in components {
            if comp == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/\(comp)" : "\(current)/\(comp)"
            var st = stat()
            if lstat(current, &st) == 0 {
                let kind = st.st_mode & S_IFMT
                if kind == S_IFLNK && st.st_uid == 0 && (current == "/var" || current == "/tmp" || current == "/etc") {
                    continue
                }
                guard kind == S_IFDIR else {
                    throw SetupError.unsafeFile(current)
                }
            } else if errno == ENOENT {
                if Darwin.mkdir(current, 0o700) != 0 && errno != EEXIST {
                    throw SetupError.writeFailed("Couldn't create directory \(current): \(String(cString: strerror(errno)))")
                }
                var createdStat = stat()
                guard lstat(current, &createdStat) == 0, (createdStat.st_mode & S_IFMT) == S_IFDIR else {
                    throw SetupError.unsafeFile(current)
                }
            } else {
                throw SetupError.unsafeFile(current)
            }
        }
    }

    private static func readRegularFileSafely(at url: URL) throws -> Data? {
        var lst = stat()
        if lstat(url.path, &lst) == 0 {
            guard (lst.st_mode & S_IFMT) == S_IFREG else {
                throw SetupError.unsafeFile(url.path)
            }
        } else if errno == ENOENT {
            return nil
        } else {
            throw SetupError.unsafeFile(url.path)
        }

        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw SetupError.unsafeFile(url.path)
        }
        defer { Darwin.close(fd) }
        var st = stat()
        let maxBytes = 4 * 1024 * 1024
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= maxBytes else {
            throw SetupError.unsafeFile(url.path)
        }
        let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readData(ofLength: maxBytes + 1)
        guard data.count <= maxBytes else {
            throw SetupError.unsafeFile(url.path)
        }
        return data
    }

    private static func writeWithBackup(_ data: Data, originalData: Data?, to url: URL) throws {
        do {
            try ensureParentDirectoriesSafely(for: url)
            var targetStat = stat()
            if lstat(url.path, &targetStat) == 0, (targetStat.st_mode & S_IFMT) != S_IFREG {
                throw SetupError.unsafeFile(url.path)
            }
            if let originalData {
                let backupURL = url.appendingPathExtension("clawban.bak")
                var bakStat = stat()
                if lstat(backupURL.path, &bakStat) != 0 {
                    guard errno == ENOENT else { throw SetupError.unsafeFile(backupURL.path) }
                    try SecureFileIO.writeAtomicPrivate(originalData, to: backupURL, ensureDirMode: false)
                } else if (bakStat.st_mode & S_IFMT) != S_IFREG {
                    throw SetupError.unsafeFile(backupURL.path)
                }
            }
            try SecureFileIO.writeAtomicPrivate(data, to: url, ensureDirMode: false)
        } catch let err as SetupError {
            throw err
        } catch {
            throw SetupError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - Multiline-aware TOML Scanner

    private struct TOMLScanResult {
        var clawbanHeaderIndex: Int?
        var clawbanCommandLineRange: ClosedRange<Int>?
        var clawbanCommandValue: String?
        var dottedClawbanCommand: (lineRange: ClosedRange<Int>, keyPrefix: String)?
        var hasInlineClawbanTable: Bool = false
    }

    private enum MultilineDelimiter {
        case none
        case basicTriple   // """
        case literalTriple // '''
    }

    private static func scanTOML(_ lines: [String]) -> TOMLScanResult {
        var result = TOMLScanResult()
        var currentTable: [String] = []
        var multiline: MultilineDelimiter = .none
        var bracketDepth = 0
        var braceDepth = 0
        var pendingCommandStart: Int?
        var pendingCommandKeyPrefix: String?
        var pendingCommandIsDotted = false
        var pendingRawValueLines: [String] = []

        func finalizePendingCommand(endLine: Int) {
            guard let start = pendingCommandStart else { return }
            let range = start...endLine
            let joined = pendingRawValueLines.joined(separator: "\n")
            let decoded = parseTOMLStringValue(joined)
            if pendingCommandIsDotted {
                if result.dottedClawbanCommand == nil, let prefix = pendingCommandKeyPrefix {
                    result.dottedClawbanCommand = (range, prefix)
                }
                if result.clawbanCommandValue == nil {
                    result.clawbanCommandValue = decoded
                }
            } else {
                if result.clawbanCommandLineRange == nil {
                    result.clawbanCommandLineRange = range
                }
                if result.clawbanCommandValue == nil {
                    result.clawbanCommandValue = decoded
                }
            }
            pendingCommandStart = nil
            pendingCommandKeyPrefix = nil
            pendingCommandIsDotted = false
            pendingRawValueLines = []
        }

        for (idx, rawLine) in lines.enumerated() {
            let wasTopLevel = (multiline == .none && bracketDepth == 0 && braceDepth == 0)

            if wasTopLevel {
                let code = stripTOMLCommentSingleLine(rawLine).trimmingCharacters(in: .whitespaces)
                if !code.isEmpty {
                    if let header = parseTOMLTableHeader(code) {
                        currentTable = header
                        continue
                    }

                    if let eqIdx = findAssignmentEquals(in: code) {
                        let lhsRaw = String(code[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                        let rhsRaw = String(code[code.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                        let keySegs = parseTOMLKeyPath(lhsRaw)

                        if currentTable == ["mcp_servers", serverName], keySegs == ["command"], result.clawbanCommandLineRange == nil {
                            pendingCommandStart = idx
                            pendingCommandIsDotted = false
                            pendingRawValueLines = [rhsRaw]
                        } else if currentTable == ["mcp_servers"], keySegs == [serverName, "command"], result.dottedClawbanCommand == nil {
                            pendingCommandStart = idx
                            pendingCommandKeyPrefix = lhsRaw
                            pendingCommandIsDotted = true
                            pendingRawValueLines = [rhsRaw]
                        } else if currentTable.isEmpty, keySegs == ["mcp_servers", serverName, "command"], result.dottedClawbanCommand == nil {
                            pendingCommandStart = idx
                            pendingCommandKeyPrefix = lhsRaw
                            pendingCommandIsDotted = true
                            pendingRawValueLines = [rhsRaw]
                        } else if currentTable == ["mcp_servers"], keySegs == [serverName], rhsRaw.hasPrefix("{") {
                            result.hasInlineClawbanTable = true
                        } else if currentTable.isEmpty, keySegs == ["mcp_servers", serverName], rhsRaw.hasPrefix("{") {
                            result.hasInlineClawbanTable = true
                        }
                    }
                }
                if currentTable == ["mcp_servers", serverName], result.clawbanHeaderIndex == nil {
                    // Record header index if we just entered it; handled below on header match.
                }
            } else if pendingCommandStart != nil {
                pendingRawValueLines.append(rawLine)
            }

            // Advance multiline string & bracket/brace state across this line.
            advanceTOMLState(rawLine, multiline: &multiline, bracketDepth: &bracketDepth, braceDepth: &braceDepth)

            if pendingCommandStart != nil && multiline == .none && bracketDepth == 0 && braceDepth == 0 {
                finalizePendingCommand(endLine: idx)
            }
        }

        // Second pass for header index if `[mcp_servers.clawban]` was matched at top-level.
        var m2: MultilineDelimiter = .none
        var b2 = 0
        var c2 = 0
        for (idx, rawLine) in lines.enumerated() {
            if m2 == .none && b2 == 0 && c2 == 0 {
                let code = stripTOMLCommentSingleLine(rawLine).trimmingCharacters(in: .whitespaces)
                if let header = parseTOMLTableHeader(code), header == ["mcp_servers", serverName] {
                    result.clawbanHeaderIndex = idx
                    break
                }
            }
            advanceTOMLState(rawLine, multiline: &m2, bracketDepth: &b2, braceDepth: &c2)
        }

        return result
    }

    private static func advanceTOMLState(
        _ line: String,
        multiline: inout MultilineDelimiter,
        bracketDepth: inout Int,
        braceDepth: inout Int
    ) {
        let chars = Array(line)
        var i = 0
        var inBasic = false
        var inLiteral = false
        var escaped = false

        while i < chars.count {
            let ch = chars[i]
            switch multiline {
            case .basicTriple:
                if escaped {
                    escaped = false
                    i += 1
                    continue
                }
                if ch == "\\" {
                    escaped = true
                    i += 1
                    continue
                }
                if ch == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                    multiline = .none
                    i += 3
                    continue
                }
                i += 1
                continue

            case .literalTriple:
                if ch == "'", i + 2 < chars.count, chars[i + 1] == "'", chars[i + 2] == "'" {
                    multiline = .none
                    i += 3
                    continue
                }
                i += 1
                continue

            case .none:
                if inBasic {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasic = false
                    }
                    i += 1
                    continue
                }
                if inLiteral {
                    if ch == "'" { inLiteral = false }
                    i += 1
                    continue
                }
                if ch == "#" { return }
                if ch == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                    multiline = .basicTriple
                    i += 3
                    continue
                }
                if ch == "'", i + 2 < chars.count, chars[i + 1] == "'", chars[i + 2] == "'" {
                    multiline = .literalTriple
                    i += 3
                    continue
                }
                if ch == "\"" {
                    inBasic = true
                    i += 1
                    continue
                }
                if ch == "'" {
                    inLiteral = true
                    i += 1
                    continue
                }
                if ch == "[" { bracketDepth += 1 }
                else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
                else if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth = max(0, braceDepth - 1) }
                i += 1
            }
        }
    }

    private static func stripTOMLCommentSingleLine(_ raw: String) -> String {
        let chars = Array(raw)
        var i = 0
        var inDouble = false
        var inSingle = false
        var inTripleDouble = false
        var inTripleSingle = false
        var escaped = false
        var out = ""
        while i < chars.count {
            let ch = chars[i]
            if inTripleDouble {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                    out.append(chars[i + 1]); out.append(chars[i + 2])
                    inTripleDouble = false
                    i += 3
                    continue
                }
                i += 1
                continue
            }
            if inTripleSingle {
                out.append(ch)
                if ch == "'", i + 2 < chars.count, chars[i + 1] == "'", chars[i + 2] == "'" {
                    out.append(chars[i + 1]); out.append(chars[i + 2])
                    inTripleSingle = false
                    i += 3
                    continue
                }
                i += 1
                continue
            }
            if inDouble {
                out.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                i += 1
                continue
            }
            if inSingle {
                out.append(ch)
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if ch == "#" { break }
            if ch == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                out.append("\"\"\"")
                inTripleDouble = true
                i += 3
                continue
            }
            if ch == "'", i + 2 < chars.count, chars[i + 1] == "'", chars[i + 2] == "'" {
                out.append("'''")
                inTripleSingle = true
                i += 3
                continue
            }
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            out.append(ch)
            i += 1
        }
        return out
    }

    private static func findAssignmentEquals(in trimmedLine: String) -> String.Index? {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex {
            let ch = trimmedLine[idx]
            if escaped { escaped = false }
            else if ch == "\\" && inDouble { escaped = true }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "=" && !inDouble && !inSingle { return idx }
            idx = trimmedLine.index(after: idx)
        }
        return nil
    }

    private static func parseTOMLKeyPath(_ raw: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var escaped = false
        for ch in raw {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "." && !inDouble && !inSingle {
                segments.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(ch)
        }
        segments.append(current.trimmingCharacters(in: .whitespaces))
        return segments
    }

    /// Parses a TOML `[table.path]` header (returning `[]` for `[[array]]`, `nil` for non-header lines).
    private static func parseTOMLTableHeader(_ trimmedLine: String) -> [String]? {
        guard trimmedLine.hasPrefix("["), trimmedLine.hasSuffix("]") else { return nil }
        if trimmedLine.hasPrefix("[[") && trimmedLine.hasSuffix("]]") {
            return []
        }
        let inner = String(trimmedLine.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        return parseTOMLKeyPath(inner)
    }

    /// Decodes a single-line or multiline TOML basic (`"..."`/`"""..."""`) or literal (`'...'`/`'''...'''`) string value.
    private static func parseTOMLStringValue(_ rawValue: String) -> String? {
        let s = stripTOMLCommentSingleLine(rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\"\"\""), s.hasSuffix("\"\"\""), s.count >= 6 {
            var body = String(s.dropFirst(3).dropLast(3))
            if body.hasPrefix("\n") { body.removeFirst() }
            return unescapeTOMLBasicString(body)
        }
        if s.hasPrefix("'''"), s.hasSuffix("'''"), s.count >= 6 {
            var body = String(s.dropFirst(3).dropLast(3))
            if body.hasPrefix("\n") { body.removeFirst() }
            return body
        }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 {
            return unescapeTOMLBasicString(String(s.dropFirst().dropLast()))
        }
        if s.hasPrefix("'"), s.hasSuffix("'"), s.count >= 2 {
            return String(s.dropFirst().dropLast())
        }
        return nil
    }

    private static func unescapeTOMLBasicString(_ body: String) -> String? {
        let chars = Array(body)
        var i = 0
        var out = ""
        while i < chars.count {
            let ch = chars[i]
            if ch != "\\" {
                out.append(ch)
                i += 1
                continue
            }
            guard i + 1 < chars.count else { return nil }
            let next = chars[i + 1]
            switch next {
            case "\\": out.append("\\"); i += 2
            case "\"": out.append("\""); i += 2
            case "b": out.append("\u{08}"); i += 2
            case "t": out.append("\t"); i += 2
            case "n": out.append("\n"); i += 2
            case "f": out.append("\u{0C}"); i += 2
            case "r": out.append("\r"); i += 2
            case "u":
                guard i + 5 < chars.count else { return nil }
                let hex = String(chars[(i + 2)...(i + 5)])
                guard let val = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(val) else { return nil }
                out.unicodeScalars.append(scalar)
                i += 6
            case "U":
                guard i + 9 < chars.count else { return nil }
                let hex = String(chars[(i + 2)...(i + 9)])
                guard let val = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(val) else { return nil }
                out.unicodeScalars.append(scalar)
                i += 10
            default:
                return nil
            }
        }
        return out
    }
}
