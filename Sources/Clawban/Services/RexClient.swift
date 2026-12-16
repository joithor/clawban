import AppKit
import Foundation

/// Tier 1 hook telemetry state inspected before automated `rex send --submit` calls.
enum RexTier1HookState: Equatable, Sendable {
    case missing
    case stale
    case running
    case waiting
    case completed
    case failed
}

/// Safe client for live `rex 1.0.2-preview.2` (`api_revision >= 37`).
///
/// Security & reliability invariants:
/// - All reads and health probes pass `--autostart=false`.
/// - All creates pass `--autostart=true` and `--shell=none --env PATH=<expanded-home-PATH>` (never `--keep-open`).
/// - All `rex send --submit` calls pipe sanitized input via stdin only (never argv), pass explicit `-s`/`-b`,
///   verify foreground process allowlist via `block call process`, and fail closed for automated sends unless a
///   present, fresh Tier 1 hook confirms the agent is not waiting (and `completed` on `agy`).
/// - All `rex block focus` calls pass positional `<bid>` (`rex --autostart=false block focus -s <sid> <bid>`, never `-b`).
/// - Every spawned `rex` subprocess scrubs `REX_SERVER`, `REX_BLOCK`, `REX_SESSION`, and `T3CODE_THREAD_ID`.
final class RexClient: @unchecked Sendable {
    static let defaultTimeout: TimeInterval = 5
    static let rexAppBundleID = "com.superlogical.rex"
    static let remoteControlWarning = "Enable Remote Control in Rex.app Settings so Clawban can switch sessions."

    static let scrubbedEnvKeys: Set<String> = [
        "REX_SERVER", "REX_BLOCK", "REX_SESSION", "T3CODE_THREAD_ID",
    ]

    /// Strict allowlist of non-secret env keys Clawban may pass via `rex --env KEY=VAL`.
    static let allowedSpawnEnvKeys: Set<String> = [
        "PATH", "CLAWBAN_AGENT_ID", "CLAWBAN_TOKEN_FILE", "CLAWBAN_BOARD_ID", "CLAWBAN_ROLE", "CLAWBAN_RUNTIME",
    ]

    struct SessionSummary: Equatable, Sendable {
        var sessionID: String
        var label: String
    }

    struct BlockSummary: Equatable, Sendable {
        var blockID: String
        var label: String?
        var creatorName: String?
        var flavor: String?
    }

    struct WindowSummary: Equatable, Sendable {
        var windowID: String
        var label: String
        var focusedBlockID: String?
        var blocks: [BlockSummary]
    }

    struct SessionInspection: Equatable, Sendable {
        var sessionID: String
        var label: String
        var activeWindowID: String?
        var windows: [WindowSummary]

        func window(containing blockID: String) -> WindowSummary? {
            windows.first { $0.blocks.contains { $0.blockID == blockID } }
        }
    }

    struct AppClientSummary: Equatable, Sendable {
        var clientID: String
        var kind: String
        var connectionState: String
        var sessionIDs: [String]
    }

    struct ProcessInfoSnapshot: Equatable, Sendable {
        var lastExitCode: Int32?
        var foregroundName: String?
        var foregroundArgv0: String?
        var foregroundPath: String?
        var foregroundCwd: String?
        var childName: String?
        var childPath: String?
    }

    struct CreatedWindow: Equatable, Sendable {
        var sessionID: String
        var windowID: String
        var blockID: String
    }

    enum ClientError: LocalizedError, Equatable {
        case rexUnavailable
        case invalidRexID(String)
        case invalidEnvEntry(String)
        case emptySendPayload
        case automatedSendBlocked(String)
        case processMismatch(String)
        case commandFailed(String)
        case malformedJSON(String)

        var errorDescription: String? {
            switch self {
            case .rexUnavailable:
                return "Rex CLI was not found or its api_revision is below \(TrustedBinaryLocator.minimumRexAPIRevision)."
            case .invalidRexID(let id):
                return "Invalid Rex identifier \"\(id)\"."
            case .invalidEnvEntry(let key):
                return "Refused disallowed or invalid Rex --env entry \"\(key)\"."
            case .emptySendPayload:
                return "Refused to send an empty message to Rex."
            case .automatedSendBlocked(let reason):
                return reason
            case .processMismatch(let reason):
                return reason
            case .commandFailed(let detail):
                return detail
            case .malformedJSON(let detail):
                return "Unexpected JSON from Rex: \(detail)"
            }
        }
    }

