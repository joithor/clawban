import CryptoKit
import Foundation
import Network
import Observation
import Security

/// Authenticated MCP caller role.
enum MCPCallerRole: String, Codable, Equatable, Sendable {
    case interactive
    case mate
    case minion
    case card
}

/// Verified caller identity attached by `LocalAPIServer` when authenticating a scoped Rex token.
struct AuthenticatedCaller: Equatable, Sendable {
    var role: MCPCallerRole
    var boardID: UUID
    var cardID: UUID?
    var agentID: String
    var blockID: String?
}

/// Persistent `0600` scoped-token registry (`tokens/registry.json`) for Rex agents, mates, and minions.
/// Tokens survive `Clawban.app` restarts; only their SHA-256 hashes are stored in `registry.json`.
final class ScopedTokenStore: @unchecked Sendable {
    enum TokenStatus: String, Codable, Equatable, Sendable {
        case pending
        case active
    }

    struct Record: Codable, Equatable, Sendable {
        var tokenHash: String
        var role: MCPCallerRole
        var boardID: UUID
        var cardID: UUID?
        var agentID: String
        var blockID: String?
        var status: TokenStatus
        var createdAt: Date
    }

    enum AuthResult: Equatable, Sendable {
        case master
        case scoped(Record)
        case pending
        case unauthorized
    }

