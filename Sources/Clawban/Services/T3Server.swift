import Foundation

/// Talks to the running T3 Code server for what its CLI can't do (settling and renaming threads, answering the
/// approvals, questions and secret requests a thread waits on).
///
/// Auth is a scoped bearer token (orchestration read + operate) that `t3 auth session issue` wrote to
/// `~/Library/Application Support/Clawban/t3-token`. The token is never logged or shown.
enum T3Server {
    static var tokenURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban/t3-token")
    }

    static var runtimeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/server-runtime.json")
    }

    static var hasToken: Bool { token() != nil }

    static func token() -> String? {
        guard let raw = try? String(contentsOf: tokenURL, encoding: .utf8) else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Issue a scoped session (read + operate threads only, one year) with the T3 CLI and keep its token in a
    /// file only this user can read. The token goes straight from the CLI's output to the file.
    static func connect() async throws {
        // Unit tests run inside the app: they must never issue a real session.
        guard !ClawbanApp.isTesting else { throw T3Error(message: "Tests can't connect to T3.") }
        let out = try await T3Client.run(["auth", "session", "issue", "--scope", "orchestration:read",
                                          "--scope", "orchestration:operate", "--label", "Clawban", "--subject", "clawban",
                                          "--ttl", "365d", "--token-only"])
        let token = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(" ") else { throw T3Error(message: "T3 didn't return a token.") }
        let fm = FileManager.default
        try fm.createDirectory(at: tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = tokenURL.appendingPathExtension("tmp")
        guard fm.createFile(atPath: tmp.path, contents: Data((token + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
            throw T3Error(message: "Couldn't save the T3 token.")
        }
        _ = try? fm.removeItem(at: tokenURL)
        try fm.moveItem(at: tmp, to: tokenURL)
    }

    /// Forget the token. The session itself stays valid until revoked in T3 (`t3 auth session revoke`).
    static func disconnect() {
        try? FileManager.default.removeItem(at: tokenURL)
    }

    /// The server's origin, always on loopback: T3 may listen on every interface, but Clawban only talks locally.
    static func origin(runtimeJSON: Data?) -> URL? {
        guard let data = runtimeJSON,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let port = (obj["port"] as? Int) ?? (obj["origin"] as? String).flatMap { URL(string: $0)?.port }
        guard let port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    static func origin() -> URL? { origin(runtimeJSON: try? Data(contentsOf: runtimeURL)) }

    // MARK: Requests (pure, tested)

    static func settleCommand(threadID: String, settled: Bool, commandID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        settled
            ? ["type": "thread.settle", "commandId": commandID, "threadId": threadID]
            : ["type": "thread.unsettle", "commandId": commandID, "threadId": threadID, "reason": "user"]
    }

    /// Rename the thread (`title`), or ask T3 to name it from its messages (`regenerate`). An explicit title
    /// cancels a pending generation.
    static func titleCommand(threadID: String, title: String?, regenerate: Bool = false,
                             commandID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        var c: [String: Any] = ["type": "thread.metadata.update", "commandId": commandID, "threadId": threadID]
        if let title { c["title"] = title }
        if regenerate { c["regenerateTitle"] = true }
        return c
    }

    /// A message that steers the thread's running turn now (what "Send now" does on a queued message in T3). With no
    /// run active, T3 just starts one. T3 picks the run to steer from `deliveryIntent`.
    static func sendNowCommand(threadID: String, message: String, commandID: String = UUID().uuidString.lowercased(),
                               messageID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        ["type": "message.dispatch", "commandId": commandID, "threadId": threadID, "messageId": messageID,
         "text": message, "attachments": [Any](), "createdBy": "agent", "creationSource": "mcp",
         "deliveryIntent": "steer", "dispatchMode": ["type": "queue_after_active"]]
    }

    /// Answers a question the thread is blocked on, as T3's own question card does. `answers` is keyed by question id.
    static func answerCommand(threadID: String, requestID: String, answers: [String: Any],
                              commandID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        ["type": "runtime-request.respond", "commandId": commandID, "threadId": threadID, "requestId": requestID,
         "answers": answers]
    }

    /// Approves or declines a command or tool call the thread is blocked on, as T3's approval card does. `decision` is
    /// one of the request's options (accept, acceptForSession, acceptAlways, decline, cancel); `feedback` goes to the
    /// agent with a decline.
    static func decisionCommand(threadID: String, requestID: String, decision: String, feedback: String? = nil,
                                commandID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        var c: [String: Any] = ["type": "runtime-request.respond", "commandId": commandID, "threadId": threadID,
                                "requestId": requestID, "decision": decision]
        if let f = feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty { c["feedback"] = f }
        return c
    }

    /// T3's `secrets.answerRequest` payload: save `secret` for the agent, or decline when it's nil. Built only to be
    /// sent; never logged or kept.
    static func secretAnswerPayload(threadID: String, turnItemID: String, secret: String?) -> [String: Any] {
        let answer: [String: Any] = secret.map { ["type": "save", "secret": $0] } ?? ["type": "decline"]
        return ["threadId": threadID, "turnItemId": turnItemID, "answer": answer]
    }

    /// A T3 error message with any copy of `secret` taken out, in case a failure ever echoes what was sent.
    static func redact(_ message: String, secret: String?) -> String {
        guard let secret, !secret.isEmpty, message.contains(secret) else { return message }
        return message.replacingOccurrences(of: secret, with: "•••")
    }

    /// Takes a queued message back before its turn starts (T3's "Cancel" on a queued message).
    static func cancelQueuedCommand(threadID: String, runID: String, commandID: String = UUID().uuidString.lowercased()) -> [String: Any] {
        ["type": "queued-run.cancel", "commandId": commandID, "threadId": threadID, "runId": runID]
    }

    static func dispatchFrame(command: [String: Any], requestID: String) throws -> String {
        try rpcFrame(tag: "orchestration.dispatchCommand", payload: command, requestID: requestID)
    }

    /// One request on T3's WebSocket RPC: `tag` is the method, e.g. `secrets.answerRequest`.
    static func rpcFrame(tag: String, payload: [String: Any], requestID: String) throws -> String {
        let frame: [String: Any] = ["_tag": "Request", "id": requestID, "tag": tag,
                                    "payload": payload, "headers": [Any]()]
        let data = try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    enum Reply: Equatable {
        case success
        case failure(String)
    }

    /// The reply to `requestID` in one WebSocket frame (an object or an array of them), or nil if the frame isn't it.
    static func parseReply(_ text: String, requestID: String) -> Reply? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        let items = (obj as? [[String: Any]]) ?? [(obj as? [String: Any])].compactMap { $0 }
        for m in items {
            switch m["_tag"] as? String {
            case "Defect":
                return .failure(describe(m["defect"]) ?? "T3 couldn't run the command.")
            case "Exit" where (m["requestId"] as? String) == requestID:
                let exit = m["exit"] as? [String: Any]
                if exit?["_tag"] as? String == "Success" { return .success }
                return .failure(failureMessage(exit) ?? "T3 refused the command.")
            default:
                continue
            }
        }
        return nil
    }

    private static func failureMessage(_ exit: [String: Any]?) -> String? {
        let causes = (exit?["cause"] as? [[String: Any]]) ?? [(exit?["cause"] as? [String: Any])].compactMap { $0 }
        for c in causes {
            if let e = c["error"] as? [String: Any], let msg = e["message"] as? String { return msg }
            if let msg = describe(c["defect"]) { return msg }
        }
        return nil
    }

    private static func describe(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let d = any as? [String: Any] { return d["message"] as? String }
        return nil
    }

    // MARK: Network

    static func setSettled(_ settled: Bool, threadID: String) async throws {
        try await dispatch(settleCommand(threadID: threadID, settled: settled))
    }

    static func sendNow(threadID: String, message: String) async throws {
        try await dispatch(sendNowCommand(threadID: threadID, message: message))
    }

    static func answer(threadID: String, requestID: String, answers: [String: Any]) async throws {
        try await dispatch(answerCommand(threadID: threadID, requestID: requestID, answers: answers))
    }

    static func decide(threadID: String, requestID: String, decision: String, feedback: String? = nil) async throws {
        try await dispatch(decisionCommand(threadID: threadID, requestID: requestID, decision: decision, feedback: feedback))
    }

    /// Hands `secret` to T3 for the agent (or declines with nil). T3 writes it to an owner-only file the agent's
    /// shell can read; it never goes into the thread's history.
    static func answerSecret(threadID: String, turnItemID: String, secret: String?) async throws {
        do {
            try await call(tag: "secrets.answerRequest",
                           payload: secretAnswerPayload(threadID: threadID, turnItemID: turnItemID, secret: secret))
        } catch let e as T3Error {
            throw T3Error(message: redact(e.message, secret: secret))
        }
    }

    static func cancelQueued(runID: String, threadID: String) async throws {
        try await dispatch(cancelQueuedCommand(threadID: threadID, runID: runID))
    }

    static func setTitle(_ title: String, threadID: String) async throws {
        try await dispatch(titleCommand(threadID: threadID, title: title))
    }

    static func regenerateTitle(threadID: String) async throws {
        try await dispatch(titleCommand(threadID: threadID, title: nil, regenerate: true))
    }

    private static func dispatch(_ command: [String: Any]) async throws {
        try await call(tag: "orchestration.dispatchCommand", payload: command)
    }

    private static func call(tag: String, payload: [String: Any]) async throws {
        guard let token = token() else {
            throw T3Error(message: "Clawban isn't connected to T3. Connect it in Settings → T3 Code.")
        }
        guard let origin = origin(),
              var parts = URLComponents(url: origin.appendingPathComponent("ws"), resolvingAgainstBaseURL: false) else {
            throw T3Error(message: "T3 Code isn't running.")
        }
        parts.scheme = "ws"
        parts.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: "2")]
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer {
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
        let requestID = "1"
        try await socket.send(.string(rpcFrame(tag: tag, payload: payload, requestID: requestID)))

        let reply = try await withThrowingTaskGroup(of: Reply.self) { group in
            group.addTask {
                while true {
                    let text: String
                    switch try await socket.receive() {
                    case .string(let s): text = s
                    case .data(let d): text = String(decoding: d, as: UTF8.self)
                    @unknown default: continue
                    }
                    if let r = parseReply(text, requestID: requestID) { return r }
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw T3Error(message: "T3 didn't answer in time.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        if case .failure(let message) = reply { throw T3Error(message: message) }
    }

    enum Connection: Equatable {
        case notConnected
        case serverDown
        case connected
        case rejected(String)

        var label: String {
            switch self {
            case .notConnected: "Not connected"
            case .serverDown: "T3 isn't running"
            case .connected: "Connected"
            case .rejected(let why): why
            }
        }
    }

    /// `GET /api/auth/session` answers 200 even without a token, so look at what it says.
    static func checkConnection() async -> Connection {
        guard let token = token() else { return .notConnected }
        guard let origin = origin() else { return .serverDown }
        var request = URLRequest(url: origin.appendingPathComponent("api/auth/session"), timeoutInterval: 5)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession(configuration: .ephemeral).data(for: request) else { return .serverDown }
        return connection(sessionJSON: data)
    }

    static func connection(sessionJSON data: Data) -> Connection {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .rejected("Unexpected answer from T3")
        }
        guard obj["authenticated"] as? Bool == true else { return .rejected("Token rejected (revoked or expired)") }
        let scopes = obj["scopes"] as? [String] ?? []
        return scopes.contains("orchestration:operate") ? .connected : .rejected("Token can't operate threads")
    }
}
