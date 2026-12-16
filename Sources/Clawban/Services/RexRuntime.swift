import Darwin
import Foundation
import os

/// Metadata-only audit log for Rex execution & MCP authorization events (`0600` file inside `0700` dir, 5 MiB × 2).
final class RexAuditLog: @unchecked Sendable {
    static let shared = RexAuditLog()
    static let maxFileBytes: UInt64 = 5 * 1024 * 1024

    static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Clawban", isDirectory: true)
            .appendingPathComponent("rex-audit.log")
    }

    private let logURL: URL
    private let maxBytes: UInt64
    private let lock = NSLock()
    private let osLog = Logger(subsystem: "Clawban", category: "RexAudit")

    init(logURL: URL = RexAuditLog.defaultLogURL, maxBytes: UInt64 = RexAuditLog.maxFileBytes) {
        self.logURL = logURL
        self.maxBytes = maxBytes
    }

    /// Writes one metadata-only JSON line (never raw tokens, prompts, or message content).
    func record(
        event: String,
        role: String? = nil,
        boardID: UUID? = nil,
        cardID: UUID? = nil,
        agentID: String? = nil,
        sessionID: String? = nil,
        blockID: String? = nil,
        cli: String? = nil,
        tool: String? = nil,
        reason: String? = nil
    ) {
        var entry: [String: String] = [
            "ts": ISO8601DateFormatter().string(from: .now),
            "event": event,
        ]
        if let role { entry["role"] = role }
        if let boardID { entry["board_id"] = boardID.uuidString }
        if let cardID { entry["card_id"] = cardID.uuidString }
        if let agentID { entry["agent_id"] = agentID }
        if let sessionID { entry["session_id"] = sessionID }
        if let blockID { entry["block_id"] = blockID }
        if let cli { entry["cli"] = cli }
        if let tool { entry["tool"] = tool }
        if let reason { entry["reason"] = String(reason.prefix(200)) }

        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return
        }
        let line = data + Data("\n".utf8)
        let summary = String(decoding: data, as: UTF8.self)
        osLog.info("\(summary, privacy: .private)")

        lock.withLock {
            appendLocked(line)
        }
    }

    private func appendLocked(_ line: Data) {
        let dir = logURL.deletingLastPathComponent()
        let fileName = logURL.lastPathComponent
        let rotatedName = fileName + ".1"
        do {
            try SecureFileIO.ensurePrivateDirectory(dir)
        } catch {
            return
        }
        let dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return }
        defer { Darwin.close(dirFD) }

        var st = stat()
        if fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else { return }
            if UInt64(max(0, st.st_size)) + UInt64(line.count) > maxBytes {
                _ = renameat(dirFD, fileName, dirFD, rotatedName)
            }
        }

        let fd = openat(dirFD, fileName, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = fchmod(fd, 0o600)

        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                offset += n
                remaining -= n
            }
        }
    }
}

/// First-class opt-in `AgentRuntime` backed by `RexClient`, `WorktreeManager`, `CLIModelCatalog`, and `ScopedTokenStore`.
final class RexRuntime: AgentRuntime, @unchecked Sendable {
    let kind: AgentRuntimeKind = .rex
    let capabilities: RuntimeCapabilities = []

    enum RuntimeError: LocalizedError {
        case missingWorkspace
        case cliNotInstalled(RexCLIProvider)
        case missingRexRef
        case unsettleUnsupported
        case dirtyWorktree(String)
        case multiPaneWindow(Int)

        var errorDescription: String? {
            switch self {
            case .missingWorkspace:
                return "This board or card has no Rex workspace configured."
            case .cliNotInstalled(let cli):
                return "\(cli.rawValue) CLI was not found in a trusted directory."
            case .missingRexRef:
                return "Missing Rex session/block coordinates on this agent."
            case .unsettleUnsupported:
                return "Rex panes cannot be unsettled; start or re-attach a pane instead."
            case .dirtyWorktree(let path):
                return "Worktree at \(path) has uncommitted changes; not removing automatically."
            case .multiPaneWindow(let count):
                return "Rex window has \(count) panes; close the extra panes in Rex or detach this card."
            }
        }
    }

