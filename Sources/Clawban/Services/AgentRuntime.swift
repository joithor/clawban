import Darwin
import Foundation
import Security

/// Feature flags advertised by an `AgentRuntime`.
struct RuntimeCapabilities: OptionSet, Sendable {
    let rawValue: Int
    static let unsettle = RuntimeCapabilities(rawValue: 1 << 0)
    static let retitle = RuntimeCapabilities(rawValue: 1 << 1)
    static let steerSend = RuntimeCapabilities(rawValue: 1 << 2)
    static let waitingRequestForms = RuntimeCapabilities(rawValue: 1 << 3)
    static let nativeWorktrees = RuntimeCapabilities(rawValue: 1 << 4)
}

/// Runtime-neutral inputs for launching a card, mate, or minion agent.
struct AgentStartRequest: Sendable {
    var cardID: UUID?
    var boardID: UUID
    var boardName: String
    var title: String?
    var prompt: String
    var baseBranch: String?
    var branch: String?
    var useWorktree: Bool
    var t3ProjectID: String?
    var t3Model: T3ModelChoice?
    var rexWorkspace: RexWorkspaceLink?
    var rexCLI: RexCLIProvider?
    var rexModel: String?
    var allowSlashPassthrough: Bool = false
}

/// Output of starting a new agent session/thread/pane.
struct AgentStartResult: Sendable {
    var threadID: String
    var link: String?
    var runtime: AgentRuntimeKind
    var rex: RexAgentRef? = nil
    var branch: String? = nil
    var worktreePath: String? = nil
}

/// Point-in-time status snapshot returned by a runtime.
/// `pullRequests` is optional so runtimes that discover PRs asynchronously (Rex via GitHub GraphQL)
/// never clobber previously discovered `CardAgent.pullRequests` on routine status refreshes.
struct AgentSnapshot: Sendable {
    var threadID: String
    var runtime: AgentRuntimeKind
    var link: String? = nil
    var status: AgentStatus
    var pendingRequestCount: Int = 0
    var waitingRequest: String? = nil
    var waitingKind: T3RequestKind? = nil
    var backgroundWork: String? = nil
    var branch: String? = nil
    var worktreePath: String? = nil
    var pullRequests: [PullRequestRef]? = nil
    var lastAssistantMessage: String? = nil
    var updatedAt: Date? = nil
    var settled: Bool? = nil
    var title: String? = nil
    var failure: String? = nil
    var failedAt: Date? = nil
    var lastFinishedAt: Date? = nil
    var rex: RexAgentRef? = nil

    init(
        threadID: String,
        runtime: AgentRuntimeKind,
        link: String? = nil,
        status: AgentStatus,
        pendingRequestCount: Int = 0,
        waitingRequest: String? = nil,
        waitingKind: T3RequestKind? = nil,
        backgroundWork: String? = nil,
        branch: String? = nil,
        worktreePath: String? = nil,
        pullRequests: [PullRequestRef]? = nil,
        lastAssistantMessage: String? = nil,
        updatedAt: Date? = nil,
        settled: Bool? = nil,
        title: String? = nil,
        failure: String? = nil,
        failedAt: Date? = nil,
        lastFinishedAt: Date? = nil,
        rex: RexAgentRef? = nil
    ) {
        self.threadID = threadID
        self.runtime = runtime
        self.link = link
        self.status = status
        self.pendingRequestCount = pendingRequestCount
        self.waitingRequest = waitingRequest
        self.waitingKind = waitingKind
        self.backgroundWork = backgroundWork
        self.branch = branch
        self.worktreePath = worktreePath
        self.pullRequests = pullRequests
        self.lastAssistantMessage = lastAssistantMessage
        self.updatedAt = updatedAt
        self.settled = settled
        self.title = title
        self.failure = failure
        self.failedAt = failedAt
        self.lastFinishedAt = lastFinishedAt
        self.rex = rex
    }

    init(t3 snap: T3ThreadSnapshot, waiting: T3WaitingRequests.Waiting? = nil, backgroundWork: String? = nil) {
        self.threadID = snap.threadID
        self.runtime = .t3
        self.link = snap.link
        self.status = snap.status
        self.pendingRequestCount = snap.pendingRequestCount
        self.waitingRequest = (waiting?.count ?? 0) > 0 ? (waiting?.title ?? "Needs your input") : nil
        self.waitingKind = self.waitingRequest == nil ? nil : waiting?.kind
        self.backgroundWork = snap.status.isActive ? nil : backgroundWork
        self.branch = snap.branch
        self.worktreePath = snap.worktreePath
        self.pullRequests = snap.pullRequests
        self.lastAssistantMessage = snap.lastAssistantMessage
        self.updatedAt = snap.updatedAt
        self.settled = snap.settled
        self.title = snap.title
    }
}

