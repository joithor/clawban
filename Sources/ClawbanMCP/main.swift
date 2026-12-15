// clawban-mcp: a stdio MCP server that forwards to the Clawban app's local HTTP API.
//
// Protocol: newline-delimited JSON-RPC 2.0 on stdin/stdout. stdout carries protocol messages only;
// every log line goes to stderr. Connection details (port, bearer token) come from
// ~/Library/Application Support/Clawban/mcp.json, which the app writes when it starts. If the app
// isn't running, the bridge launches it and waits for it.

import Darwin
import Foundation

let serverVersion = "0.1.0"
let defaultProtocolVersion = "2025-06-18"
let bundleID = "com.sidpremkumar.clawban"


func log(_ message: String) {
    FileHandle.standardError.write(Data("clawban-mcp: \(message)\n".utf8))
}

func send(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
        log("couldn't encode a response")
        return
    }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func reply(_ id: Any, result: Any) {
    send(["jsonrpc": "2.0", "id": id, "result": result])
}

func replyError(_ id: Any, code: Int, _ message: String) {
    send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
}

// MARK: - App connection

struct AppConfig {
    var port: Int
    var token: String
    var isScopedToken: Bool
}

enum BridgeError: Error, CustomStringConvertible {
    case appUnavailable(String)
    case scopedTokenUnavailable(String)
    case http(Int, String)
    case transport(String)

    var description: String {
        switch self {
        case .appUnavailable(let s): s
        case .scopedTokenUnavailable(let s): s
        case .http(let code, let s): "Clawban returned HTTP \(code): \(s)"
        case .transport(let s): s
        }
    }
}