    let rexClient: RexClient
    let tokenStore: ScopedTokenStore
    let telemetry: RexTelemetry
    let auditLog: RexAuditLog
    let promptsDirectory: URL
    private let cliBinaryResolver: @Sendable (RexCLIProvider) -> String?
    private let defaults: UserDefaults
    private let tier1StateProvider: @Sendable (_ agentID: String, _ blockID: String) -> RexTier1HookState?
    private let worktreeCreator: @Sendable (_ repoRoot: String, _ branch: String, _ baseBranch: String, _ useClove: Bool, _ approveSteps: Bool) async throws -> WorktreeManager.CreatedWorktree
    private let worktreeRemover: @Sendable (_ repoRoot: String, _ worktreePath: String, _ kind: WorktreeKind, _ approveSteps: Bool, _ keepForks: Bool) async throws -> Void
    private let worktreeDirtyChecker: @Sendable (_ worktreePath: String) async -> Bool

    init(
        rexClient: RexClient = RexClient(),
        tokenStore: ScopedTokenStore = ScopedTokenStore(),
        telemetry: RexTelemetry = RexTelemetry(),
        auditLog: RexAuditLog = .shared,
        promptsDirectory: URL = CLIModelCatalog.defaultPromptsDirectory,
        cliBinaryResolver: @escaping @Sendable (RexCLIProvider) -> String? = { TrustedBinaryLocator.locateCLI($0) },
        defaults: UserDefaults = .standard,
        tier1StateProvider: (@Sendable (_ agentID: String, _ blockID: String) -> RexTier1HookState?)? = nil,
        worktreeCreator: @escaping @Sendable (_ repoRoot: String, _ branch: String, _ baseBranch: String, _ useClove: Bool, _ approveSteps: Bool) async throws -> WorktreeManager.CreatedWorktree = { repo, branch, base, useClove, approve in
            try await WorktreeManager.create(repoRoot: repo, branch: branch, baseBranch: base, useClove: useClove, approveCloveSteps: approve)
        },
        worktreeRemover: @escaping @Sendable (_ repoRoot: String, _ worktreePath: String, _ kind: WorktreeKind, _ approveSteps: Bool, _ keepForks: Bool) async throws -> Void = { repo, path, kind, approve, keepForks in
            try await WorktreeManager.remove(repoRoot: repo, worktreePath: path, kind: kind, approveCloveSteps: approve, keepForks: keepForks)
        },
        worktreeDirtyChecker: @escaping @Sendable (_ worktreePath: String) async -> Bool = { path in
            await WorktreeManager.isDirty(worktreePath: path)
        }
    ) {
        self.rexClient = rexClient
        self.tokenStore = tokenStore
        self.telemetry = telemetry
        self.auditLog = auditLog
        self.promptsDirectory = promptsDirectory
        self.cliBinaryResolver = cliBinaryResolver
        self.defaults = defaults
        self.tier1StateProvider = tier1StateProvider ?? { agentID, blockID in
            telemetry.effectiveTier1State(agentID: agentID, blockID: blockID)
        }
        self.worktreeCreator = worktreeCreator
        self.worktreeRemover = worktreeRemover
        self.worktreeDirtyChecker = worktreeDirtyChecker
    }

    /// Serializes session lookup + creation per board so concurrent starts never spawn duplicate `clawban-<slug>` sessions.
    private actor BoardSessionSerializer {
        private var inFlight: [UUID: Task<Void, Never>] = [:]

        func run<T: Sendable>(boardID: UUID, operation: @escaping @Sendable () async throws -> T) async throws -> T {
            while let existing = inFlight[boardID] {
                await existing.value
            }
            var result: Result<T, Error>?
            let task = Task<Void, Never> {
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
            }
            inFlight[boardID] = task
            await task.value
            if inFlight[boardID] == task { inFlight[boardID] = nil }
            return try result!.get()
        }
    }

    private let sessionSerializer = BoardSessionSerializer()

    var isInstalled: Bool { rexClient.isInstalled }

    static func generateAgentID() -> String {
        "cb_" + SecureFileIO.randomHex(byteCount: 16)
    }