/// Backend runtime that manages coding agents (T3 Code or Rex).
protocol AgentRuntime: Sendable {
    var kind: AgentRuntimeKind { get }
    var capabilities: RuntimeCapabilities { get }
    var isInstalled: Bool { get }
    func start(_ request: AgentStartRequest) async throws -> AgentStartResult
    func snapshot(for agent: CardAgent) async throws -> AgentSnapshot
    func send(to agent: CardAgent, message: String, automated: Bool) async throws
    func settle(agent: CardAgent, settled: Bool, removeWorktree: Bool) async throws
    func open(agent: CardAgent) async -> String?
}

/// Central registry for available agent runtimes plus opt-in Rex runtime resolution.
final class RuntimeRegistry: @unchecked Sendable {
    static let rexEnabledKey = "rexEnabled"

    private let lock = NSLock()
    private var runtimes: [AgentRuntimeKind: any AgentRuntime]
    private let rexEnabledChecker: (@Sendable () -> Bool)?

    init(
        runtimes: [any AgentRuntime] = [T3Runtime()],
        rexEnabledChecker: (@Sendable () -> Bool)? = nil
    ) {
        var map: [AgentRuntimeKind: any AgentRuntime] = [:]
        for rt in runtimes { map[rt.kind] = rt }
        self.runtimes = map
        self.rexEnabledChecker = rexEnabledChecker
    }

    func register(_ runtime: any AgentRuntime) {
        lock.withLock { runtimes[runtime.kind] = runtime }
    }

    func runtime(for kind: AgentRuntimeKind) -> (any AgentRuntime)? {
        if kind == .rex, let check = rexEnabledChecker, !check() { return nil }
        return lock.withLock { runtimes[kind] }
    }

    /// Returns the registered runtime instance ignoring `rexEnabledChecker` (for cleanup/stop on toggle-off/exit).
    func registeredRuntimeIgnoringGate(for kind: AgentRuntimeKind) -> (any AgentRuntime)? {
        lock.withLock { runtimes[kind] }
    }

    func runtime(for agent: CardAgent) -> (any AgentRuntime)? {
        runtime(for: agent.effectiveRuntime)
    }

    func runtime(for card: Card, board: Board?) -> (any AgentRuntime)? {
        let kind = card.agent?.effectiveRuntime ?? card.effectiveRuntime ?? board?.effectiveRuntime ?? .t3
        return runtime(for: kind)
    }

    /// Whether Rex runtime support is enabled. Always defaults to `false` until explicitly enabled (D1).
    static func rexEnabled(defaults: UserDefaults = .standard, t3Installed: Bool = T3Client.isInstalled) -> Bool {
        if defaults.object(forKey: rexEnabledKey) != nil {
            return defaults.bool(forKey: rexEnabledKey)
        }
        return false
    }

    /// Unified interactive runtime choice for a board (or unlinked board) across QuickTask, CardDetail, BoardView,
    /// and BoardSettingsSheet.
    static func interactiveRuntime(for board: Board?, defaults: UserDefaults = .standard,
                                   t3Installed: Bool = T3Client.isInstalled) -> AgentRuntimeKind {
        if board?.rex != nil { return .rex }
        if board?.t3 != nil { return .t3 }
        return rexEnabled(defaults: defaults, t3Installed: t3Installed) ? .rex : .t3
    }
}

/// Unified opener across T3 and Rex agents. All 15 runtime-routed UI open sites dispatch here.
enum AgentOpener {
    /// Pluggable Rex focus hook wired by `RexClient` in `ClawbanApp`. Returns an actionable warning banner if needed.
    @MainActor static var rexFocusHandler: (@Sendable (_ sessionID: String, _ blockID: String) async -> String?)? = nil
    /// Pluggable T3 opener (defaults to `T3Client.open`, replaceable in unit tests).
    @MainActor static var t3OpenHandler: (@MainActor (_ link: String) -> Void) = { T3Client.open(link: $0) }

    static func canOpen(agent: CardAgent) -> Bool {
        switch agent.effectiveRuntime {
        case .t3: agent.link?.isEmpty == false
        case .rex: agent.rex != nil
        }
    }

    static func canOpen(mate: MateLink, fallbackLink: String? = nil) -> Bool {
        switch mate.effectiveRuntime {
        case .t3: (fallbackLink ?? mate.link)?.isEmpty == false
        case .rex: mate.rex != nil
        }
    }

    static func openLabel(for runtime: AgentRuntimeKind) -> String {
        runtime == .rex ? "Open in Rex" : "Open in T3"
    }

    @MainActor
    @discardableResult
    static func open(agent: CardAgent) async -> String? {
        switch agent.effectiveRuntime {
        case .t3:
            if let link = agent.link, !link.isEmpty {
                t3OpenHandler(link)
            }
            return nil
        case .rex:
            guard let rex = agent.rex else { return "Missing Rex session coordinates for this agent." }
            return await openRex(sessionID: rex.sessionID, blockID: rex.blockID)
        }
    }