    enum StoreError: LocalizedError {
        case invalidAgentID(String)
        case invalidBlockID(String)
        case unknownAgent(String)
        case persistenceFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidAgentID(let id): "Invalid agentID \"\(id)\"."
            case .invalidBlockID(let id): "Invalid blockID \"\(id)\"."
            case .unknownAgent(let id): "No scoped token registered for agent \"\(id)\"."
            case .persistenceFailed(let msg): "Couldn't persist scoped token registry: \(msg)"
            }
        }
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban", isDirectory: true)
            .appendingPathComponent("tokens", isDirectory: true)
    }

    let directory: URL
    var registryURL: URL { directory.appendingPathComponent("registry.json") }

    private let lock = NSLock()
    private var records: [String: Record] = [:] // keyed by agentID
    private var activeRawTokens: [String: String] = [:] // in-memory only (for SecretRedactor registration)

    init(directory: URL = ScopedTokenStore.defaultDirectory) {
        self.directory = directory
        reloadFromDisk()
    }

    static func sha256Hex(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func tokenFileURL(for agentID: String) -> URL {
        directory.appendingPathComponent("\(agentID).token")
    }

    func reloadFromDisk() {
        let fd = Darwin.open(registryURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= 4 * 1024 * 1024 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = handle.readDataToEndOfFile()
        guard let decoded = try? JSONDecoder().decode([Record].self, from: data) else {
            return
        }
        let loaded = Dictionary(decoded.map { ($0.agentID, $0) }, uniquingKeysWith: { _, latest in latest })
        var reloadedRaw: [String: String] = [:]
        for rec in loaded.values where rec.status == .active {
            if let raw = Self.readRawTokenSafely(at: tokenFileURL(for: rec.agentID)) {
                reloadedRaw[rec.agentID] = raw
            }
        }
        lock.withLock {
            records = loaded
            for (aid, raw) in reloadedRaw { activeRawTokens[aid] = raw }
        }
        for raw in reloadedRaw.values {
            SecretRedactor.shared.registerSecret(raw)
        }
    }

    private static func readRawTokenSafely(at url: URL) -> String? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= 1024 else { return nil }
        let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readData(ofLength: 1024)
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    var allRecords: [Record] {
        lock.withLock { Array(records.values).sorted { $0.agentID < $1.agentID } }
    }

    /// Generates a 128-bit CSPRNG token in `0600` `tokens/<agentID>.token` and registers it as `.pending`.
    func issuePendingToken(
        role: MCPCallerRole,
        boardID: UUID,
        cardID: UUID? = nil,
        agentID: String,
        now: Date = .now
    ) throws -> URL {
        guard CLIModelCatalog.isValidAgentID(agentID) else { throw StoreError.invalidAgentID(agentID) }
        guard role != .interactive else { throw StoreError.persistenceFailed("Scoped tokens cannot have role interactive.") }
        let rawToken = SecureFileIO.randomHex(byteCount: 16)
        let hash = Self.sha256Hex(rawToken)
        let tokenURL = tokenFileURL(for: agentID)
        do {
            try SecureFileIO.writeAtomicPrivate(Data(rawToken.utf8), to: tokenURL, ensureDirMode: true)
        } catch {
            throw StoreError.persistenceFailed(error.localizedDescription)
        }
        let record = Record(tokenHash: hash, role: role, boardID: boardID, cardID: cardID,
                            agentID: agentID, blockID: nil, status: .pending, createdAt: now)
        do {
            try lock.withLock {
                records[agentID] = record
                activeRawTokens[agentID] = rawToken
                try persistLocked()
            }
            SecretRedactor.shared.registerSecret(rawToken)
        } catch {
            try? FileManager.default.removeItem(at: tokenURL)
            _ = lock.withLock {
                records.removeValue(forKey: agentID)
                activeRawTokens.removeValue(forKey: agentID)
            }
            throw StoreError.persistenceFailed(error.localizedDescription)
        }
        return tokenURL
    }

    /// Atomically binds `blockID` and transitions a `.pending` token to `.active`.
    func activateToken(agentID: String, blockID: String) throws {
        guard CLIModelCatalog.isValidAgentID(agentID) else { throw StoreError.invalidAgentID(agentID) }
        guard RexClient.isValidBlockID(blockID) else { throw StoreError.invalidBlockID(blockID) }
        try lock.withLock {
            guard var record = records[agentID] else { throw StoreError.unknownAgent(agentID) }
            record.blockID = blockID
            record.status = .active
            records[agentID] = record
            try persistLocked()
        }
    }

    /// Removes the token from `registry.json` and deletes `tokens/<agentID>.token`.
    func revokeToken(agentID: String) {
        guard CLIModelCatalog.isValidAgentID(agentID) else { return }
        let tokenURL = tokenFileURL(for: agentID)
        try? FileManager.default.removeItem(at: tokenURL)
        let oldRaw: String? = lock.withLock {
            let raw = activeRawTokens.removeValue(forKey: agentID)
            if records.removeValue(forKey: agentID) != nil {
                try? persistLocked()
            }
            return raw
        }
        if let oldRaw { SecretRedactor.shared.unregisterSecret(oldRaw) }
    }

    /// Prunes orphaned `.pending` entries and, when `liveBlockIDs` is known, entries whose Rex block is dead.
    @discardableResult
    func pruneOnStartup(liveBlockIDs: Set<String>? = nil) -> Int {
        var removedAgentIDs: [String] = []
        var removedRawTokens: [String] = []
        lock.withLock {
            for (agentID, rec) in records {
                if rec.status == .pending {
                    removedAgentIDs.append(agentID)
                } else if let live = liveBlockIDs, let bid = rec.blockID, !live.contains(bid) {
                    removedAgentIDs.append(agentID)
                }
            }
            for agentID in removedAgentIDs {
                records.removeValue(forKey: agentID)
                if let raw = activeRawTokens.removeValue(forKey: agentID) {
                    removedRawTokens.append(raw)
                }
            }
            if !removedAgentIDs.isEmpty {
                try? persistLocked()
            }
        }
        for raw in removedRawTokens {
            SecretRedactor.shared.unregisterSecret(raw)
        }
        for agentID in removedAgentIDs {
            try? FileManager.default.removeItem(at: tokenFileURL(for: agentID))
        }
        return removedAgentIDs.count
    }

    /// Authenticates an `Authorization: Bearer <token>` header in constant time against master + scoped tokens.
    func authenticate(authorizationHeader: String?, masterToken: String) -> AuthResult {
        guard let auth = authorizationHeader else { return .unauthorized }
        let prefix = "Bearer "
        guard auth.hasPrefix(prefix) else { return .unauthorized }
        let presented = String(auth.dropFirst(prefix.count))
        guard !presented.isEmpty else { return .unauthorized }
        if SecureFileIO.constantTimeEquals(presented, masterToken) {
            return .master
        }
        let hash = Self.sha256Hex(presented)
        let snapshot = lock.withLock { Array(records.values) }
        var matched: Record?
        for rec in snapshot {
            if SecureFileIO.constantTimeEquals(rec.tokenHash, hash) {
                matched = rec
            }
        }
        guard let matched else { return .unauthorized }
        switch matched.status {
        case .pending: return .pending
        case .active: return .scoped(matched)
        }
    }

    private func persistLocked() throws {
        let sorted = Array(records.values).sorted { $0.agentID < $1.agentID }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sorted)
        try SecureFileIO.writeAtomicPrivate(data, to: registryURL, ensureDirMode: true)
    }
}

