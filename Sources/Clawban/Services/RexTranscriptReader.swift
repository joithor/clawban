import Darwin
import Foundation

/// Runtime-neutral transcript source for the Mate Panel (`MateChat.forAgent` in PR 6).
protocol MateTranscriptSource: Sendable {
    func readUpdates() async -> [TranscriptItem]
}

/// Tier 3 Rex transcript reader:
/// - For Claude Code with a Tier 1 `transcriptPath`: strictly confines reads via `realpath` + trailing-slash check
///   to `~/.claude/projects/<projectSubdir>/` with component-wise `O_NOFOLLOW`, incremental byte offset, 1 MB chunk cap,
///   256 KB max line cap, max 300 initial items, 6000-char tool output cap, and `SecretRedactor`.
/// - For Codex, `agy`, or hookless panes: throttled (`>= 2 s`), `64 KB`-capped, `SecretRedactor`-scrubbed
///   `rex capture --trim --unwrap`.
final class RexTranscriptReader: MateTranscriptSource, @unchecked Sendable {
    static let maxChunkBytes = 1 * 1024 * 1024
    static let maxLineBytes = 256 * 1024
    static let maxInitialItems = 300
    static let captureMinInterval: TimeInterval = 2.0
    static let captureTailBytes = 64 * 1024

