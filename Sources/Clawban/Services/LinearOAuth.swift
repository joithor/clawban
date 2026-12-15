import AppKit
import CryptoKit
import Foundation
import Network

/// Tokens from signing in through Linear's MCP server (mcp.linear.app), saved as JSON in `Secrets`.
struct LinearOAuthTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    /// The client registered (dynamic client registration) for this sign-in; refreshes must use the same one.
    var clientID: String

    /// Refresh a minute early so a request never goes out with a token that expires on the way.
    var needsRefresh: Bool { expiresAt.map { $0.timeIntervalSinceNow < 60 } ?? false }
}

/// "Sign in with Linear" without an API key: OAuth 2.1 against Linear's MCP server, which lets any app register
/// itself (RFC 7591) and sign in with PKCE through a loopback redirect, so there's no OAuth app to set up either.
enum LinearOAuth {
    static let issuer = URL(string: "https://mcp.linear.app")!
    static let resource = "https://mcp.linear.app/mcp"
    static let scope = "read write"

    static var authorizeURL: URL { issuer.appending(path: "authorize") }
    static var tokenURL: URL { issuer.appending(path: "token") }
    static var registerURL: URL { issuer.appending(path: "register") }

    /// Signs in: registers a client for a fresh loopback redirect, opens Linear's consent page in the browser and
    /// waits (up to 5 minutes) for the redirect, then trades the code for tokens.
    static func signIn(session: URLSession = .shared) async throws -> LinearOAuthTokens {
        let receiver = try await LoopbackReceiver.start()
        defer { receiver.stop() }
        let redirect = "http://127.0.0.1:\(receiver.port)/callback"
        let clientID = try await register(redirect: redirect, session: session)

        let verifier = randomString(48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomString(16)
        var url = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect), .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: state),
            .init(name: "scope", value: scope), .init(name: "resource", value: resource),
        ]
        let consent = url.url!
        await MainActor.run { _ = NSWorkspace.shared.open(consent) }

        let params = try await receiver.waitForCallback(timeout: .seconds(300))
        if let error = params["error"] {
            throw LinearError(message: "Linear sign-in failed: \(params["error_description"] ?? error)")
        }
        guard params["state"] == state, let code = params["code"] else {
            throw LinearError(message: "Linear sign-in failed: the reply didn't match the request.")
        }
        return try await token(form: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
            "client_id": clientID, "code_verifier": verifier, "resource": resource,
        ], clientID: clientID, session: session)
    }

    static func refresh(_ tokens: LinearOAuthTokens, session: URLSession = .shared) async throws -> LinearOAuthTokens {
        guard let refreshToken = tokens.refreshToken else {
            throw LinearError(message: "Your Linear sign-in expired. Sign in again in Settings.")
        }
        var new = try await token(form: [
            "grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": tokens.clientID,
            "resource": resource,
        ], clientID: tokens.clientID, session: session)
        // Servers may keep the refresh token unchanged and leave it out of the reply.
        if new.refreshToken == nil { new.refreshToken = refreshToken }
        return new
    }

    private static func register(redirect: String, session: URLSession) async throws -> String {
        var request = URLRequest(url: registerURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Clawban", "redirect_uris": [redirect],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ])
        let (body, response) = try await session.data(for: request)
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = obj["client_id"] as? String else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw LinearError(message: "Linear refused to register Clawban (HTTP \(status)): \(String(decoding: body.prefix(200), as: UTF8.self))")
        }
        return id
    }

    private static func token(form: [String: String], clientID: String, session: URLSession) async throws -> LinearOAuthTokens {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var c = URLComponents()
        c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" alone, which a form body reads as a space.
        request.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (body, response) = try await session.data(for: request)
        let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard let access = obj["access_token"] as? String else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let why = obj["error_description"] as? String ?? obj["error"] as? String ?? "HTTP \(status)"
            throw LinearError(message: "Linear sign-in failed: \(why). Sign in again in Settings.")
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue
        return LinearOAuthTokens(accessToken: access, refreshToken: obj["refresh_token"] as? String,
                                 expiresAt: expiresIn.map { Date.now.addingTimeInterval($0) }, clientID: clientID)
    }

    private static func randomString(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b).base64URL
    }
}