/// A small HTTP/1.1 JSON API on 127.0.0.1 for the `clawban-mcp` bridge.
///
/// - `GET /tools` → `{tools:[…]}` (MCP tool definitions)
/// - `POST /call` `{name, arguments, context:{t3ThreadId?}}` → `{content:[{type:"text",text}], isError?}`
///
/// Every request needs `Authorization: Bearer <token>`, a valid loopback `Host`, and no `Origin` header.
/// Port, token and pid are written atomically to `~/Library/Application Support/Clawban/mcp.json` (mode 0600,
/// parent directory 0700); the token changes every launch.
@MainActor
@Observable
final class LocalAPIServer {
    static let defaultPort: UInt16 = 47821
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 8 * 1024 * 1024
    static let defaultMaxConcurrentConnections = 64
    static let defaultIdleReadTimeout: TimeInterval = 15

    private(set) var port: UInt16?
    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var callCount = 0

    @ObservationIgnored private let router: ToolRouter
    @ObservationIgnored let tokenStore: ScopedTokenStore
    @ObservationIgnored private let configURLOverride: URL?
    @ObservationIgnored private let preferredPort: UInt16
    @ObservationIgnored private let maxConcurrentConnections: Int
    @ObservationIgnored private let idleReadTimeout: TimeInterval
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let token: String = LocalAPIServer.randomToken()
    @ObservationIgnored private let queue = DispatchQueue(label: "clawban.api")
    @ObservationIgnored private let connectionState = ConnectionTracker()

    /// Exposed internally for automated hardening tests.
    var bearerTokenForTesting: String { token }

    init(
        router: ToolRouter,
        tokenStore: ScopedTokenStore = ScopedTokenStore(),
        configURL: URL? = nil,
        preferredPort: UInt16 = LocalAPIServer.defaultPort,
        maxConcurrentConnections: Int = LocalAPIServer.defaultMaxConcurrentConnections,
        idleReadTimeout: TimeInterval = LocalAPIServer.defaultIdleReadTimeout
    ) {
        self.router = router
        self.tokenStore = tokenStore
        self.configURLOverride = configURL
        self.preferredPort = preferredPort
        self.maxConcurrentConnections = maxConcurrentConnections
        self.idleReadTimeout = idleReadTimeout
        SecretRedactor.shared.registerSecret(token)
    }

