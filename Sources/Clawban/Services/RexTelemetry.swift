import Darwin
import Foundation
import os

/// Event-driven Tier 1 (`rex-state/<agentID>.<sanitizedBlockID>.json`) and Tier 2
/// (`rex --autostart=false events --all --json`) telemetry for Rex agents, mates, and minions.
final class RexTelemetry: @unchecked Sendable {
    static let maxStateFileBytes = 256 * 1024
    static let maxEventLineBytes = 64 * 1024
    static let stateRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60

    static var defaultStateDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban", isDirectory: true)
            .appendingPathComponent("rex-state", isDirectory: true)
    }

    struct HookSnapshot: Equatable, Sendable {
        var agentID: String
        var blockID: String
        var provider: RexCLIProvider?
        var event: String
        var state: RexTier1HookState
        var updatedAt: Date
        var transcriptPath: String?
        var message: String?
        var toolName: String?
        var cwd: String?
    }

    enum StreamEvent: Equatable, Sendable {
        case childExited(sessionID: String?, blockID: String, exitCode: Int32)
        case blockClosed(sessionID: String?, blockID: String)
    }

    struct ExitRecord: Equatable, Sendable {
        var exitCode: Int32
        var recordedAt: Date
    }

    let stateDirectory: URL
    private let lock = NSLock()
    private var childExits: [String: ExitRecord] = [:] // keyed by blockID
    private var streamTask: Task<Void, Never>?
    private var streamProcess: Process?
    private let log = Logger(subsystem: "Clawban", category: "RexTelemetry")
    private let redactor: SecretRedactor

    init(
        stateDirectory: URL = RexTelemetry.defaultStateDirectory,
        redactor: SecretRedactor = .shared
    ) {
        self.stateDirectory = stateDirectory
        self.redactor = redactor
    }

    // MARK: - File naming (sibling-safe)

    static func sanitizedBlockFileComponent(_ blockID: String) -> String {
        String(blockID.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") { return ch }
            return "_"
        })
    }

    static func stateFileName(agentID: String, blockID: String) -> String {
        "\(agentID).\(sanitizedBlockFileComponent(blockID)).json"
    }

    func stateFileURL(agentID: String, blockID: String) -> URL {
        stateDirectory.appendingPathComponent(Self.stateFileName(agentID: agentID, blockID: blockID))
    }

    // MARK: - Recorded child_exited (authoritative ahead of stale pre-crash hook files)

    func recordChildExited(blockID: String, exitCode: Int32, at date: Date = .now) {
        guard RexClient.isValidBlockID(blockID) else { return }
        lock.withLock {
            childExits[blockID] = ExitRecord(exitCode: exitCode, recordedAt: date)
        }
    }

    func recordedExit(for blockID: String) -> ExitRecord? {
        lock.withLock { childExits[blockID] }
    }

    func clearRecordedExit(for blockID: String) {
        lock.withLock { _ = childExits.removeValue(forKey: blockID) }
    }

    // MARK: - Tier 1 safe read (`openat(O_NOFOLLOW|O_NONBLOCK)` + `fstat` <= 256 KB)

    /// Reads strictly `rex-state/<agentID>.<sanitizedBlockID>.json` using `openat(O_DIRECTORY|O_NOFOLLOW)`
    /// and `openat(O_RDONLY|O_NOFOLLOW|O_NONBLOCK)` + `fstat` (`S_ISREG`, `uid == getuid()`, `<= 256 KB`).
    func readHookSnapshot(agentID: String, blockID: String) -> HookSnapshot? {
        guard CLIModelCatalog.isValidAgentID(agentID), RexClient.isValidBlockID(blockID) else { return nil }
        let fileName = Self.stateFileName(agentID: agentID, blockID: blockID)

        let dirFD = Darwin.open(stateDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return nil }
        defer { Darwin.close(dirFD) }

        let fd = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_uid == getuid() else { return nil }
        guard st.st_size > 0, st.st_size <= Self.maxStateFileBytes else { return nil }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = handle.readData(ofLength: Self.maxStateFileBytes + 1)
        guard data.count <= Self.maxStateFileBytes,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        guard let fileAgentID = obj["agent_id"] as? String, fileAgentID == agentID,
              let fileBlockID = obj["block_id"] as? String, fileBlockID == blockID,
              let rawState = obj["state"] as? String else { return nil }

        let state: RexTier1HookState
        switch rawState.lowercased() {
        case "running": state = .running
        case "waiting": state = .waiting
        case "completed": state = .completed
        case "failed": state = .failed
        default: return nil
        }

        let updatedAt: Date
        if let epoch = obj["updated_at_epoch"] as? Double {
            updatedAt = Date(timeIntervalSince1970: epoch)
        } else if let iso = obj["updated_at"] as? String, let parsed = ISO8601DateFormatter().date(from: iso) {
            updatedAt = parsed
        } else {
            updatedAt = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        }

        let provider = (obj["provider"] as? String).flatMap(RexCLIProvider.init(rawValue:))
        let event = obj["event"] as? String ?? ""
        let transcriptPath = obj["transcript_path"] as? String
        let rawMessage = obj["message"] as? String
        let redactedMessage = rawMessage.map { redactor.redact($0) }
        let toolName = obj["tool_name"] as? String
        let cwd = obj["cwd"] as? String

        return HookSnapshot(
            agentID: agentID,
            blockID: blockID,
            provider: provider,
            event: event,
            state: state,
            updatedAt: updatedAt,
            transcriptPath: transcriptPath,
            message: redactedMessage,
            toolName: toolName,
            cwd: cwd
        )
    }

    /// Authoritative Tier 1 / exit state for a card or coordinator pane:
    /// checks recorded `child_exited` ahead of any stale pre-crash hook file.
    func effectiveTier1State(agentID: String, blockID: String) -> RexTier1HookState {
        if let exit = recordedExit(for: blockID) {
            return exit.exitCode == 0 ? .completed : .failed
        }
        guard let snap = readHookSnapshot(agentID: agentID, blockID: blockID) else {
            return .missing
        }
        return snap.state
    }

    /// Lull info for a Rex mate/minion (`AgentMonitor.sendInboxDigests` replacement for T3-only `InboxActions.latestRun`).
    func latestRun(for link: MateLink) -> InboxActions.LatestRun? {
        guard link.effectiveRuntime == .rex, let rex = link.rex else { return nil }
        if let exit = recordedExit(for: rex.blockID) {
            return InboxActions.LatestRun(active: false, endedAt: exit.recordedAt)
        }
        guard let snap = readHookSnapshot(agentID: rex.agentID, blockID: rex.blockID) else {
            return nil
        }
        switch snap.state {
        case .running, .waiting:
            return InboxActions.LatestRun(active: true, endedAt: nil)
        case .completed, .failed:
            return InboxActions.LatestRun(active: false, endedAt: snap.updatedAt)
        case .missing, .stale:
            return nil
        }
    }

    // MARK: - Cleanup & 7-day startup GC

    func deleteStateFiles(agentID: String) {
        guard CLIModelCatalog.isValidAgentID(agentID) else { return }
        let prefix = "\(agentID)."
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: stateDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix(prefix) && url.pathExtension == "json" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func pruneStaleStateFiles(olderThan retentionSeconds: TimeInterval = stateRetentionSeconds, now: Date = .now) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: stateDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in entries where url.pathExtension == "json" {
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard vals?.isRegularFile == true, let mtime = vals?.contentModificationDate else { continue }
            if now.timeIntervalSince(mtime) >= retentionSeconds {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Tier 2 event line parser + long-lived `rex --autostart=false events --all --json` stream

    static func parseEventLine(_ line: Data) -> StreamEvent? {
        guard line.count <= maxEventLineBytes,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        let rawType = (obj["type"] as? String) ?? (obj["event"] as? String) ?? (obj["kind"] as? String) ?? ""
        let eventType = rawType.lowercased()
        let dataObj = (obj["data"] as? [String: Any]) ?? (obj["payload"] as? [String: Any]) ?? obj
        let sessionID = ((obj["session_id"] as? String) ?? (dataObj["session_id"] as? String))
            .flatMap { RexClient.isValidSessionID($0) ? $0 : nil }
        let blockID = ((obj["block_id"] as? String) ?? (dataObj["block_id"] as? String))
            .flatMap { RexClient.isValidBlockID($0) ? $0 : nil }
        guard let blockID else { return nil }

        if eventType == "child_exited" || eventType == "child-exited" || eventType == "process_exited" {
            let code: Int32
            if let c = dataObj["exit_code"] as? Int ?? dataObj["code"] as? Int ?? obj["exit_code"] as? Int {
                code = Int32(clamping: c)
            } else {
                code = -1
            }
            return .childExited(sessionID: sessionID, blockID: blockID, exitCode: code)
        }
        if eventType == "block-close" || eventType == "block_close" || eventType == "block_closed" || eventType == "block-closed" {
            return .blockClosed(sessionID: sessionID, blockID: blockID)
        }
        return nil
    }

    /// Starts the long-lived `rex --autostart=false events --all --json` stream with 64 KB line cap and
    /// 1 s → 30 s exponential backoff reconnect + reconcile callback. Never runs during tests or demo modes.
    func startEventStream(
        rexBinaryResolver: @escaping @Sendable () -> String? = { TrustedBinaryLocator.locateRex() },
        onEvent: @escaping @Sendable (StreamEvent) -> Void,
        onReconcile: @escaping @Sendable () -> Void
    ) {
        guard !ClawbanApp.isTesting, !ClawbanApp.isDemo else { return }
        stopEventStream()
        let task = Task.detached(priority: .utility) { [weak self] in
            var backoffSeconds: Double = 1
            while !Task.isCancelled {
                guard let self else { return }
                guard RuntimeRegistry.rexEnabled(), let rexPath = rexBinaryResolver() else {
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                let ok = self.runEventStreamOnce(rexPath: rexPath, onEvent: onEvent)
                if Task.isCancelled { return }
                onReconcile()
                if ok { backoffSeconds = 1 } else { backoffSeconds = min(30, backoffSeconds * 2) }
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
        }
        lock.withLock { streamTask = task }
    }

    func stopEventStream() {
        let (task, proc) = lock.withLock { () -> (Task<Void, Never>?, Process?) in
            let t = streamTask; let p = streamProcess
            streamTask = nil; streamProcess = nil
            return (t, p)
        }
        task?.cancel()
        if let proc, proc.isRunning { proc.terminate() }
    }

    private func runEventStreamOnce(rexPath: String, onEvent: @escaping @Sendable (StreamEvent) -> Void) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rexPath)
        p.arguments = ["--autostart=false", "events", "--all", "--json"]
        p.environment = RexClient.scrubbedProcessEnvironment()
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        lock.withLock { streamProcess = p }
        defer {
            lock.withLock { if streamProcess === p { streamProcess = nil } }
            if p.isRunning { p.terminate() }
        }
        do {
            try p.run()
        } catch {
            log.notice("rex events stream failed to start: \(error.localizedDescription, privacy: .private)")
            return false
        }

        let fd = outPipe.fileHandleForReading.fileDescriptor
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var droppingOversizedLine = false
        var sawAnyData = false

        while !Task.isCancelled {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                sawAnyData = true
                for i in 0..<n {
                    let b = chunk[i]
                    if b == 0x0A { // '\n'
                        if !droppingOversizedLine && !buffer.isEmpty {
                            if let ev = Self.parseEventLine(buffer) {
                                if case .childExited(_, let bid, let code) = ev {
                                    recordChildExited(blockID: bid, exitCode: code)
                                }
                                onEvent(ev)
                            }
                        }
                        buffer.removeAll(keepingCapacity: true)
                        droppingOversizedLine = false
                    } else if !droppingOversizedLine {
                        if buffer.count < Self.maxEventLineBytes {
                            buffer.append(b)
                        } else {
                            // Drop lines exceeding 64 KB cap without unbounded memory growth.
                            droppingOversizedLine = true
                            buffer.removeAll(keepingCapacity: false)
                        }
                    }
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
        p.waitUntilExit()
        return sawAnyData && p.terminationStatus == 0
    }
}
