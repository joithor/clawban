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
    private var streamStopped = true
    private var streamGeneration: UInt64 = 0
    private var streamProcess: Process?
    private let streamQueue = DispatchQueue(label: "clawban.rex.events", qos: .utility)
    private let log = Logger(subsystem: "Clawban", category: "RexTelemetry")
    private let redactor: SecretRedactor

    init(
        stateDirectory: URL = RexTelemetry.defaultStateDirectory,
        redactor: SecretRedactor = .shared
    ) {
        self.stateDirectory = stateDirectory
        self.redactor = redactor
    }

    deinit {
        stopEventStream()
    }

    var isEventStreamRunning: Bool {
        lock.withLock { !streamStopped }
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

    // MARK: - Cleanup & 7-day startup GC (`O_DIRECTORY|O_NOFOLLOW` + `unlinkat`)

    func deleteStateFiles(agentID: String) {
        guard CLIModelCatalog.isValidAgentID(agentID) else { return }
        let prefix = "\(agentID)."
        removeMatchingStateFiles { name, _ in
            name.hasPrefix(prefix) && name.hasSuffix(".json")
        }
    }

    func pruneStaleStateFiles(olderThan retentionSeconds: TimeInterval = stateRetentionSeconds, now: Date = .now) {
        removeMatchingStateFiles { name, st in
            guard name.hasSuffix(".json") else { return false }
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            return now.timeIntervalSince(mtime) >= retentionSeconds
        }
    }

    private func removeMatchingStateFiles(predicate: (_ fileName: String, _ st: stat) -> Bool) {
        let dirFD = Darwin.open(stateDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return }
        guard let dir = fdopendir(dirFD) else {
            Darwin.close(dirFD)
            return
        }
        defer { closedir(dir) }

        var toUnlink: [String] = []
        while let entryPtr = readdir(dir) {
            var dname = entryPtr.pointee.d_name
            let name = withUnsafePointer(to: &dname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name == "." || name == ".." || name.hasPrefix(".") { continue }
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG else { continue }
            if predicate(name, st) {
                toUnlink.append(name)
            }
        }
        for name in toUnlink {
            _ = unlinkat(dirFD, name, 0)
        }
    }

    // MARK: - Tier 2 event line parser + long-lived `rex --autostart=false events --all --json` stream

    static func parseEventLine(_ line: Data) -> StreamEvent? {
        guard line.count <= maxEventLineBytes,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        let rawType = (obj["type"] as? String) ?? (obj["event"] as? String) ?? (obj["kind"] as? String) ?? ""
        let topType = rawType.lowercased()

        // Unwrap live Rex 1.0.2+ nested `session_event` envelope:
        // {"type":"session_event","payload":{"session_id":"session:...","event":{"type":"block_event","payload":{"block_id":"block:...","name":"child_exited","payload":{"exit_code":7}}}}}
        // {"type":"session_event","payload":{"session_id":"session:...","event":{"type":"block_closed","payload":{"block_id":"block:..."}}}}
        if topType == "session_event",
           let sessionPayload = obj["payload"] as? [String: Any],
           let innerEvent = sessionPayload["event"] as? [String: Any],
           let innerType = (innerEvent["type"] as? String)?.lowercased(),
           let innerPayload = innerEvent["payload"] as? [String: Any] {
            let sid = (sessionPayload["session_id"] as? String).flatMap { RexClient.isValidSessionID($0) ? $0 : nil }
            let bid = (innerPayload["block_id"] as? String).flatMap { RexClient.isValidBlockID($0) ? $0 : nil }
            guard let bid else { return nil }

            if innerType == "block_closed" || innerType == "block-closed" || innerType == "block_close" || innerType == "block-close" {
                return .blockClosed(sessionID: sid, blockID: bid)
            }
            if innerType == "block_event",
               let name = (innerPayload["name"] as? String)?.lowercased(),
               name == "child_exited" || name == "child-exited" || name == "process_exited" {
                let nested = innerPayload["payload"] as? [String: Any]
                let code: Int32
                if let c = nested?["exit_code"] as? Int ?? nested?["code"] as? Int ?? innerPayload["exit_code"] as? Int {
                    code = Int32(clamping: c)
                } else {
                    code = -1
                }
                return .childExited(sessionID: sid, blockID: bid, exitCode: code)
            }
            return nil
        }

        let eventType = topType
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

    /// Starts the long-lived `rex --autostart=false events --all --json` stream on a dedicated utility DispatchQueue
    /// (never pinning a Swift Concurrency cooperative pool thread) with 64 KB line cap and 1 s -> 30 s exponential backoff.
    func startEventStream(
        rexBinaryResolver: @escaping @Sendable () -> String? = { TrustedBinaryLocator.locateRex() },
        onEvent: @escaping @Sendable (StreamEvent) -> Void,
        onReconcile: @escaping @Sendable () -> Void
    ) {
        guard !ClawbanApp.isTesting, !ClawbanApp.isDemo else { return }
        stopEventStream()
        let generation: UInt64 = lock.withLock {
            streamStopped = false
            streamGeneration &+= 1
            return streamGeneration
        }
        scheduleStreamLoop(generation: generation, backoffSeconds: 1,
                           rexBinaryResolver: rexBinaryResolver, onEvent: onEvent, onReconcile: onReconcile)
    }

    func stopEventStream() {
        let proc: Process? = lock.withLock {
            streamStopped = true
            streamGeneration &+= 1
            let p = streamProcess
            streamProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            }
        }
    }

    private func isStreamActive(generation: UInt64) -> Bool {
        lock.withLock { !streamStopped && streamGeneration == generation }
    }

    private func scheduleStreamLoop(
        generation: UInt64,
        backoffSeconds: Double,
        rexBinaryResolver: @escaping @Sendable () -> String?,
        onEvent: @escaping @Sendable (StreamEvent) -> Void,
        onReconcile: @escaping @Sendable () -> Void
    ) {
        streamQueue.async { [weak self] in
            guard let self, self.isStreamActive(generation: generation) else { return }
            guard RuntimeRegistry.rexEnabled(), let rexPath = rexBinaryResolver() else {
                self.streamQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.scheduleStreamLoop(generation: generation, backoffSeconds: 1,
                                             rexBinaryResolver: rexBinaryResolver, onEvent: onEvent, onReconcile: onReconcile)
                }
                return
            }
            let ok = self.runEventStreamOnce(rexPath: rexPath, generation: generation, onEvent: onEvent)
            guard self.isStreamActive(generation: generation) else { return }
            onReconcile()
            let nextBackoff = ok ? 1.0 : min(30.0, backoffSeconds * 2.0)
            self.streamQueue.asyncAfter(deadline: .now() + nextBackoff) { [weak self] in
                self?.scheduleStreamLoop(generation: generation, backoffSeconds: nextBackoff,
                                         rexBinaryResolver: rexBinaryResolver, onEvent: onEvent, onReconcile: onReconcile)
            }
        }
    }

    private func runEventStreamOnce(
        rexPath: String,
        generation: UInt64,
        onEvent: @escaping @Sendable (StreamEvent) -> Void
    ) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rexPath)
        p.arguments = ["--autostart=false", "events", "--all", "--json"]
        p.environment = RexClient.scrubbedProcessEnvironment()
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice

        // Hold lock across stop-check + process launch so `stopEventStream` can never race with `p.run()`.
        let launched: Bool = lock.withLock {
            guard !streamStopped && streamGeneration == generation else { return false }
            do {
                try p.run()
                streamProcess = p
                return true
            } catch {
                log.notice("rex events stream failed to start: \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
        // Close parent's write end immediately so EOF is delivered cleanly when the child exits.
        try? outPipe.fileHandleForWriting.close()
        guard launched else {
            try? outPipe.fileHandleForReading.close()
            return false
        }
        defer {
            try? outPipe.fileHandleForReading.close()
            lock.withLock { if streamProcess === p { streamProcess = nil } }
            if p.isRunning { p.terminate() }
        }

        let fd = outPipe.fileHandleForReading.fileDescriptor
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var droppingOversizedLine = false
        var sawAnyData = false

        while isStreamActive(generation: generation) {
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