/// Keeps the signed-in tokens, refreshing them when they expire, and saves each new pair (see `Secrets`).
actor LinearOAuthSession {
    static let secretsAccount = "linear-oauth"
    private(set) var tokens: LinearOAuthTokens
    private var refreshing: Task<LinearOAuthTokens, Error>?
    private let session: URLSession
    private let save: @Sendable (LinearOAuthTokens) -> Void

    init(tokens: LinearOAuthTokens, session: URLSession = .shared,
         save: @escaping @Sendable (LinearOAuthTokens) -> Void = { LinearOAuthSession.store($0) }) {
        self.tokens = tokens
        self.session = session
        self.save = save
    }

    /// A token good for the next request; `force` refreshes even one that looks valid (after a 401).
    func accessToken(force: Bool = false) async throws -> String {
        if !force && !tokens.needsRefresh { return tokens.accessToken }
        if let refreshing { return try await refreshing.value.accessToken }
        let current = tokens
        let task = Task { try await LinearOAuth.refresh(current, session: session) }
        refreshing = task
        defer { refreshing = nil }
        let new = try await task.value
        tokens = new
        save(new)
        return new.accessToken
    }

    static func load() -> LinearOAuthTokens? {
        guard let json = Secrets.get(secretsAccount) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(LinearOAuthTokens.self, from: Data(json.utf8))
    }

    static func store(_ tokens: LinearOAuthTokens) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(tokens) else { return }
        Secrets.set(String(decoding: data, as: UTF8.self), for: secretsAccount)
    }
}

/// A one-shot HTTP listener on 127.0.0.1 that catches the OAuth redirect.
final class LoopbackReceiver: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "clawban.oauth")
    private let lock = NSLock()
    private var result: [String: String]?
    private var waiter: CheckedContinuation<[String: String], Error>?

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> LoopbackReceiver {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "clawban.oauth.start")
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            // The handler runs on `queue` and can see more states after the first that counts: resume once.
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e): if once.claim() { cont.resume(throwing: e) }
                case .cancelled: if once.claim() { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }
        let r = LoopbackReceiver(listener: listener, port: port)
        listener.newConnectionHandler = { [weak r] conn in r?.accept(conn) }
        return r
    }

    func stop() {
        listener.cancel()
        finish(.failure(CancellationError()))
    }

    func waitForCallback(timeout: Duration) async throws -> [String: String] {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finish(.failure(LinearError(message: "Linear sign-in timed out. Try again.")))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if let result { lock.unlock(); cont.resume(returning: result); return }
                waiter = cont
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ outcome: Result<[String: String], Error>) {
        lock.lock()
        if case .success(let params) = outcome, result == nil { result = params }
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(with: outcome)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, _, _ in
            guard let self, let data else { conn.cancel(); return }
            // Only the request line matters: "GET /callback?code=…&state=… HTTP/1.1".
            let line = String(decoding: data.prefix(while: { $0 != 13 && $0 != 10 }), as: UTF8.self)
            let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let comps = URLComponents(string: "http://127.0.0.1\(target)")
            guard comps?.path == "/callback" else {
                Self.reply(conn, status: "404 Not Found", text: "Not found."); return
            }
            var params: [String: String] = [:]
            for item in comps?.queryItems ?? [] { params[item.name] = item.value ?? "" }
            let ok = params["code"] != nil
            Self.reply(conn, status: "200 OK", text: ok ? "Signed in to Linear. You can close this tab and go back to Clawban."
                                                       : "Linear sign-in didn't finish. You can close this tab.")
            self.finish(.success(params))
        }
    }

    private static func reply(_ conn: NWConnection, status: String, text: String) {
        let html = "<!doctype html><meta charset=utf-8><title>Clawban</title><body style=\"font:15px -apple-system;padding:40px\">\(text)</body>"
        let body = Data(html.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// True for the first caller of `claim` only.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
