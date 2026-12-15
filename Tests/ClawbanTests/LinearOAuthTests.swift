import XCTest
@testable import Clawban

/// Plays Linear's MCP server (tool replies shaped like the real ones, sent as server-sent events), its token
/// endpoint and the GraphQL API. The MCP server accepts only "Bearer fresh"; GraphQL only the API key "lin_api_ok".
final class FakeOAuthProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var tokenForms: [String] = []
    nonisolated(unsafe) static var toolCalls: [(name: String, args: [String: Any])] = []
    static let lock = NSLock()

    static func reset() { lock.lock(); requests = []; tokenForms = []; toolCalls = []; lock.unlock() }
    static var paths: [String] { lock.lock(); defer { lock.unlock() }; return requests.map { $0.url?.path ?? "" } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOAuthProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    static let teamID = "d9896c67-9f93-4dd1-aed2-443191a9abc6"

    /// A tool's reply, as the JSON text the server puts in its content.
    static func tool(_ name: String, _ args: [String: Any]) -> (Any, Bool) {
        switch name {
        case "whoami":
            return (["user": ["id": "u1", "name": "Ada"], "workspace": ["name": "W"]], false)
        case "list_teams":
            return (["teams": [["id": teamID, "key": "ENG", "name": "Engineering"],
                               ["id": "sub-team", "key": "POD", "name": "Pod"]], "hasNextPage": false], false)
        case "list_projects":
            return (["projects": [
                ["id": "p-1", "uuid": "uuid-p1", "name": "Billing", "url": "https://linear.app/x/project/p-1",
                 "status": ["type": "started"], "teams": [["id": teamID, "name": "Engineering"]]],
                ["uuid": "uuid-p2", "name": "Shipped", "status": ["type": "completed"], "teams": [["id": teamID]]],
                ["uuid": "uuid-p3", "name": "By key", "status": ["type": "planned"], "teams": ["POD"]],
                ["uuid": "uuid-p4", "name": "Hidden team", "status": ["type": "started"], "teams": [["id": "other"]]],
            ], "hasNextPage": false], false)
        case "list_issue_statuses":
            // Server order isn't board order.
            return ([["id": "s-done", "type": "completed", "name": "Done"], ["id": "s-prog", "type": "started", "name": "In Progress"],
                     ["id": "s-back", "type": "backlog", "name": "Backlog"], ["id": "s-triage", "type": "triage", "name": "Triage"]], false)
        case "list_issues":
            return (["issues": [
                ["id": "ENG-2", "uuid": "uuid-2", "title": "Child", "description": "d", "priority": ["value": 2, "name": "High"],
                 "url": "https://linear.app/x/issue/ENG-2", "updatedAt": "2026-12-11T17:34:04.989Z", "dueDate": "2026-12-15",
                 "archivedAt": NSNull(), "status": "In Progress", "statusType": "started", "labels": ["Bug"],
                 "projectId": NSNull(), "parentId": "ENG-1", "team": "Engineering", "teamId": teamID],
                ["id": "POD-9", "uuid": "uuid-9", "title": "Sub-team issue", "priority": ["value": 0, "name": "No priority"],
                 "url": "u", "updatedAt": "2026-12-11T17:34:04.989Z", "status": "Todo", "statusType": "unstarted",
                 "labels": [], "teamId": "sub-team"],
            ], "hasNextPage": false], false)
        case "get_issue":
            return (["error": "invalid_request", "message": "Could not find referenced Issue.", "status": 400], true)
        default:
            return ("Unknown tool \(name)", true)
        }
    }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                body.append(buf, count: n)
            }
            stream.close()
        }
        Self.lock.lock()
        Self.requests.append(request)
        Self.lock.unlock()

        let auth = request.value(forHTTPHeaderField: "Authorization")
        var status = 200
        var contentType = "application/json"
        let data: Data
        switch request.url?.path {
        case "/token":
            Self.lock.lock(); Self.tokenForms.append(String(decoding: body, as: UTF8.self)); Self.lock.unlock()
            data = try! JSONSerialization.data(withJSONObject: ["access_token": "fresh", "token_type": "Bearer", "expires_in": 3600])
        case "/mcp":
            guard auth == "Bearer fresh" else { status = 401; data = Data(); break }
            let rpc = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let params = rpc["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            Self.lock.lock(); Self.toolCalls.append((name, args)); Self.lock.unlock()
            let (reply, isError) = Self.tool(name, args)
            let text = reply as? String
                ?? String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
            var result: [String: Any] = ["content": [["type": "text", "text": text]]]
            if isError { result["isError"] = true }
            let message = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": rpc["id"] ?? 1, "result": result])
            contentType = "text/event-stream"
            data = Data("event: message\ndata: ".utf8) + message + Data("\n\n".utf8)
        default: // GraphQL
            if auth == "lin_api_ok" {
                data = try! JSONSerialization.data(withJSONObject: ["data": ["viewer": ["name": "Ada", "email": NSNull()]]])
            } else {
                status = 401
                data = try! JSONSerialization.data(withJSONObject: ["errors": [["message": "Authentication required"]]])
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class LinearOAuthTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FakeOAuthProtocol.reset()
    }

    private func tokens(_ access: String, expiresIn: TimeInterval?) -> LinearOAuthTokens {
        LinearOAuthTokens(accessToken: access, refreshToken: "refresh-1",
                          expiresAt: expiresIn.map { Date.now.addingTimeInterval($0) }, clientID: "client-1")
    }

    private func signedIn(_ access: String = "fresh", expiresIn: TimeInterval? = 3600,
                          save: @escaping @Sendable (LinearOAuthTokens) -> Void = { _ in }) -> LinearClient {
        let session = LinearOAuthSession(tokens: tokens(access, expiresIn: expiresIn),
                                         session: FakeOAuthProtocol.session(), save: save)
        return LinearClient(auth: .oauth(session), session: FakeOAuthProtocol.session())
    }

    // MARK: Auth

    func testAPIKeyGoesBareToGraphQL() async throws {
        let client = LinearClient(apiKey: "lin_api_ok", session: FakeOAuthProtocol.session())
        let name = try await client.viewerName()
        XCTAssertEqual(name, "Ada")
        XCTAssertEqual(FakeOAuthProtocol.paths, ["/graphql"])
        XCTAssertEqual(FakeOAuthProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "lin_api_ok")
    }

    func testSignInGoesToTheMCPServerAsBearer() async throws {
        let name = try await signedIn().viewerName()
        XCTAssertEqual(name, "Ada")
        XCTAssertEqual(FakeOAuthProtocol.paths, ["/mcp"])
        XCTAssertEqual(FakeOAuthProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh")
        XCTAssertEqual(FakeOAuthProtocol.toolCalls.map(\.name), ["whoami"])
    }

    func testExpiredTokenIsRefreshedFirstAndSaved() async throws {
        let saved = Saved()
        _ = try await signedIn("stale", expiresIn: -10, save: { saved.set($0) }).viewerName()
        XCTAssertEqual(FakeOAuthProtocol.paths, ["/token", "/mcp"])
        let form = try XCTUnwrap(FakeOAuthProtocol.tokenForms.first)
        XCTAssertTrue(form.contains("grant_type=refresh_token"))
        XCTAssertTrue(form.contains("refresh_token=refresh-1"))
        XCTAssertTrue(form.contains("client_id=client-1"))
        // The reply had no refresh token: the old one is kept.
        XCTAssertEqual(saved.value?.accessToken, "fresh")
        XCTAssertEqual(saved.value?.refreshToken, "refresh-1")
        XCTAssertEqual(saved.value?.clientID, "client-1")
    }

    func testRejectedTokenIsRefreshedOnceAndRetried() async throws {
        let name = try await signedIn("revoked").viewerName()
        XCTAssertEqual(name, "Ada")
        XCTAssertEqual(FakeOAuthProtocol.paths, ["/mcp", "/token", "/mcp"])
    }

    func testRejectedAPIKeyIsNotRetried() async {
        let client = LinearClient(apiKey: "lin_api_bad", session: FakeOAuthProtocol.session())
        do {
            _ = try await client.viewerName()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(FakeOAuthProtocol.requests.count, 1)
        }
    }

    // MARK: MCP tools → app types

    func testStatesFollowLinearsTypeOrder() async throws {
        let states = try await signedIn().states(teamID: FakeOAuthProtocol.teamID)
        XCTAssertEqual(states.map(\.name), ["Triage", "Backlog", "In Progress", "Done"])
        XCTAssertEqual(states.map(\.position), [0, 1, 2, 3])
    }

    func testIssuesAreMappedAndLimitedToTheTeam() async throws {
        let issues = try await signedIn().issues(teamID: FakeOAuthProtocol.teamID, projectID: "proj-1")
        XCTAssertEqual(issues.map(\.identifier), ["ENG-2"])   // not the sub-team's
        let i = try XCTUnwrap(issues.first)
        XCTAssertEqual(i.id, "uuid-2")
        XCTAssertEqual(i.priority, 2)
        XCTAssertEqual(i.state.id, "s-prog")                    // the status name, resolved to its id
        XCTAssertEqual(i.labels?.nodes.map(\.name), ["Bug"])
        XCTAssertEqual(i.parent?.identifier, "ENG-1")
        XCTAssertEqual(i.dueDate, "2026-12-15")
        XCTAssertNil(i.project)
        // Asked by team key with sub-teams off: a team id would pull in every sub-team's issues.
        let call = try XCTUnwrap(FakeOAuthProtocol.toolCalls.first { $0.name == "list_issues" })
        XCTAssertEqual(call.args["team"] as? String, "ENG")
        XCTAssertEqual(call.args["includeSubTeams"] as? Bool, false)
        XCTAssertEqual(call.args["project"] as? String, "proj-1")
    }

    func testMyProjectsAreActiveOnesWithAKnownTeam() async throws {
        let projects = try await signedIn().myProjects()
        XCTAssertEqual(projects.map(\.id), ["uuid-p1", "uuid-p3"])
        XCTAssertEqual(projects.map { $0.teams.nodes.map(\.key) }, [["ENG"], ["POD"]])
        let call = try XCTUnwrap(FakeOAuthProtocol.toolCalls.first { $0.name == "list_projects" })
        XCTAssertEqual(call.args["member"] as? String, "me")
    }

    func testToolErrorsComeBackAsLinearErrors() async {
        do {
            _ = try await signedIn().issue(idOrIdentifier: "ENG-404")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Could not find referenced Issue.")
        }
    }

    func testReadsPlainJSONAndEventStreamReplies() {
        let json = Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#.utf8)
        XCTAssertNotNil(LinearMCPClient.rpcMessage(json)?["result"])
        let sse = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}\n\n".utf8)
        XCTAssertNotNil(LinearMCPClient.rpcMessage(sse)?["result"])
        XCTAssertNil(LinearMCPClient.rpcMessage(Data("oops".utf8)))
    }

    // MARK: Sign-in plumbing

    func testTokensRoundTripAsJSON() throws {
        let t = LinearOAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  clientID: "c")
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try d.decode(LinearOAuthTokens.self, from: e.encode(t)), t)
    }

    func testLoopbackReceiverReadsTheRedirect() async throws {
        let receiver = try await LoopbackReceiver.start()
        defer { receiver.stop() }
        XCTAssertGreaterThan(receiver.port, 0)
        let url = URL(string: "http://127.0.0.1:\(receiver.port)/callback?code=abc&state=xyz")!
        async let params = receiver.waitForCallback(timeout: .seconds(10))
        let (body, _) = try await URLSession(configuration: .ephemeral).data(from: url)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Signed in to Linear"))
        let got = try await params
        XCTAssertEqual(got["code"], "abc")
        XCTAssertEqual(got["state"], "xyz")
    }

    @MainActor
    func testSigningInConfiguresSyncAndWinsOverAnAPIKey() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-oauth-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let sync = LinearSync(store: AppStore(fileURL: url))
        XCTAssertFalse(sync.isConfigured)
        sync.useOAuthForTesting(tokens("fresh", expiresIn: 3600))
        XCTAssertTrue(sync.isConfigured)
        sync.saveKey("lin_api_ok")
        guard case .oauth? = sync.client?.auth else { return XCTFail("the sign-in should be used") }
        sync.signOut()
        guard case .apiKey("lin_api_ok")? = sync.client?.auth else { return XCTFail("falls back to the key") }
        sync.removeKey()
        XCTAssertFalse(sync.isConfigured)
    }
}

private final class Saved: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: LinearOAuthTokens?
    var value: LinearOAuthTokens? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: LinearOAuthTokens) { lock.lock(); _value = v; lock.unlock() }
}