    private let runner: ProcessRunner.Handler
    private let rexBinaryResolver: @Sendable () -> String?
    private let homeDirectory: String
    private let activateRexApp: @Sendable () -> Void

    init(
        runner: @escaping ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        },
        rexBinaryResolver: @escaping @Sendable () -> String? = { TrustedBinaryLocator.locateRex() },
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        activateRexApp: @escaping @Sendable () -> Void = {
            DispatchQueue.main.async {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexClient.rexAppBundleID) {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            }
        }
    ) {
        self.runner = runner
        self.rexBinaryResolver = rexBinaryResolver
        self.homeDirectory = homeDirectory
        self.activateRexApp = activateRexApp
    }

    var isInstalled: Bool { rexBinaryResolver() != nil }

    // MARK: - Strict validators & sanitization

    static func isValidSessionID(_ id: String) -> Bool { isValidTypedID(id, prefix: "session:") }
    static func isValidWindowID(_ id: String) -> Bool { isValidTypedID(id, prefix: "window:") }
    static func isValidBlockID(_ id: String) -> Bool { isValidTypedID(id, prefix: "block:") }
    static func isValidClientID(_ id: String) -> Bool { isValidTypedID(id, prefix: "client:") }

    static func isValidRexID(_ id: String) -> Bool {
        isValidSessionID(id) || isValidWindowID(id) || isValidBlockID(id)
    }

    /// Validates a session/window label passed before options to `rex new` / `rex window new`:
    /// non-empty, cannot start with `-` (prevents CLI flag injection), and contains no C0/C1/DEL/NUL chars.
    static func isSafeLabel(_ label: String) -> Bool {
        guard !label.isEmpty, !label.hasPrefix("-") else { return false }
        return label.unicodeScalars.allSatisfy { s in
            let v = s.value
            return v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F)
        }
    }

    static func isSafeAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0)
    }

    private static func isValidTypedID(_ id: String, prefix: String) -> Bool {
        guard id.hasPrefix(prefix) else { return false }
        let suffix = id.dropFirst(prefix.count)
        guard !suffix.isEmpty, suffix.count <= 64 else { return false }
        return suffix.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || b == 0x2D
        }
    }

    /// Expanded curated baseline `PATH` for `--shell=none` (POSIX `execvp` never expands `~`).
    static func baselinePATH(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        return "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\(home)/.local/bin:\(home)/.cargo/bin:\(home)/.bun/bin"
    }

    /// Strips C0 (except `\n` and `\t`), ESC, `0x7F`, C1 (`U+0080–U+009F`), Unicode line separators (`U+2028`, `U+2029`),
    /// and BiDi control characters (`U+061C`, `U+200E`, `U+200F`, `U+202A–U+202E`, `U+2066–U+2069`).
    static func sanitizeSendPayload(_ raw: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A { // \t, \n
                out.append(scalar)
                continue
            }
            if v <= 0x1F || v == 0x7F { continue } // C0, ESC, DEL
            if v >= 0x80 && v <= 0x9F { continue } // C1
            if v == 0x2028 || v == 0x2029 { continue } // Unicode LS / PS
            if v == 0x061C || v == 0x200E || v == 0x200F { continue } // BiDi marks
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) { continue } // BiDi overrides/isolates
            out.append(scalar)
        }
        return String(out)
    }

    /// Scrubbed subprocess environment for calling the `rex` binary itself.
    static func scrubbedProcessEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        for key in scrubbedEnvKeys {
            env.removeValue(forKey: key)
        }
        return env
    }

    /// Expected foreground/child executable names allowed to receive `rex send --submit` for a CLI provider.
    static func matchesExpectedCLI(_ process: ProcessInfoSnapshot, expected: RexCLIProvider) -> Bool {
        guard process.lastExitCode == nil else { return false }
        let allowed: Set<String>
        switch expected {
        case .claude: allowed = ["claude"]
        case .codex: allowed = ["codex"]
        case .agy: allowed = ["agy", "antigravity"]
        }
        let candidates: [String] = [
            process.foregroundName,
            process.foregroundArgv0.map { ($0 as NSString).lastPathComponent },
            process.foregroundPath.map { ($0 as NSString).lastPathComponent },
        ].compactMap { $0?.lowercased() }
        if candidates.contains(where: { name in
            allowed.contains(name) || allowed.contains(where: { name.hasPrefix("\($0)-") })
        }) {
            return true
        }
        // Native Claude Code installer symlinks `~/.local/bin/claude` -> `~/.local/share/claude/versions/<semver>`,
        // so `--shell=none` launches via canonical path report `foreground.name = "<semver>"` and `path = ".../claude/versions/<semver>"`.
        if expected == .claude {
            let paths = [process.foregroundPath, process.foregroundArgv0, process.childPath].compactMap { $0?.lowercased() }
            if paths.contains(where: { $0.contains("/claude/versions/") }) {
                return true
            }
        }
        return false
    }

    // MARK: - Subprocess invocation

    private func requireRexBinary() throws -> String {
        guard let path = rexBinaryResolver() else { throw ClientError.rexUnavailable }
        return path
    }

    private func runRex(
        _ arguments: [String],
        stdin: Data? = nil,
        timeout: TimeInterval = RexClient.defaultTimeout
    ) async throws -> ProcessOutput {
        let exe = try requireRexBinary()
        let env = Self.scrubbedProcessEnvironment()
        let res = await runner(exe, arguments, nil, env, stdin, timeout)
        guard !res.timedOut else {
            throw ClientError.commandFailed("rex \(arguments.prefix(3).joined(separator: " ")) timed out after \(Int(timeout))s.")
        }
        guard res.status == 0 else {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClientError.commandFailed(err.isEmpty ? (out.isEmpty ? "rex exited \(res.status)." : out) : err)
        }
        return res
    }

    private func buildEnvFlags(_ extraEnv: [String: String]) throws -> [String] {
        var merged = extraEnv
        merged["PATH"] = Self.baselinePATH(homeDirectory: homeDirectory)
        var flags: [String] = []
        for key in merged.keys.sorted() {
            guard Self.allowedSpawnEnvKeys.contains(key) else {
                throw ClientError.invalidEnvEntry(key)
            }
            let val = merged[key] ?? ""
            guard !val.isEmpty, !val.utf8.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }) else {
                throw ClientError.invalidEnvEntry(key)
            }
            flags += ["--env", "\(key)=\(val)"]
        }
        return flags
    }

    // MARK: - Read-only probes (`--autostart=false`)

    func listSessions() async throws -> [SessionSummary] {
        let res = try await runRex(["--autostart=false", "ls", "--json"])
        guard let obj = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any],
              let list = obj["sessions"] as? [[String: Any]] else {
            throw ClientError.malformedJSON("missing sessions array")
        }
        return list.compactMap { item in
            guard let sid = item["session_id"] as? String, Self.isValidSessionID(sid) else { return nil }
            let label = item["label"] as? String ?? sid
            return SessionSummary(sessionID: sid, label: label)
        }
    }

    func inspectSession(sessionID: String) async throws -> SessionInspection {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        let res = try await runRex(["--autostart=false", "session", "inspect", sessionID, "--json"])
        guard let obj = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any],
              let sid = obj["session_id"] as? String, Self.isValidSessionID(sid) else {
            throw ClientError.malformedJSON("missing session_id in session inspect")
        }
        let label = obj["label"] as? String ?? sid
        let activeWindowID = (obj["active_window_id"] as? String).flatMap { Self.isValidWindowID($0) ? $0 : nil }
        let rawWindows = obj["windows"] as? [[String: Any]] ?? []
        let windows: [WindowSummary] = rawWindows.compactMap { w in
            guard let wid = w["window_id"] as? String, Self.isValidWindowID(wid) else { return nil }
            let wlabel = w["label"] as? String ?? wid
            let focused = (w["focused_block_id"] as? String).flatMap { Self.isValidBlockID($0) ? $0 : nil }
            var blocks: [BlockSummary] = []
            if let layers = w["layers"] as? [[String: Any]] {
                for layer in layers {
                    for b in layer["blocks"] as? [[String: Any]] ?? [] {
                        if let bid = b["block_id"] as? String, Self.isValidBlockID(bid) {
                            blocks.append(BlockSummary(
                                blockID: bid,
                                label: b["label"] as? String,
                                creatorName: b["creator_name"] as? String,
                                flavor: b["flavor"] as? String
                            ))
                        }
                    }
                }
            } else if let directBlocks = w["blocks"] as? [[String: Any]] {
                for b in directBlocks {
                    if let bid = b["block_id"] as? String, Self.isValidBlockID(bid) {
                        blocks.append(BlockSummary(
                            blockID: bid,
                            label: b["label"] as? String,
                            creatorName: b["creator_name"] as? String,
                            flavor: b["flavor"] as? String
                        ))
                    }
                }
            }
            return WindowSummary(windowID: wid, label: wlabel, focusedBlockID: focused, blocks: blocks)
        }
        return SessionInspection(sessionID: sid, label: label, activeWindowID: activeWindowID, windows: windows)
    }

    func listClients() async throws -> [AppClientSummary] {
        let res = try await runRex(["--autostart=false", "client", "ls", "--json"])
        guard let obj = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any],
              let clients = obj["clients"] as? [[String: Any]] else {
            throw ClientError.malformedJSON("missing clients array")
        }
        return clients.compactMap { c in
            guard let cid = c["client_id"] as? String, Self.isValidClientID(cid) else { return nil }
            let info = c["info"] as? [String: Any]
            let kind = info?["kind"] as? String ?? ""
            let state = c["connection_state"] as? String ?? ""
            let sids = (c["session_ids"] as? [String] ?? []).filter(Self.isValidSessionID)
            return AppClientSummary(clientID: cid, kind: kind, connectionState: state, sessionIDs: sids)
        }
    }

    func blockProcess(sessionID: String, blockID: String) async throws -> ProcessInfoSnapshot {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        guard Self.isValidBlockID(blockID) else { throw ClientError.invalidRexID(blockID) }
        let res = try await runRex(["--autostart=false", "block", "call", "process", "-s", sessionID, "-b", blockID])
        guard let obj = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any] else {
            throw ClientError.malformedJSON("block call process did not return JSON object")
        }
        let exitCode: Int32?
        if let rawExit = obj["last_exit"], !(rawExit is NSNull) {
            if let code = rawExit as? Int {
                exitCode = Int32(clamping: code)
            } else if let exitDict = rawExit as? [String: Any], let code = exitDict["code"] as? Int {
                exitCode = Int32(clamping: code)
            } else {
                // Non-null `last_exit` without numeric `code` (e.g. signal termination) still means exited.
                exitCode = -1
            }
        } else {
            exitCode = nil
        }
        let fg = obj["foreground"] as? [String: Any]
        let child = obj["child"] as? [String: Any]
        return ProcessInfoSnapshot(
            lastExitCode: exitCode,
            foregroundName: fg?["name"] as? String,
            foregroundArgv0: fg?["argv0"] as? String,
            foregroundPath: fg?["path"] as? String,
            foregroundCwd: fg?["cwd"] as? String,
            childName: child?["name"] as? String,
            childPath: child?["path"] as? String
        )
    }

    func capture(sessionID: String, blockID: String) async throws -> String {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        guard Self.isValidBlockID(blockID) else { throw ClientError.invalidRexID(blockID) }
        let res = try await runRex(["--autostart=false", "capture", "--trim", "--unwrap", "-s", sessionID, "-b", blockID])
        return res.stdout
    }

    // MARK: - Create session / window (`--autostart=true`, `--shell=none`, never `--keep-open`)

    func createSession(
        label: String,
        windowLabel: String,
        cwd: String,
        env: [String: String],
        command: [String]
    ) async throws -> CreatedWindow {
        guard Self.isSafeLabel(label) else {
            throw ClientError.commandFailed("Invalid Rex session label \"\(label)\".")
        }
        guard Self.isSafeLabel(windowLabel) else {
            throw ClientError.commandFailed("Invalid Rex window label \"\(windowLabel)\".")
        }
        guard Self.isSafeAbsolutePath(cwd) else {
            throw ClientError.commandFailed("Rex working directory must be an absolute path without NUL bytes.")
        }
        guard !command.isEmpty, Self.isSafeAbsolutePath(command[0]) else {
            throw ClientError.commandFailed("Command executable must be an absolute path.")
        }
        let envFlags = try buildEnvFlags(env)
        var args = ["--autostart=true", "new", label, "--window", windowLabel, "--cwd", cwd, "--shell=none"]
        args += envFlags
        args += ["--json", "--"]
        args += command
        let res = try await runRex(args)
        return try Self.parseCreatedWindow(Data(res.stdout.utf8), fallbackSessionID: nil)
    }

    func createWindow(
        sessionID: String,
        label: String,
        cwd: String,
        env: [String: String],
        command: [String],
        focus: Bool = false
    ) async throws -> CreatedWindow {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        guard Self.isSafeLabel(label) else {
            throw ClientError.commandFailed("Invalid Rex window label \"\(label)\".")
        }
        guard Self.isSafeAbsolutePath(cwd) else {
            throw ClientError.commandFailed("Rex working directory must be an absolute path without NUL bytes.")
        }
        guard !command.isEmpty, Self.isSafeAbsolutePath(command[0]) else {
            throw ClientError.commandFailed("Command executable must be an absolute path.")
        }
        let envFlags = try buildEnvFlags(env)
        var args = ["--autostart=true", "window", "new", label, "-s", sessionID, "-c", cwd, "--shell=none"]
        if !focus { args.append("--focus=false") }
        args += envFlags
        args += ["--json", "--"]
        args += command
        let res = try await runRex(args)
        return try Self.parseCreatedWindow(Data(res.stdout.utf8), fallbackSessionID: sessionID)
    }

    static func parseCreatedWindow(_ data: Data, fallbackSessionID: String?) throws -> CreatedWindow {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClientError.malformedJSON("expected JSON object from rex new/window new")
        }
        let sid = (obj["session_id"] as? String) ?? fallbackSessionID
        guard let sid, isValidSessionID(sid) else {
            throw ClientError.malformedJSON("missing valid session_id")
        }

        // Direct top-level window_id / block_id / block_ids (live `rex window new --json`),
        // `initial_windows[0]` (live `rex new --json`), or nested `window` / `windows` / `layers`.
        var wid = obj["window_id"] as? String
        var bid = obj["block_id"] as? String
            ?? obj["focused_block_id"] as? String
            ?? (obj["block_ids"] as? [String])?.first

        if (wid == nil || bid == nil), let initial = obj["initial_windows"] as? [[String: Any]], let first = initial.first {
            if wid == nil { wid = first["window_id"] as? String }
            if bid == nil {
                bid = first["block_id"] as? String
                    ?? first["focused_block_id"] as? String
                    ?? (first["block_ids"] as? [String])?.first
                    ?? firstBlockID(in: first)
            }
        }
        if (wid == nil || bid == nil), let window = obj["window"] as? [String: Any] {
            if wid == nil { wid = window["window_id"] as? String }
            if bid == nil {
                bid = window["block_id"] as? String
                    ?? window["focused_block_id"] as? String
                    ?? (window["block_ids"] as? [String])?.first
                    ?? firstBlockID(in: window)
            }
        }
        if (wid == nil || bid == nil), let windows = obj["windows"] as? [[String: Any]], let first = windows.first {
            if wid == nil { wid = first["window_id"] as? String }
            if bid == nil {
                bid = first["block_id"] as? String
                    ?? first["focused_block_id"] as? String
                    ?? (first["block_ids"] as? [String])?.first
                    ?? firstBlockID(in: first)
            }
        }
        if bid == nil { bid = firstBlockID(in: obj) }

        guard let wid, isValidWindowID(wid) else {
            throw ClientError.malformedJSON("missing valid window_id")
        }
        guard let bid, isValidBlockID(bid) else {
            throw ClientError.malformedJSON("missing valid block_id")
        }
        return CreatedWindow(sessionID: sid, windowID: wid, blockID: bid)
    }

    private static func firstBlockID(in dict: [String: Any]) -> String? {
        if let layers = dict["layers"] as? [[String: Any]] {
            for layer in layers {
                if let blocks = layer["blocks"] as? [[String: Any]],
                   let bid = blocks.first?["block_id"] as? String {
                    return bid
                }
            }
        }
        if let blocks = dict["blocks"] as? [[String: Any]],
           let bid = blocks.first?["block_id"] as? String {
            return bid
        }
        return nil
    }

    // MARK: - Guarded stdin-only `rex send --submit`

    func send(
        sessionID: String,
        blockID: String,
        expectedCLI: RexCLIProvider,
        message: String,
        automated: Bool,
        tier1State: RexTier1HookState? = nil
    ) async throws {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        guard Self.isValidBlockID(blockID) else { throw ClientError.invalidRexID(blockID) }

        let sanitized = Self.sanitizeSendPayload(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { throw ClientError.emptySendPayload }

        if automated {
            guard let state = tier1State else {
                throw ClientError.automatedSendBlocked(
                    "Automated send blocked: no fresh Tier 1 hook state for \(expectedCLI.rawValue) pane \(blockID)."
                )
            }
            switch state {
            case .missing, .stale:
                throw ClientError.automatedSendBlocked(
                    "Automated send blocked: Tier 1 hook state is \(state) for \(expectedCLI.rawValue) pane \(blockID)."
                )
            case .waiting:
                throw ClientError.automatedSendBlocked(
                    "Automated send blocked: agent is waiting for user input in Rex."
                )
            case .failed:
                throw ClientError.automatedSendBlocked(
                    "Automated send blocked: agent is in failed state."
                )
            case .running:
                if expectedCLI == .agy {
                    throw ClientError.automatedSendBlocked(
                        "Automated send blocked: agy requires completed Tier 1 hook state before automated sends."
                    )
                }
            case .completed:
                break
            }
        }

        let proc = try await blockProcess(sessionID: sessionID, blockID: blockID)
        guard Self.matchesExpectedCLI(proc, expected: expectedCLI) else {
            let fg = proc.foregroundName ?? "unknown"
            if let code = proc.lastExitCode {
                throw ClientError.processMismatch("Refused send: pane process already exited (status \(code)).")
            }
            throw ClientError.processMismatch(
                "Refused send: foreground process \"\(fg)\" does not match expected CLI \"\(expectedCLI.rawValue)\"."
            )
        }

        // Payload goes strictly on stdin (never in argv), with explicit `-s` and `-b`.
        let stdinData = Data((sanitized + "\n").utf8)
        _ = try await runRex(["--autostart=false", "send", "--submit", "-s", sessionID, "-b", blockID], stdin: stdinData)
    }

    // MARK: - Block close & cross-session Focus

    func closeBlock(sessionID: String, blockID: String) async throws {
        guard Self.isValidSessionID(sessionID) else { throw ClientError.invalidRexID(sessionID) }
        guard Self.isValidBlockID(blockID) else { throw ClientError.invalidRexID(blockID) }
        _ = try await runRex(["--autostart=false", "block", "close", "-s", sessionID, blockID])
    }

    /// Focuses a Rex session + block across sessions and brings Rex.app to front.
    /// Returns an actionable banner message when Remote Control is disabled in Rex.app, else nil.
    func focus(sessionID: String, blockID: String) async -> String? {
        guard Self.isValidSessionID(sessionID), Self.isValidBlockID(blockID) else {
            return "Invalid Rex session or block identifier."
        }
        var warning: String?
        if let clients = try? await listClients(),
           let appClient = clients.first(where: { $0.kind == "app" && $0.connectionState == "connected" }) {
            do {
                _ = try await runRex([
                    "--autostart=false", "-C", appClient.clientID,
                    "do", "session.select", "session_id=\(sessionID)",
                ])
            } catch {
                warning = Self.remoteControlWarning
            }
        }
        // Always pass blockID positionally (never `-b`, which exits 2 in live rex 1.0.2-preview.2).
        do {
            _ = try await runRex(["--autostart=false", "block", "focus", "-s", sessionID, blockID])
        } catch {
            if warning == nil {
                warning = "Couldn't focus Rex pane \(blockID): \(error.localizedDescription)"
            }
        }
        activateRexApp()
        return warning
    }
}