let configURL: URL = {
    if let override = ProcessInfo.processInfo.environment["CLAWBAN_MCP_CONFIG"], !override.isEmpty {
        return URL(fileURLWithPath: override)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Clawban/mcp.json")
}()

/// Returns true whenever `CLAWBAN_TOKEN_FILE` is present in the environment (even empty/whitespace),
/// ensuring scoped Rex callers ALWAYS fail closed and NEVER fall back to `mcp.json`'s master token.
func hasScopedTokenEnv() -> Bool {
    ProcessInfo.processInfo.environment.keys.contains("CLAWBAN_TOKEN_FILE")
}

func scopedTokenFilePath() -> String? {
    guard let raw = ProcessInfo.processInfo.environment["CLAWBAN_TOKEN_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else { return nil }
    return raw
}

/// Reads a scoped token file safely (`O_NOFOLLOW | O_NONBLOCK`, regular file `<= 4096` bytes).
func readRegularPrivateFile(_ path: String, maxBytes: Int = 4096) -> Data? {
    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_size > 0, st.st_size <= maxBytes else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    return handle.readData(ofLength: maxBytes)
}

func readConfigResult() -> Result<AppConfig, BridgeError>? {
    if hasScopedTokenEnv() {
        guard let tokenPath = scopedTokenFilePath() else {
            return .failure(.scopedTokenUnavailable("CLAWBAN_TOKEN_FILE is set but empty; refusing fallback to mcp.json."))
        }
        guard let tokenData = readRegularPrivateFile(tokenPath) else {
            return .failure(.scopedTokenUnavailable("Scoped token file missing, non-regular, or unreadable (\(tokenPath)); refusing fallback to mcp.json."))
        }
        let scoped = String(decoding: tokenData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scoped.isEmpty else {
            return .failure(.scopedTokenUnavailable("Scoped token file is empty (\(tokenPath)); refusing fallback to mcp.json."))
        }
        guard let data = try? Data(contentsOf: configURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = obj["port"] as? Int, port > 0 && port <= 65535 else { return nil }
        return .success(AppConfig(port: port, token: scoped, isScopedToken: true))
    }

    guard let data = try? Data(contentsOf: configURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let port = obj["port"] as? Int, port > 0 && port <= 65535 else { return nil }
    guard let token = obj["token"] as? String, !token.isEmpty else { return nil }
    return .success(AppConfig(port: port, token: token, isScopedToken: false))
}

func readConfig() -> AppConfig? {
    if case .success(let c)? = readConfigResult() { return c }
    return nil
}

let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 300
    c.timeoutIntervalForResource = 300
    c.connectionProxyDictionary = [:]
    return URLSession(configuration: c)
}()

/// One blocking HTTP request to the app.
func request(_ config: AppConfig, method: String, path: String, body: [String: Any]? = nil,
             timeout: TimeInterval) -> Result<Any, BridgeError> {
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(config.port)\(path)")!, timeoutInterval: timeout)
    req.httpMethod = method
    req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
    if let body {
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    }
    let done = DispatchSemaphore(value: 0)
    var outcome: Result<Any, BridgeError> = .failure(.transport("No response from Clawban."))
    session.dataTask(with: req) { data, response, error in
        defer { done.signal() }
        if let error {
            outcome = .failure(.transport("Couldn't reach Clawban on port \(config.port): \(error.localizedDescription)"))
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        guard status == 200, let json else {
            let msg = (json as? [String: Any])?["error"] as? String ?? data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            outcome = .failure(.http(status, msg))
            return
        }
        outcome = .success(json)
    }.resume()
    done.wait()
    return outcome
}

enum HealthStatus {
    case healthy
    case pendingActivation
    case unauthorized
    case unavailable
}

func checkHealth(_ config: AppConfig) -> HealthStatus {
    switch request(config, method: "GET", path: "/health", timeout: 2) {
    case .success:
        return .healthy
    case .failure(.http(503, _)):
        return .pendingActivation
    case .failure(.http(401, _)):
        return .unauthorized
    case .failure:
        return .unavailable
    }
}

func healthy(_ config: AppConfig) -> Bool {
    checkHealth(config) == .healthy
}

/// The .app bundle this executable lives in (Clawban.app/Contents/MacOS/clawban-mcp), if any.
func enclosingAppBundle() -> URL? {
    var url = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    if let exe = Bundle.main.executableURL { url = exe.resolvingSymlinksInPath() }
    while url.path != "/" {
        url.deleteLastPathComponent()
        if url.pathExtension == "app" { return url }
    }
    return nil
}

@discardableResult
func run(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.standardError  // never pollute the protocol stream
    p.standardError = FileHandle.standardError
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        log("couldn't run \(path): \(error.localizedDescription)")
        return -1
    }
}

/// A config whose app answers /health, launching Clawban if needed.
/// When `CLAWBAN_TOKEN_FILE` is set, fails closed on missing token or 401, and retries briefly on 503 (`pending` bind race).
func connect() -> Result<AppConfig, BridgeError> {
    let isScoped = hasScopedTokenEnv()

    if let res = readConfigResult() {
        switch res {
        case .failure(let err):
            return .failure(err)
        case .success(let c):
            switch checkHealth(c) {
            case .healthy:
                return .success(c)
            case .pendingActivation where isScoped:
                return waitForPendingActivation(c)
            case .unauthorized where isScoped:
                return .failure(.http(401, "Scoped Clawban token was rejected; refusing fallback to mcp.json."))
            case .unauthorized, .unavailable, .pendingActivation:
                break
            }
        }
    } else if isScoped {
        guard let tokenPath = scopedTokenFilePath() else {
            return .failure(.scopedTokenUnavailable("CLAWBAN_TOKEN_FILE is set but empty; refusing fallback to mcp.json."))
        }
        if readRegularPrivateFile(tokenPath) == nil {
            return .failure(.scopedTokenUnavailable("Scoped token file missing, non-regular, or unreadable (\(tokenPath)); refusing fallback to mcp.json."))
        }
    }

    log("Clawban isn't running; launching it")
    var launched = run("/usr/bin/open", ["-g", "-b", bundleID]) == 0
    if !launched, let app = enclosingAppBundle() {
        log("open -b failed; opening \(app.path)")
        launched = run("/usr/bin/open", ["-g", app.path]) == 0
    }
    if !launched {
        return .failure(.appUnavailable("Couldn't launch Clawban. Open the Clawban app, then try again."))
    }
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
        Thread.sleep(forTimeInterval: 0.4)
        guard let res = readConfigResult() else { continue }
        switch res {
        case .failure(let err):
            return .failure(err)
        case .success(let c):
            switch checkHealth(c) {
            case .healthy: return .success(c)
            case .pendingActivation where isScoped: return waitForPendingActivation(c)
            case .unauthorized where isScoped:
                return .failure(.http(401, "Scoped Clawban token was rejected; refusing fallback to mcp.json."))
            case .unauthorized, .unavailable, .pendingActivation:
                continue
            }
        }
    }
    return .failure(.appUnavailable("Clawban was launched but its local server didn't come up within 12 s. "
                                    + "Open Clawban and check Settings → MCP."))
}

/// Bounded short retry for HTTP 503 during the sub-second Rex `pending` -> `active` token bind window.
func waitForPendingActivation(_ config: AppConfig) -> Result<AppConfig, BridgeError> {
    let delays: [TimeInterval] = [0.15, 0.2, 0.25, 0.3, 0.4, 0.5]
    for delay in delays {
        Thread.sleep(forTimeInterval: delay)
        switch checkHealth(config) {
        case .healthy: return .success(config)
        case .pendingActivation: continue
        case .unauthorized:
            return .failure(.http(401, "Scoped Clawban token was rejected; refusing fallback to mcp.json."))
        case .unavailable:
            return .failure(.transport("Lost connection to Clawban while waiting for scoped token activation."))
        }
    }
    return .failure(.http(503, "Scoped agent token stayed pending after bounded retry."))
}

var cachedConfig: AppConfig?

/// Calls the app, reconnecting once if it restarted (new port or token) or went away.
/// Scoped callers fail closed on 401 and perform a bounded short retry on HTTP 503.
func callApp(method: String, path: String, body: [String: Any]? = nil, timeout: TimeInterval = 280) -> Result<Any, BridgeError> {
    let isScoped = hasScopedTokenEnv()
    let pendingBackoff: [TimeInterval] = [0.15, 0.2, 0.3, 0.4, 0.5]

    for attempt in 0..<2 {
        let config: AppConfig
        if attempt == 0, let c = cachedConfig {
            config = c
        } else {
            switch connect() {
            case .success(let c): config = c
            case .failure(let e): return .failure(e)
            }
        }
        cachedConfig = config
        var r = request(config, method: method, path: path, body: body, timeout: timeout)
        if isScoped {
            var retryIdx = 0
            while case .failure(.http(503, _)) = r, retryIdx < pendingBackoff.count {
                Thread.sleep(forTimeInterval: pendingBackoff[retryIdx])
                retryIdx += 1
                r = request(config, method: method, path: path, body: body, timeout: timeout)
            }
        }
        switch r {
        case .success: return r
        case .failure(.http(let code, _)) where code == 401:
            cachedConfig = nil
            if isScoped {
                // Fail closed: never fall back to `mcp.json` token when `CLAWBAN_TOKEN_FILE` is set.
                return r
            }
        case .failure(.transport):
            cachedConfig = nil
        case .failure:
            return r
        }
        if attempt == 1 { return r }
    }
    return .failure(.transport("Couldn't reach Clawban."))
}

// MARK: - MCP methods

func handle(_ msg: [String: Any]) {
    let method = msg["method"] as? String ?? ""
    let id = msg["id"]
    let params = msg["params"] as? [String: Any] ?? [:]

    // Notifications (no id) never get a response.
    guard let id, !(id is NSNull) else {
        if !method.hasPrefix("notifications/") && !method.isEmpty { log("ignoring notification \(method)") }
        return
    }

    switch method {
    case "initialize":
        let version = (params["protocolVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultProtocolVersion
        reply(id, result: [
            "protocolVersion": version,
            "capabilities": ["tools": [String: Any]()],
            "serverInfo": ["name": "clawban", "version": serverVersion],
            "instructions": "Clawban is the user's kanban app. Use these tools to plan work as boards and cards, "
                + "link Linear projects, start coding agents (T3 Code or Rex) on cards, and report progress. Include the "
                + "clawban:// links from tool results in replies so the user can open the board. "
                + "Cards are handed to agents that see only the card, so write every card's notes as a complete, "
                + "explicit brief: Goal, Context, numbered Steps with exact files and commands, Done when "
                + "(checklist), Verify, Out of scope.",
        ])
    case "ping":
        reply(id, result: [String: Any]())
    case "tools/list":
        switch callApp(method: "GET", path: "/tools", timeout: 15) {
        case .success(let json):
            let tools = (json as? [String: Any])?["tools"] as? [Any] ?? []
            reply(id, result: ["tools": tools])
        case .failure(let e):
            replyError(id, code: -32603, e.description)
        }
    case "tools/call":
        guard let name = params["name"] as? String else {
            replyError(id, code: -32602, "tools/call needs params.name")
            return
        }
        var context: [String: Any] = [:]
        // Forward T3CODE_THREAD_ID first (D1), plus Rex agent/block identifiers when present.
        let env = ProcessInfo.processInfo.environment
        if let thread = env["T3CODE_THREAD_ID"], !thread.isEmpty {
            context["t3ThreadId"] = thread
        }
        if let agentID = env["CLAWBAN_AGENT_ID"], !agentID.isEmpty {
            context["clawbanAgentId"] = agentID
        }
        if let rexBlock = env["REX_BLOCK"], !rexBlock.isEmpty {
            context["rexBlockId"] = rexBlock
        }
        let body: [String: Any] = ["name": name, "arguments": params["arguments"] as? [String: Any] ?? [:], "context": context]
        switch callApp(method: "POST", path: "/call", body: body) {
        case .success(let json):
            let obj = json as? [String: Any] ?? [:]
            reply(id, result: ["content": obj["content"] ?? [], "isError": obj["isError"] as? Bool ?? false])
        case .failure(let e):
            // A tool-level error lets the agent read the message and tell the user what to do.
            reply(id, result: ["content": [["type": "text", "text": e.description]], "isError": true])
        }
    default:
        replyError(id, code: -32601, "Method not found: \(method)")
    }
}

// MARK: - Main loop

if CommandLine.arguments.contains("--version") {
    print("clawban-mcp \(serverVersion)")
    exit(0)
}

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let data = trimmed.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: data) else {
        send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        continue
    }
    if let batch = parsed as? [[String: Any]] {
        batch.forEach(handle)
    } else if let msg = parsed as? [String: Any] {
        handle(msg)
    } else {
        send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request"]])
    }
}