    static var defaultClaudeProjectsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects", isDirectory: true)
    }

    private let lock = NSLock()
    private let workspaceRoot: String
    private let sessionID: String
    private let blockID: String
    private let cli: RexCLIProvider
    private let claudeProjectsRoot: URL
    private let redactor: SecretRedactor
    private let captureProvider: @Sendable (_ sessionID: String, _ blockID: String) async throws -> String
    private let transcriptPathProvider: @Sendable () -> String?
    private let now: @Sendable () -> Date

    // Incremental JSONL reader state
    private var trackedPath: String?
    private var byteOffset: UInt64 = 0
    private var nextOrdinal = 1
    private var cachedItems: [TranscriptItem] = []
    private var lastCaptureAt: Date = .distantPast
    private var lastCaptureItems: [TranscriptItem] = []

    init(
        workspaceRoot: String,
        sessionID: String,
        blockID: String,
        cli: RexCLIProvider,
        claudeProjectsRoot: URL = RexTranscriptReader.defaultClaudeProjectsRoot,
        redactor: SecretRedactor = .shared,
        transcriptPathProvider: @escaping @Sendable () -> String? = { nil },
        captureProvider: @escaping @Sendable (_ sessionID: String, _ blockID: String) async throws -> String = { sid, bid in
            try await RexClient().capture(sessionID: sid, blockID: bid)
        },
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.workspaceRoot = workspaceRoot
        self.sessionID = sessionID
        self.blockID = blockID
        self.cli = cli
        self.claudeProjectsRoot = claudeProjectsRoot
        self.redactor = redactor
        self.transcriptPathProvider = transcriptPathProvider
        self.captureProvider = captureProvider
        self.now = now
    }

    // MARK: - Strict project-subdir confinement + component-wise O_NOFOLLOW

    /// Claude Code maps a workspace path `/Users/alice/foo` to `~/.claude/projects/-Users-alice-foo`.
    static func claudeProjectSubdirName(forWorkspaceRoot workspaceRoot: String) -> String {
        let canonical = TrustedBinaryLocator.canonicalPath(workspaceRoot)
            ?? URL(fileURLWithPath: workspaceRoot).standardizedFileURL.path
        return canonical.replacingOccurrences(of: "/", with: "-")
    }

    /// Validates that `candidatePath` resolves inside `<claudeProjectsRoot>/<projectSubdir>/` (never another project!)
    /// and opens the target file via component-wise `O_NOFOLLOW` so symlinks at any level are rejected.
    static func openConfinedClaudeTranscript(
        candidatePath: String,
        workspaceRoot: String,
        claudeProjectsRoot: URL = defaultClaudeProjectsRoot
    ) -> Int32? {
        guard candidatePath.hasPrefix("/"), !candidatePath.utf8.contains(0) else { return nil }
        guard let canonicalRoot = TrustedBinaryLocator.canonicalPath(claudeProjectsRoot.path) else { return nil }
        let subdirName = claudeProjectSubdirName(forWorkspaceRoot: workspaceRoot)
        guard !subdirName.isEmpty, !subdirName.contains("/"), subdirName != ".", subdirName != ".." else { return nil }

        let expectedSubdirPath = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
            .appendingPathComponent(subdirName, isDirectory: true).path
        guard let canonicalSubdir = TrustedBinaryLocator.canonicalPath(expectedSubdirPath) else { return nil }
        let requiredPrefix = canonicalSubdir.hasSuffix("/") ? canonicalSubdir : canonicalSubdir + "/"

        guard let canonicalCandidate = TrustedBinaryLocator.canonicalPath(candidatePath),
              canonicalCandidate.hasPrefix(requiredPrefix) else {
            return nil
        }

        // Open component-by-component with O_NOFOLLOW starting from canonicalSubdir.
        let rel = String(canonicalCandidate.dropFirst(requiredPrefix.count))
        let components = rel.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }

        var currentFD = Darwin.open(canonicalSubdir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard currentFD >= 0 else { return nil }

        for (idx, comp) in components.enumerated() {
            let isLast = idx == components.count - 1
            let flags = isLast ? (O_RDONLY | O_NOFOLLOW | O_NONBLOCK) : (O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            let nextFD = openat(currentFD, comp, flags)
            Darwin.close(currentFD)
            guard nextFD >= 0 else { return nil }
            currentFD = nextFD
        }

        var st = stat()
        guard fstat(currentFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            Darwin.close(currentFD)
            return nil
        }
        return currentFD
    }

    // MARK: - MateTranscriptSource

    func readUpdates() async -> [TranscriptItem] {
        if cli == .claude, let path = transcriptPathProvider(), !path.isEmpty {
            if let items = readClaudeJSONL(at: path) {
                return items
            }
        }
        return await readThrottledCapture()
    }

    func readClaudeJSONL(at candidatePath: String) -> [TranscriptItem]? {
        guard let fd = Self.openConfinedClaudeTranscript(
            candidatePath: candidatePath,
            workspaceRoot: workspaceRoot,
            claudeProjectsRoot: claudeProjectsRoot
        ) else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 0 else { return nil }
        let fileSize = UInt64(st.st_size)

        let offset: UInt64 = lock.withLock {
            if trackedPath != candidatePath || fileSize < byteOffset {
                trackedPath = candidatePath
                byteOffset = 0
                nextOrdinal = 1
                cachedItems = []
            }
            return byteOffset
        }

        if fileSize == offset {
            return lock.withLock { cachedItems }
        }

        let toRead = Int(min(UInt64(Self.maxChunkBytes), fileSize - offset))
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        var buf = Data(count: toRead)
        var totalRead = 0
        let readOK: Bool = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while totalRead < toRead {
                let n = Darwin.read(fd, base.advanced(by: totalRead), toRead - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else {
                    if errno == EINTR { continue }
                    return false
                }
            }
            return true
        }
        guard readOK else { return nil }
        buf.count = totalRead

        // Advance only through the last complete newline so partial lines aren't dropped.
        guard let lastNewline = buf.lastIndex(of: 0x0A) else {
            return lock.withLock { cachedItems }
        }
        let completeSlice = buf[buf.startIndex...lastNewline]
        let consumedBytes = UInt64(completeSlice.count)

        var newItems: [TranscriptItem] = []
        var cursor = completeSlice.startIndex
        var localOrdinal = lock.withLock { nextOrdinal }

        while cursor < completeSlice.endIndex {
            guard let nl = completeSlice[cursor..<completeSlice.endIndex].firstIndex(of: 0x0A) else { break }
            let lineData = completeSlice[cursor..<nl]
            cursor = completeSlice.index(after: nl)
            guard !lineData.isEmpty, lineData.count <= Self.maxLineBytes else { continue }
            if let parsed = parseClaudeJSONLLine(Data(lineData), startingOrdinal: &localOrdinal) {
                newItems += parsed
            }
        }

        return lock.withLock {
            byteOffset += consumedBytes
            nextOrdinal = localOrdinal
            cachedItems.append(contentsOf: newItems)
            if cachedItems.count > Self.maxInitialItems {
                cachedItems = Array(cachedItems.suffix(Self.maxInitialItems))
            }
            return cachedItems
        }
    }

    private func parseClaudeJSONLLine(_ data: Data, startingOrdinal ordinal: inout Int) -> [TranscriptItem]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let updatedAt = (obj["timestamp"] as? String) ?? ""
        let uuid = (obj["uuid"] as? String) ?? "line-\(ordinal)"
        let type = (obj["type"] as? String) ?? ""
        guard let message = obj["message"] as? [String: Any] else { return nil }
        let role = (message["role"] as? String) ?? type
        let isUser = role == "user"

        var items: [TranscriptItem] = []

        if let plainText = message["content"] as? String {
            let clean = redactor.redact(plainText).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                items.append(TranscriptItem(
                    id: "\(uuid)-0",
                    ordinal: ordinal,
                    status: .completed,
                    streaming: false,
                    updatedAt: updatedAt,
                    kind: .message(isUser: isUser, text: capOutput(clean), images: [], fromAgent: false)
                ))
                ordinal += 1
            }
            return items
        }

        guard let blocks = message["content"] as? [[String: Any]] else { return nil }
        for (idx, block) in blocks.enumerated() {
            let bType = (block["type"] as? String) ?? ""
            switch bType {
            case "text":
                if let raw = block["text"] as? String {
                    let clean = redactor.redact(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        items.append(TranscriptItem(
                            id: "\(uuid)-\(idx)",
                            ordinal: ordinal,
                            status: .completed,
                            streaming: false,
                            updatedAt: updatedAt,
                            kind: .message(isUser: isUser, text: capOutput(clean), images: [], fromAgent: false)
                        ))
                        ordinal += 1
                    }
                }
            case "thinking":
                if let raw = block["thinking"] as? String {
                    let clean = redactor.redact(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        items.append(TranscriptItem(
                            id: "\(uuid)-\(idx)",
                            ordinal: ordinal,
                            status: .completed,
                            streaming: false,
                            updatedAt: updatedAt,
                            kind: .reasoning(text: capOutput(clean))
                        ))
                        ordinal += 1
                    }
                }
            case "tool_use":
                let name = (block["name"] as? String) ?? "tool"
                let inputStr: String? = (block["input"]).flatMap { inp -> String? in
                    guard JSONSerialization.isValidJSONObject(inp),
                          let d = try? JSONSerialization.data(withJSONObject: inp, options: [.sortedKeys]) else { return nil }
                    return capOutput(redactor.redact(String(decoding: d, as: UTF8.self)))
                }
                let kind: TranscriptTool.Kind = name.lowercased().contains("bash") ? .command
                    : name.lowercased().contains("edit") || name.lowercased().contains("write") ? .edit
                    : name.hasPrefix("mcp__") || name.hasPrefix("clawban_") ? .mcp : .other
                items.append(TranscriptItem(
                    id: "\(uuid)-\(idx)",
                    ordinal: ordinal,
                    status: .completed,
                    streaming: false,
                    updatedAt: updatedAt,
                    kind: .tool(TranscriptTool(kind: kind, summary: name, input: inputStr, output: nil, page: nil))
                ))
                ordinal += 1
            case "tool_result":
                let rawOut: String
                if let s = block["content"] as? String {
                    rawOut = s
                } else if let arr = block["content"] as? [[String: Any]] {
                    rawOut = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    rawOut = ""
                }
                let clean = capOutput(redactor.redact(rawOut).trimmingCharacters(in: .whitespacesAndNewlines))
                if !clean.isEmpty {
                    items.append(TranscriptItem(
                        id: "\(uuid)-\(idx)",
                        ordinal: ordinal,
                        status: .completed,
                        streaming: false,
                        updatedAt: updatedAt,
                        kind: .tool(TranscriptTool(kind: .other, summary: "Tool result", input: nil, output: clean, page: nil))
                    ))
                    ordinal += 1
                }
            default:
                break
            }
        }
        return items
    }

    private func capOutput(_ text: String) -> String {
        text.count > MateTranscript.outputCap
            ? String(text.prefix(MateTranscript.outputCap)) + "\n… (\(text.count - MateTranscript.outputCap) more characters)"
            : text
    }

    // MARK: - Throttled, capped, redacted `rex capture --trim --unwrap` fallback

    private func readThrottledCapture() async -> [TranscriptItem] {
        let current = now()
        let cached: [TranscriptItem]? = lock.withLock {
            if current.timeIntervalSince(lastCaptureAt) < Self.captureMinInterval {
                return lastCaptureItems
            }
            return nil
        }
        if let cached { return cached }

        guard let raw = try? await captureProvider(sessionID, blockID) else {
            return lock.withLock { lastCaptureItems }
        }
        // Cap to last 64 KB BEFORE redaction so memory stays bounded.
        let tailData = Data(raw.utf8.suffix(Self.captureTailBytes))
        let tailStr = String(decoding: tailData, as: UTF8.self)
        let redacted = redactor.redact(tailStr).trimmingCharacters(in: .whitespacesAndNewlines)
        let items: [TranscriptItem] = redacted.isEmpty ? [] : [
            TranscriptItem(
                id: "rex-capture-\(blockID)",
                ordinal: 1,
                status: .running,
                streaming: true,
                updatedAt: ISO8601DateFormatter().string(from: current),
                kind: .message(isUser: false, text: redacted, images: [], fromAgent: false)
            ),
        ]
        lock.withLock {
            lastCaptureAt = current
            lastCaptureItems = items
        }
        return items
    }
}