    /// Sanitizes any user/card string into a safe Rex label (no control chars, never leading `-`).
    static func sanitizeLabel(_ raw: String, fallback: String, maxLength: Int = 48) -> String {
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            let v = s.value
            if v == 0x09 || v == 0x0A || v == 0x0D {
                scalars.append(" ")
            } else if v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F) {
                scalars.append(s)
            }
        }
        var cleaned = String(scalars)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("-") {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.isEmpty { return fallback }
        return String(cleaned.prefix(maxLength))
    }

    static func boardSessionLabel(boardName: String, boardID: UUID, override: String? = nil) -> String {
        if let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let safe = sanitizeLabel(raw, fallback: "", maxLength: 64)
            if !safe.isEmpty { return safe }
        }
        let slug = boardName.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let core = slug.isEmpty ? String(boardID.uuidString.prefix(8).lowercased()) : String(slug.prefix(40))
        return "clawban-\(core)"
    }

    static func windowLabel(for title: String?, fallback: String) -> String {
        sanitizeLabel(title ?? "", fallback: fallback, maxLength: 48)
    }

    /// Resolves the true main repository root for a Clove clone or git worktree (never returns `wtPath` itself).
    static func mainRepoRoot(
        forWorktree wtPath: String,
        kind: WorktreeKind,
        gitPath: String? = TrustedBinaryLocator.locateGit(),
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async -> String? {
        let canonicalWT = TrustedBinaryLocator.canonicalPath(wtPath) ?? URL(fileURLWithPath: wtPath).standardizedFileURL.path
        // Clove clones live under `<repo>.clove/<clone-name>`.
        if kind == .clove {
            let parent = URL(fileURLWithPath: canonicalWT).deletingLastPathComponent().path
            if parent.hasSuffix(".clove") {
                let candidate = String(parent.dropLast(".clove".count))
                if let canon = TrustedBinaryLocator.canonicalPath(candidate), canon != canonicalWT {
                    return canon
                }
            }
        }
        // Git worktrees share `--git-common-dir` pointing to `<main-repo>/.git`.
        if let gitPath {
            let out = await runner(gitPath, ["-C", canonicalWT, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                   nil, nil, nil, 5)
            if out.status == 0, !out.timedOut {
                let common = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !common.isEmpty {
                    let commonURL = URL(fileURLWithPath: common)
                    let candidate = commonURL.lastPathComponent == ".git"
                        ? commonURL.deletingLastPathComponent().path
                        : commonURL.path
                    if let canon = TrustedBinaryLocator.canonicalPath(candidate), canon != canonicalWT {
                        return canon
                    }
                }
            }
        }
        return nil
    }

    // MARK: - AgentRuntime

    func start(_ request: AgentStartRequest) async throws -> AgentStartResult {
        guard let workspace = request.rexWorkspace else { throw RuntimeError.missingWorkspace }
        let cli = request.rexCLI ?? workspace.models?.agent?.cli ?? CLIModelCatalog.defaultCLI(for: .card, defaults: defaults)
        guard let cliPath = cliBinaryResolver(cli) else { throw RuntimeError.cliNotInstalled(cli) }

        var workingDir = workspace.repoPath
        var worktreeKind: WorktreeKind = .none
        var createdBranch: String? = request.branch
        var worktreePath: String?

        if request.useWorktree, let branch = request.branch {
            let wt = try await worktreeCreator(
                workspace.repoPath,
                branch,
                request.baseBranch ?? workspace.baseBranch,
                workspace.useClove,
                workspace.approvesCloveSteps
            )
            workingDir = wt.path
            worktreePath = wt.path
            createdBranch = wt.branch
            worktreeKind = wt.kind
        }

        let agentID = Self.generateAgentID()
        let tokenURL = try tokenStore.issuePendingToken(
            role: .card,
            boardID: request.boardID,
            cardID: request.cardID,
            agentID: agentID
        )

        let model = request.rexModel ?? workspace.models?.agent?.model
        let userArgs = CLIModelCatalog.customArgs(for: cli, defaults: defaults)
        let launch: CLIModelCatalog.LaunchCommand
        do {
            launch = try CLIModelCatalog.buildLaunchCommand(
                cli: cli,
                executablePath: cliPath,
                model: model,
                prompt: request.prompt,
                agentID: agentID,
                promptsDirectory: promptsDirectory,
                userArgs: userArgs,
                allowBlockedUserArgs: false
            )
        } catch {
            tokenStore.revokeToken(agentID: agentID)
            if let wt = worktreePath, worktreeKind != .none {
                try? await worktreeRemover(workspace.repoPath, wt, worktreeKind, workspace.approvesCloveSteps, true)
            }
            throw error
        }

        let sessionLabel = Self.boardSessionLabel(boardName: request.boardName, boardID: request.boardID,
                                                  override: workspace.sessionName)
        let winLabel = Self.windowLabel(for: request.title, fallback: "card-\(agentID.suffix(6))")
        let env: [String: String] = [
            "CLAWBAN_AGENT_ID": agentID,
            "CLAWBAN_TOKEN_FILE": tokenURL.path,
            "CLAWBAN_BOARD_ID": request.boardID.uuidString,
            "CLAWBAN_ROLE": MCPCallerRole.card.rawValue,
            "CLAWBAN_RUNTIME": AgentRuntimeKind.rex.rawValue,
        ]

        let created: RexClient.CreatedWindow
        do {
            let rexClient = self.rexClient
            let cwdCopy = workingDir
            let argvCopy = launch.fullArgv
            created = try await sessionSerializer.run(boardID: request.boardID) {
                let existingSession = (try? await rexClient.listSessions())?.first { $0.label == sessionLabel }
                if let existingSession {
                    return try await rexClient.createWindow(
                        sessionID: existingSession.sessionID,
                        label: winLabel,
                        cwd: cwdCopy,
                        env: env,
                        command: argvCopy,
                        focus: false
                    )
                } else {
                    return try await rexClient.createSession(
                        label: sessionLabel,
                        windowLabel: winLabel,
                        cwd: cwdCopy,
                        env: env,
                        command: argvCopy
                    )
                }
            }
            try tokenStore.activateToken(agentID: agentID, blockID: created.blockID)
        } catch {
            tokenStore.revokeToken(agentID: agentID)
            CLIModelCatalog.deletePromptFile(agentID: agentID, promptsDirectory: promptsDirectory)
            if let wt = worktreePath, worktreeKind != .none {
                try? await worktreeRemover(workspace.repoPath, wt, worktreeKind, workspace.approvesCloveSteps, true)
            }
            throw error
        }

        let rexRef = RexAgentRef(
            agentID: agentID,
            sessionID: created.sessionID,
            windowID: created.windowID,
            blockID: created.blockID,
            cli: cli,
            model: model,
            worktreeKind: worktreeKind,
            paneCount: 1
        )
        auditLog.record(
            event: "spawn",
            role: MCPCallerRole.card.rawValue,
            boardID: request.boardID,
            cardID: request.cardID,
            agentID: agentID,
            sessionID: created.sessionID,
            blockID: created.blockID,
            cli: cli.rawValue
        )
        return AgentStartResult(
            threadID: "rex:\(created.blockID)",
            link: nil,
            runtime: .rex,
            rex: rexRef,
            branch: createdBranch,
            worktreePath: worktreePath
        )
    }

    /// Starts a board's Rex coordinator (`mate` or `minion`) in the board's Rex session (`clawban-<slug>`).
    func startCoordinator(
        role: MCPCallerRole,
        board: Board,
        prompt: String,
        cli overrideCLI: RexCLIProvider? = nil,
        model overrideModel: String? = nil
    ) async throws -> MateLink {
        guard role == .mate || role == .minion else {
            throw RuntimeError.missingWorkspace
        }
        guard let workspace = board.rex else { throw RuntimeError.missingWorkspace }
        let roleDefault: CLIModelCatalog.RoleDefault = role == .mate ? .mate : .minion
        let boardChoice = role == .mate ? workspace.models?.mate : workspace.models?.minion
        let cli = overrideCLI ?? boardChoice?.cli ?? CLIModelCatalog.defaultCLI(for: roleDefault, defaults: defaults)
        let model = overrideModel ?? boardChoice?.model
        guard let cliPath = cliBinaryResolver(cli) else { throw RuntimeError.cliNotInstalled(cli) }

        let agentID = Self.generateAgentID()
        let tokenURL = try tokenStore.issuePendingToken(role: role, boardID: board.id, cardID: nil, agentID: agentID)
        let userArgs = CLIModelCatalog.customArgs(for: cli, defaults: defaults)
        let launch: CLIModelCatalog.LaunchCommand
        do {
            launch = try CLIModelCatalog.buildLaunchCommand(
                cli: cli,
                executablePath: cliPath,
                model: model,
                prompt: prompt,
                agentID: agentID,
                promptsDirectory: promptsDirectory,
                userArgs: userArgs,
                allowBlockedUserArgs: false
            )
        } catch {
            tokenStore.revokeToken(agentID: agentID)
            throw error
        }

        let sessionLabel = Self.boardSessionLabel(boardName: board.name, boardID: board.id, override: workspace.sessionName)
        let winLabel = role == .mate ? "mate" : "minion"
        let env: [String: String] = [
            "CLAWBAN_AGENT_ID": agentID,
            "CLAWBAN_TOKEN_FILE": tokenURL.path,
            "CLAWBAN_BOARD_ID": board.id.uuidString,
            "CLAWBAN_ROLE": role.rawValue,
            "CLAWBAN_RUNTIME": AgentRuntimeKind.rex.rawValue,
        ]

        let created: RexClient.CreatedWindow
        do {
            let rexClient = self.rexClient
            let cwdCopy = workspace.repoPath
            let argvCopy = launch.fullArgv
            created = try await sessionSerializer.run(boardID: board.id) {
                let existingSession = (try? await rexClient.listSessions())?.first { $0.label == sessionLabel }
                if let existingSession {
                    return try await rexClient.createWindow(
                        sessionID: existingSession.sessionID,
                        label: winLabel,
                        cwd: cwdCopy,
                        env: env,
                        command: argvCopy,
                        focus: false
                    )
                } else {
                    return try await rexClient.createSession(
                        label: sessionLabel,
                        windowLabel: winLabel,
                        cwd: cwdCopy,
                        env: env,
                        command: argvCopy
                    )
                }
            }
            try tokenStore.activateToken(agentID: agentID, blockID: created.blockID)
        } catch {
            tokenStore.revokeToken(agentID: agentID)
            CLIModelCatalog.deletePromptFile(agentID: agentID, promptsDirectory: promptsDirectory)
            throw error
        }

        let rexRef = RexAgentRef(
            agentID: agentID,
            sessionID: created.sessionID,
            windowID: created.windowID,
            blockID: created.blockID,
            cli: cli,
            model: model,
            worktreeKind: .none,
            paneCount: 1
        )
        auditLog.record(
            event: "spawn",
            role: role.rawValue,
            boardID: board.id,
            agentID: agentID,
            sessionID: created.sessionID,
            blockID: created.blockID,
            cli: cli.rawValue
        )
        let version = await MainActor.run { MateUpdates.currentVersion }
        return MateLink(
            threadID: "rex:\(created.blockID)",
            link: nil,
            startedAt: .now,
            instructionsVersion: version,
            runtime: .rex,
            rex: rexRef
        )
    }

    func snapshot(for agent: CardAgent) async throws -> AgentSnapshot {
        guard var rex = agent.rex else { throw RuntimeError.missingRexRef }

        // 1. Always check recorded `child_exited` ahead of `inspectSession` so post-exit block auto-close
        // never masks a sticky `.completed`/`.failed` process exit as `.missing`.
        if let recorded = telemetry.recordedExit(for: rex.blockID) {
            if recorded.exitCode == 0 {
                return AgentSnapshot(
                    threadID: agent.threadID,
                    runtime: .rex,
                    status: .completed,
                    updatedAt: recorded.recordedAt,
                    lastFinishedAt: recorded.recordedAt,
                    rex: rex
                )
            } else {
                return AgentSnapshot(
                    threadID: agent.threadID,
                    runtime: .rex,
                    status: .failed,
                    updatedAt: recorded.recordedAt,
                    failure: "Rex agent exited with status \(recorded.exitCode).",
                    failedAt: recorded.recordedAt,
                    rex: rex
                )
            }
        }

        // 2. Inspect the Rex session: only map confirmed session/block absence to `.missing`;
        // rethrow daemon-unreachable/timeout errors so `AgentMonitor` sets `rexReachable = false` and retries.
        let inspection: RexClient.SessionInspection
        do {
            inspection = try await rexClient.inspectSession(sessionID: rex.sessionID)
        } catch let err as RexClient.ClientError {
            if case .commandFailed(let detail) = err {
                let lower = detail.lowercased()
                if lower.contains("not found") || lower.contains("no such session") || lower.contains("unknown session") {
                    return AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .missing, rex: rex)
                }
            }
            throw err
        }

        guard let window = inspection.window(containing: rex.blockID) else {
            return AgentSnapshot(threadID: agent.threadID, runtime: .rex, status: .missing, rex: rex)
        }
        rex.paneCount = window.blocks.count

        // 3. Check `block call process` for authoritative exit code ahead of stale pre-crash hook files.
        let proc = try? await rexClient.blockProcess(sessionID: rex.sessionID, blockID: rex.blockID)
        if let code = proc?.lastExitCode {
            telemetry.recordChildExited(blockID: rex.blockID, exitCode: code)
            if code == 0 {
                return AgentSnapshot(
                    threadID: agent.threadID,
                    runtime: .rex,
                    status: .completed,
                    updatedAt: .now,
                    lastFinishedAt: .now,
                    rex: rex
                )
            } else {
                return AgentSnapshot(
                    threadID: agent.threadID,
                    runtime: .rex,
                    status: .failed,
                    updatedAt: .now,
                    failure: "Rex agent exited with status \(code).",
                    failedAt: .now,
                    rex: rex
                )
            }
        }

        let hookSnap = telemetry.readHookSnapshot(agentID: rex.agentID, blockID: rex.blockID)
        let tier1 = tier1StateProvider(rex.agentID, rex.blockID)
        let status: AgentStatus
        switch tier1 {
        case .waiting: status = .waiting
        case .completed: status = .completed
        case .failed: status = .failed
        case .running, .missing, .stale, nil: status = .running
        }
        let waitingDetail: String?
        if status == .waiting {
            if let msg = hookSnap?.message, !msg.isEmpty {
                waitingDetail = msg
            } else if let tool = hookSnap?.toolName, !tool.isEmpty {
                waitingDetail = "Approve \(tool) in Rex"
            } else {
                waitingDetail = "Needs your input in Rex"
            }
        } else {
            waitingDetail = nil
        }
        return AgentSnapshot(
            threadID: agent.threadID,
            runtime: .rex,
            status: status,
            waitingRequest: waitingDetail,
            lastAssistantMessage: hookSnap?.message,
            updatedAt: hookSnap?.updatedAt ?? .now,
            lastFinishedAt: status == .completed ? (hookSnap?.updatedAt ?? .now) : nil,
            rex: rex
        )
    }

    func send(to agent: CardAgent, message: String, automated: Bool) async throws {
        guard let rex = agent.rex else { throw RuntimeError.missingRexRef }
        let tier1 = tier1StateProvider(rex.agentID, rex.blockID)
        try await rexClient.send(
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            expectedCLI: rex.cli,
            message: message,
            automated: automated,
            tier1State: tier1
        )
        auditLog.record(
            event: "send",
            agentID: rex.agentID,
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            cli: rex.cli.rawValue,
            reason: automated ? "automated" : "interactive"
        )
    }

    /// Sends a message to a Rex coordinator (`MateLink`) using the same guarded `rex send --submit` path.
    func sendToCoordinator(_ link: MateLink, message: String, automated: Bool) async throws {
        guard let rex = link.rex else { throw RuntimeError.missingRexRef }
        let tier1 = tier1StateProvider(rex.agentID, rex.blockID)
        try await rexClient.send(
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            expectedCLI: rex.cli,
            message: message,
            automated: automated,
            tier1State: tier1
        )
        auditLog.record(
            event: "send",
            agentID: rex.agentID,
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            cli: rex.cli.rawValue,
            reason: automated ? "coordinator_automated" : "coordinator_interactive"
        )
    }

    func settle(agent: CardAgent, settled: Bool, removeWorktree: Bool) async throws {
        try await settle(agent: agent, settled: settled, removeWorktree: removeWorktree, keepForks: false)
    }

    func settle(agent: CardAgent, settled: Bool, removeWorktree: Bool, keepForks: Bool,
                approveCloveSteps: Bool = false) async throws {
        guard settled else { throw RuntimeError.unsettleUnsupported }
        guard let rex = agent.rex else { throw RuntimeError.missingRexRef }

        // Check live pane count first (falling back to cached paneCount if Rex is unreachable) BEFORE closing anything.
        let livePaneCount: Int
        if let inspection = try? await rexClient.inspectSession(sessionID: rex.sessionID),
           let window = inspection.window(containing: rex.blockID) {
            livePaneCount = window.blocks.count
        } else {
            livePaneCount = rex.paneCount ?? 1
        }
        if livePaneCount > 1 {
            throw RuntimeError.multiPaneWindow(livePaneCount)
        }

        // Validate clean worktree + true main repo root BEFORE closing the pane or revoking its token.
        var resolvedRepoRoot: String?
        if removeWorktree, let wtPath = agent.worktreePath, !wtPath.isEmpty, rex.worktreeKind != .none {
            let dirty = await worktreeDirtyChecker(wtPath)
            if dirty {
                throw RuntimeError.dirtyWorktree(wtPath)
            }
            guard let mainRoot = await Self.mainRepoRoot(forWorktree: wtPath, kind: rex.worktreeKind) else {
                throw WorktreeManager.WorktreeError.invalidRepo(wtPath)
            }
            resolvedRepoRoot = mainRoot
        }

        // Remove worktree first when requested (if Clove refuses forks, pane stays alive and card stays open for recovery).
        if let mainRoot = resolvedRepoRoot, let wtPath = agent.worktreePath {
            try await worktreeRemover(mainRoot, wtPath, rex.worktreeKind, approveCloveSteps, keepForks)
        }

        // Close the pane in Rex if it still exists and revoke credentials/prompt/state files.
        try? await rexClient.closeBlock(sessionID: rex.sessionID, blockID: rex.blockID)
        tokenStore.revokeToken(agentID: rex.agentID)
        CLIModelCatalog.deletePromptFile(agentID: rex.agentID, promptsDirectory: promptsDirectory)
        telemetry.deleteStateFiles(agentID: rex.agentID)
        telemetry.clearRecordedExit(for: rex.blockID)

        auditLog.record(
            event: "settle",
            agentID: rex.agentID,
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            cli: rex.cli.rawValue
        )
    }

    func revokeCoordinator(_ link: MateLink) {
        guard link.effectiveRuntime == .rex, let rex = link.rex else { return }
        tokenStore.revokeToken(agentID: rex.agentID)
        CLIModelCatalog.deletePromptFile(agentID: rex.agentID, promptsDirectory: promptsDirectory)
        telemetry.deleteStateFiles(agentID: rex.agentID)
        telemetry.clearRecordedExit(for: rex.blockID)
        auditLog.record(event: "detach", role: "coordinator", agentID: rex.agentID,
                        sessionID: rex.sessionID, blockID: rex.blockID, cli: rex.cli.rawValue)
    }

    func detachCleanup(agent: CardAgent) {
        guard let rex = agent.rex else { return }
        tokenStore.revokeToken(agentID: rex.agentID)
        CLIModelCatalog.deletePromptFile(agentID: rex.agentID, promptsDirectory: promptsDirectory)
        telemetry.deleteStateFiles(agentID: rex.agentID)
        telemetry.clearRecordedExit(for: rex.blockID)
        auditLog.record(
            event: "detach",
            agentID: rex.agentID,
            sessionID: rex.sessionID,
            blockID: rex.blockID,
            cli: rex.cli.rawValue
        )
    }

    func open(agent: CardAgent) async -> String? {
        guard let rex = agent.rex else { return "Missing Rex session coordinates for this agent." }
        return await rexClient.focus(sessionID: rex.sessionID, blockID: rex.blockID)
    }
}