    static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban", isDirectory: true)
            .appendingPathComponent("mcp.json")
    }

    private var effectiveConfigURL: URL { configURLOverride ?? Self.configURL }

    /// The stdio bridge that ships inside the app bundle.
    static var bridgePath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/clawban-mcp").path
    }

    func start() {
        guard listener == nil else { return }
        // Rehydrate persistent scoped tokens, drop orphaned `.pending` entries, and prune stale >7d prompt files.
        tokenStore.reloadFromDisk()
        tokenStore.pruneOnStartup(liveBlockIDs: nil)
        CLIModelCatalog.pruneStalePromptFiles()
        if !listen(on: preferredPort) { _ = listen(on: 0) }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        removeConfigIfOurs()
    }

    private func listen(on port: UInt16) -> Bool {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.acceptOnQueue(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                Task { @MainActor in
                    guard let self, let l, self.listener === l else { return }
                    switch state {
                    case .ready:
                        self.port = l.port?.rawValue
                        self.isRunning = true
                        self.lastError = nil
                        self.writeConfig()
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = error.localizedDescription
                        l.cancel()
                        self.listener = nil
                        // The fixed port is taken (another copy of Clawban?): use any free one.
                        if port != 0 { _ = self.listen(on: 0) }
                    case .cancelled:
                        self.isRunning = false
                    default: break
                    }
                }
            }
            listener = l
            l.start(queue: queue)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: Config file

    /// The bundle id of the shipped app. Any other build (a test or demo copy, say) must not take the MCP bridge
    /// away from a running Clawban: every mate and minion would then talk to a copy with a stale board list.
    static let productionBundleID = "com.sidpremkumar.clawban"

    /// Whether this copy may write `mcp.json`. The shipped app always may. Another build may only when no other
    /// copy that is running owns the file already (`existing`: its pid and bundle id).
    nonisolated static func mayWriteConfig(bundleID: String?, ownPID: Int,
                                           existing: (pid: Int, bundleID: String?)?,
                                           isAlive: (Int) -> Bool = { kill(pid_t($0), 0) == 0 }) -> Bool {
        if bundleID == productionBundleID { return true }
        guard let existing, existing.pid != ownPID, isAlive(existing.pid) else { return true }
        // A running copy that is itself a non-production build doesn't count: only the shipped app is protected.
        return existing.bundleID != nil && existing.bundleID != productionBundleID
    }

    private func writeConfig() {
        guard let port else { return }
        let existing = (try? Data(contentsOf: Self.configURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { obj in (obj["pid"] as? Int).map { (pid: $0, bundleID: obj["bundle"] as? String) } }
        guard Self.mayWriteConfig(bundleID: Bundle.main.bundleIdentifier, ownPID: Int(ProcessInfo.processInfo.processIdentifier),
                                  existing: existing) else {
            lastError = "Another Clawban is running; its MCP bridge stays in place."
            return
        }
        var obj: [String: Any] = ["port": Int(port), "token": token, "pid": Int(ProcessInfo.processInfo.processIdentifier),
                                  "bridge": Self.bridgePath]
        if let id = Bundle.main.bundleIdentifier { obj["bundle"] = id }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = effectiveConfigURL
        do {
            try SecureFileIO.writeAtomicPrivate(data, to: url)
        } catch {
            lastError = "Couldn't write \(url.path): \(error.localizedDescription)"
        }
    }

    private func removeConfigIfOurs() {
        let url = effectiveConfigURL
        guard let raw = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              obj["pid"] as? Int == Int(ProcessInfo.processInfo.processIdentifier) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Connections

    /// Tracks concurrent open connections and ensures each slot is released at most once.
    private final class ConnectionTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func tryAcquire(limit: Int) -> Bool {
            lock.withLock {
                guard count < limit else { return false }
                count += 1
                return true
            }
        }

        func release() {
            lock.withLock {
                if count > 0 { count -= 1 }
            }
        }

        var activeCount: Int { lock.withLock { count } }
    }

    private final class ConnectionGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        private var timeoutItem: DispatchWorkItem?
        private let tracker: ConnectionTracker
        private let conn: NWConnection

        init(conn: NWConnection, tracker: ConnectionTracker) {
            self.conn = conn
            self.tracker = tracker
        }

        func armTimeout(seconds: TimeInterval, on queue: DispatchQueue) {
            let item = DispatchWorkItem { [weak self] in
                self?.close()
            }
            lock.withLock {
                timeoutItem?.cancel()
                guard !closed else { return }
                timeoutItem = item
                queue.asyncAfter(deadline: .now() + seconds, execute: item)
            }
        }

        func cancelTimeout() {
            lock.withLock {
                timeoutItem?.cancel()
                timeoutItem = nil
            }
        }

        func close() {
            let shouldClose: Bool = lock.withLock {
                guard !closed else { return false }
                closed = true
                timeoutItem?.cancel()
                timeoutItem = nil
                return true
            }
            if shouldClose {
                conn.cancel()
                tracker.release()
            }
        }
    }

    private nonisolated func acceptOnQueue(_ conn: NWConnection) {
        guard connectionState.tryAcquire(limit: maxConcurrentConnections) else {
            conn.start(queue: queue)
            let cancelOverflow = DispatchWorkItem { conn.cancel() }
            queue.asyncAfter(deadline: .now() + 2, execute: cancelOverflow)
            Self.respond(conn, status: 503, json: ["error": "Too many concurrent connections."], onFinish: {
                cancelOverflow.cancel()
                conn.cancel()
            })
            return
        }
        let guardObj = ConnectionGuard(conn: conn, tracker: connectionState)
        conn.start(queue: queue)
        guardObj.armTimeout(seconds: idleReadTimeout, on: queue)
        receive(conn, buffer: Data(), guardObj: guardObj)
    }

    private nonisolated func receive(_ conn: NWConnection, buffer: Data, guardObj: ConnectionGuard) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { guardObj.close(); return }
            var buf = buffer
            if let data, !data.isEmpty {
                buf.append(data)
                guardObj.armTimeout(seconds: self.idleReadTimeout, on: self.queue)
            }
            if buf.count > Self.maxBodyBytes + Self.maxHeaderBytes + 4 {
                guardObj.cancelTimeout()
                Self.respond(conn, status: 413, json: ["error": "Request too large"], onFinish: { guardObj.close() })
                return
            }
            switch HTTPRequest.parse(buf, maxHeaderBytes: Self.maxHeaderBytes, maxBodyBytes: Self.maxBodyBytes) {
            case .complete(let req):
                guardObj.cancelTimeout()
                Task { @MainActor in await self.handle(req, conn: conn, guardObj: guardObj) }
            case .invalid(let status, let message):
                guardObj.cancelTimeout()
                Self.respond(conn, status: status, json: ["error": message], onFinish: { guardObj.close() })
            case .incomplete:
                if isComplete || error != nil {
                    guardObj.close()
                } else {
                    self.receive(conn, buffer: buf, guardObj: guardObj)
                }
            }
        }
    }

    private func handle(_ req: HTTPRequest, conn: NWConnection, guardObj: ConnectionGuard) async {
        let close: @Sendable () -> Void = { guardObj.close() }
        // Reject any Origin header (even empty/duplicated) and invalid Host headers before checking auth.
        if req.headers["origin"] != nil {
            Self.respond(conn, status: 403, json: ["error": "Cross-origin requests are not allowed."], onFinish: close)
            return
        }
        guard Self.isAllowedHost(req.headers["host"], port: port) else {
            Self.respond(conn, status: 403, json: ["error": "Invalid Host header."], onFinish: close)
            return
        }
        let authResult = tokenStore.authenticate(authorizationHeader: req.headers["authorization"], masterToken: token)
        let authenticatedCaller: AuthenticatedCaller?
        switch authResult {
        case .master:
            authenticatedCaller = nil
        case .scoped(let rec):
            authenticatedCaller = AuthenticatedCaller(
                role: rec.role,
                boardID: rec.boardID,
                cardID: rec.cardID,
                agentID: rec.agentID,
                blockID: rec.blockID
            )
        case .pending:
            Self.respond(conn, status: 503, json: ["error": "Agent token activation pending; retry shortly."], onFinish: close)
            return
        case .unauthorized:
            Self.respond(conn, status: 401, json: ["error": "Missing or wrong bearer token. Read it from \(effectiveConfigURL.path)."], onFinish: close)
            return
        }
        switch (req.method, req.path) {
        case ("GET", "/tools"):
            Self.respond(conn, status: 200, json: ["tools": ToolRouter.tools], onFinish: close)
        case ("GET", "/health"):
            Self.respond(conn, status: 200, json: ["ok": true, "pid": Int(ProcessInfo.processInfo.processIdentifier)], onFinish: close)
        case ("POST", "/call"):
            guard let body = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let name = body["name"] as? String else {
                Self.respond(conn, status: 400, json: ["error": "Body must be JSON {name, arguments, context}."], onFinish: close)
                return
            }
            callCount += 1
            HangWatchdog.mark("LocalAPIServer: MCP tool call")
            let result = await router.call(
                name: name,
                arguments: body["arguments"] as? [String: Any] ?? [:],
                context: ToolContext(json: body["context"] as? [String: Any], authenticatedCaller: authenticatedCaller)
            )
            Self.respond(conn, status: 200, json: result.mcpJSON, onFinish: close)
        default:
            Self.respond(conn, status: 404, json: ["error": "Unknown endpoint \(req.method) \(req.path)"], onFinish: close)
        }
    }

    nonisolated static func isAllowedHost(_ hostHeader: String?, port: UInt16?) -> Bool {
        guard let raw = hostHeader?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else {
            return false
        }
        guard let port else {
            return raw == "127.0.0.1" || raw == "localhost"
        }
        return raw == "127.0.0.1:\(port)" || raw == "localhost:\(port)"
    }

    nonisolated static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 413: return "Payload Too Large"
        case 503: return "Service Unavailable"
        default: return "OK"
        }
    }

    private nonisolated static func respond(_ conn: NWConnection, status: Int, json: Any, onFinish: @escaping @Sendable () -> Void) {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        let reason = reasonPhrase(for: status)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in onFinish() })
    }
}

