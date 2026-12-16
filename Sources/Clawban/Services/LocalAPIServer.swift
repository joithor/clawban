import Foundation
import Network
import Observation
import Security

/// A small HTTP/1.1 JSON API on 127.0.0.1 for the `clawban-mcp` bridge.
///
/// - `GET /tools` → `{tools:[…]}` (MCP tool definitions)
/// - `POST /call` `{name, arguments, context:{t3ThreadId?}}` → `{content:[{type:"text",text}], isError?}`
///
/// Every request needs `Authorization: Bearer <token>`. Port, token and pid are written to
/// `~/Library/Application Support/Clawban/mcp.json` (mode 0600); the token changes every launch.
@MainActor
@Observable
final class LocalAPIServer {
    static let defaultPort: UInt16 = 47821

    private(set) var port: UInt16?
    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var callCount = 0

    @ObservationIgnored private let router: ToolRouter
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let token: String = LocalAPIServer.randomToken()
    @ObservationIgnored private let queue = DispatchQueue(label: "clawban.api")

    init(router: ToolRouter) { self.router = router }

    static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban", isDirectory: true)
            .appendingPathComponent("mcp.json")
    }

    /// The stdio bridge that ships inside the app bundle.
    static var bridgePath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/clawban-mcp").path
    }

    func start() {
        guard listener == nil else { return }
        if !listen(on: Self.defaultPort) { _ = listen(on: 0) }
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
                Task { @MainActor in self?.accept(conn) }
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
        let url = Self.configURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: url)
        // Create with 0600 from the start so the token is never world-readable.
        if !fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) {
            lastError = "Couldn't write \(url.path)"
        }
    }

    private func removeConfigIfOurs() {
        let url = Self.configURL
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

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private nonisolated func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.count > 8 << 20 {
                Self.respond(conn, status: 413, json: ["error": "Request too large"])
                return
            }
            if let req = HTTPRequest(parsing: buf) {
                Task { @MainActor in await self.handle(req, conn: conn) }
            } else if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func handle(_ req: HTTPRequest, conn: NWConnection) async {
        guard req.headers["authorization"] == "Bearer \(token)" else {
            Self.respond(conn, status: 401, json: ["error": "Missing or wrong bearer token. Read it from \(Self.configURL.path)."])
            return
        }
        switch (req.method, req.path) {
        case ("GET", "/tools"):
            Self.respond(conn, status: 200, json: ["tools": ToolRouter.tools])
        case ("GET", "/health"):
            Self.respond(conn, status: 200, json: ["ok": true, "pid": Int(ProcessInfo.processInfo.processIdentifier)])
        case ("POST", "/call"):
            guard let body = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let name = body["name"] as? String else {
                Self.respond(conn, status: 400, json: ["error": "Body must be JSON {name, arguments, context}."])
                return
            }
            callCount += 1
            HangWatchdog.mark("LocalAPIServer: MCP tool call")
            let result = await router.call(name: name, arguments: body["arguments"] as? [String: Any] ?? [:],
                                           context: ToolContext(json: body["context"] as? [String: Any]))
            Self.respond(conn, status: 200, json: result.mcpJSON)
        default:
            Self.respond(conn, status: 404, json: ["error": "Unknown endpoint \(req.method) \(req.path)"])
        }
    }

    private nonisolated static func respond(_ conn: NWConnection, status: Int, json: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 413: "Payload Too Large"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}

/// Just enough HTTP/1.1 request parsing for the bridge: request line, headers, Content-Length body.
struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    /// nil while the request is still incomplete.
    init?(parsing data: Data) {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        method = String(requestLine[0]).uppercased()
        path = String(requestLine[1].split(separator: "?").first ?? "/")
        var h: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            h[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        headers = h
        let length = Int(h["content-length"] ?? "0") ?? 0
        let bodyStart = sep.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return nil }
        body = data[bodyStart..<(bodyStart + length)]
    }
}