    /// Opens a card's agent (T3 thread or Rex pane), clears unread finish state, and surfaces any Remote Control
    /// warning on `store.notice`. Falls back to selecting the card on its board if no open coordinates exist.
    @MainActor
    @discardableResult
    static func open(card: Card, store: AppStore) async -> String? {
        if card.agent?.hasUnreadFinish() == true {
            store.markFinishRead(cardID: card.id)
        }
        guard let agent = card.agent, canOpen(agent: agent) else {
            store.selectedBoardID = card.boardID
            store.selectedCardID = card.id
            return nil
        }
        let warning = await open(agent: agent)
        if let warning, !warning.isEmpty {
            store.notice = warning
        }
        return warning
    }

    /// Opens a board's mate or minion (T3 thread or Rex pane) and surfaces any warning to `store?.notice`.
    @MainActor
    @discardableResult
    static func open(mate: MateLink, fallbackLink: String? = nil, store: AppStore? = nil) async -> String? {
        switch mate.effectiveRuntime {
        case .t3:
            if let link = fallbackLink ?? mate.link, !link.isEmpty {
                t3OpenHandler(link)
            }
            return nil
        case .rex:
            guard let rex = mate.rex else {
                let msg = "Missing Rex session coordinates for this mate."
                store?.notice = msg
                return msg
            }
            let warning = await openRex(sessionID: rex.sessionID, blockID: rex.blockID)
            if let warning, !warning.isEmpty {
                store?.notice = warning
            }
            return warning
        }
    }

    @MainActor
    static func openT3Link(_ link: String) {
        guard !link.isEmpty else { return }
        t3OpenHandler(link)
    }

    @MainActor
    @discardableResult
    static func openRex(sessionID: String, blockID: String) async -> String? {
        guard let handler = rexFocusHandler else { return "Rex runtime is not enabled." }
        return await handler(sessionID, blockID)
    }
}

/// Low-level atomic `0600` file writes and `0700` directory creation using `openat(O_DIRECTORY|O_NOFOLLOW)` + `renameat`
/// to prevent symlink/TOCTOU attacks on token, config, prompt, and hook files.
enum SecureFileIO {
    struct IOError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func randomHex(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Ensures `dir` exists and has mode `0700` using a symlink-safe `O_DIRECTORY | O_NOFOLLOW` descriptor.
    static func ensurePrivateDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let fd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw IOError(message: "Refusing non-directory or symlink path \(dir.path): \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        guard fchmod(fd, 0o700) == 0 else {
            throw IOError(message: "Couldn't set 0700 on \(dir.path): \(String(cString: strerror(errno)))")
        }
    }

    /// Writes `data` atomically to `url` with `0600` permissions via `openat(O_DIRECTORY|O_NOFOLLOW)` + `O_EXCL` temp
    /// file + `renameat`. Refuses symlinks at the directory or destination path.
    static func writeAtomicPrivate(_ data: Data, to url: URL, ensureDirMode: Bool = true) throws {
        let dir = url.deletingLastPathComponent()
        let fileName = url.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/") else {
            throw IOError(message: "Invalid file name for atomic write.")
        }
        if ensureDirMode {
            try ensurePrivateDirectory(dir)
        } else if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            throw IOError(message: "Couldn't open directory \(dir.path) safely: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(dirFD) }

        var dstStat = stat()
        if fstatat(dirFD, fileName, &dstStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (dstStat.st_mode & S_IFMT) == S_IFREG else {
                throw IOError(message: "Refusing to overwrite non-regular file at \(url.path)")
            }
        }

        let tmpName = ".\(fileName).\(randomHex(byteCount: 8)).tmp"
        let tmpFD = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard tmpFD >= 0 else {
            throw IOError(message: "Couldn't create temp file in \(dir.path): \(String(cString: strerror(errno)))")
        }

        var wroteAll = false
        defer {
            Darwin.close(tmpFD)
            if !wroteAll { _ = unlinkat(dirFD, tmpName, 0) }
        }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(tmpFD, base.advanced(by: offset), remaining)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw IOError(message: "Write failed for \(url.path): \(String(cString: strerror(errno)))")
                }
                offset += n
                remaining -= n
            }
        }
        _ = fchmod(tmpFD, 0o600)

        guard renameat(dirFD, tmpName, dirFD, fileName) == 0 else {
            throw IOError(message: "Atomic rename failed for \(url.path): \(String(cString: strerror(errno)))")
        }
        wroteAll = true
    }

    /// Constant-time byte comparison for bearer tokens and secrets.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        var diff: UInt8 = ab.count == bb.count ? 0 : 1
        let maxLen = max(ab.count, bb.count)
        for i in 0..<maxLen {
            let x: UInt8 = i < ab.count ? ab[i] : 0
            let y: UInt8 = i < bb.count ? bb[i] : 0
            diff |= x ^ y
        }
        return diff == 0
    }
}