/// Just enough HTTP/1.1 request parsing for the bridge: request line, strict headers, validated Content-Length body.
struct HTTPRequest: Sendable {
    enum ParseResult: Sendable {
        case complete(HTTPRequest)
        case incomplete
        case invalid(status: Int, message: String)
    }

    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    /// Tri-state parser returning immediate 400/413 on malformed framing instead of hanging or crashing on negative lengths.
    static func parse(_ data: Data,
                      maxHeaderBytes: Int = LocalAPIServer.maxHeaderBytes,
                      maxBodyBytes: Int = LocalAPIServer.maxBodyBytes) -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let sep = data.range(of: separator) else {
            if data.count > maxHeaderBytes {
                return .invalid(status: 400, message: "Request headers exceed limit.")
            }
            return .incomplete
        }
        let headerByteCount = sep.lowerBound - data.startIndex
        if headerByteCount > maxHeaderBytes {
            return .invalid(status: 400, message: "Request headers exceed limit.")
        }

        let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else {
            return .invalid(status: 400, message: "Empty HTTP request.")
        }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else {
            return .invalid(status: 400, message: "Malformed HTTP request line.")
        }
        let method = String(requestLine[0]).uppercased()
        let path = String(requestLine[1].split(separator: "?").first ?? "/")

        var h: [String: String] = [:]
        var seenContentLength = false
        var seenHost = false
        for line in lines {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(status: 400, message: "Malformed HTTP header line.")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "transfer-encoding" {
                return .invalid(status: 400, message: "Transfer-Encoding is not supported.")
            }
            if key == "content-length" {
                if seenContentLength {
                    return .invalid(status: 400, message: "Duplicate Content-Length header.")
                }
                seenContentLength = true
            }
            if key == "host" {
                if seenHost {
                    return .invalid(status: 400, message: "Duplicate Host header.")
                }
                seenHost = true
            }
            if key == "origin" {
                // Preserve any Origin header presence so a trailing empty Origin cannot overwrite it.
                if h["origin"] == nil { h["origin"] = val }
            } else {
                h[key] = val
            }
        }

        let length: Int
        if let rawLen = h["content-length"] {
            guard !rawLen.isEmpty, rawLen.allSatisfy({ $0 >= "0" && $0 <= "9" }), let parsed = Int(rawLen), parsed >= 0 else {
                return .invalid(status: 400, message: "Invalid Content-Length header.")
            }
            if parsed > maxBodyBytes {
                return .invalid(status: 413, message: "Request body exceeds \(maxBodyBytes) byte limit.")
            }
            length = parsed
        } else {
            length = 0
        }

        let bodyStart = sep.upperBound
        let available = data.endIndex - bodyStart
        guard available >= length else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + length)])
        return .complete(HTTPRequest(method: method, path: path, headers: h, body: body))
    }

    /// Backwards-compatible failable init for callers that only check for complete requests.
    init?(parsing data: Data) {
        if case .complete(let req) = Self.parse(data) {
            self = req
        } else {
            return nil
        }
    }

    init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}
