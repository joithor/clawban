import XCTest
@testable import Clawban

/// The three ways a T3 thread waits on the user (an approval, a question, a secret): reading them from T3's turn
/// items, the commands that answer them, and where Clawban shows them.
final class PendingRequestTests: XCTestCase {
    // Shapes as T3 records them in `orchestration_v2_projection_turn_items`.
    private let approval: [String: Any] = [
        "type": "approval_request", "requestId": "runtime-request:1", "requestKind": "command",
        "prompt": "rm -rf build\nxcodebuild test", "reason": "Claude Code can't rule out a dangerous removal.",
        "fullAccessOverride": "provider_check",
        "options": [["decision": "decline", "label": "Decline"], ["decision": "accept", "label": "Approve"]],
    ]
    private let secret: [String: Any] = [
        "type": "secret_request", "label": "GRAFANA_TOKEN (read-only)", "title": "GRAFANA_TOKEN (read-only)",
        "reason": "The scan reads the service list.", "placeholder": "glsa_...", "delivery": "file",
        "url": "https://grafana.example.com/org/serviceaccounts", "secretStatus": "pending",
    ]
    private let question: [String: Any] = [
        "type": "user_input_request", "requestId": "req-q",
        "questions": [["id": "q1", "header": "Which env?", "question": "Deploy to which env?", "multiSelect": false,
                       "options": [["label": "dev"], ["label": "prod"]]]],
    ]

    private func request(_ type: String, _ payload: [String: Any], id: String = "item-1") throws -> T3PendingRequest {
        try XCTUnwrap(T3PendingRequest(turnItemType: type, turnItemID: id, threadID: "t-1", payload: payload))
    }

    private func json(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    // MARK: Parsing

    func testApproval() throws {
        let r = try request("approval_request", approval)
        XCTAssertEqual(r.kind, .approval)
        XCTAssertEqual(r.title, "Approve: rm -rf build…")
        guard case .approval(let a) = r.form else { return XCTFail("approval form") }
        XCTAssertEqual(a.requestID, "runtime-request:1")
        XCTAssertEqual(a.question, "Run this command?")
        XCTAssertEqual(a.prompt, "rm -rf build\nxcodebuild test")
        XCTAssertEqual(a.options.map(\.decision), ["accept", "decline"], "Approve first, decline last")
        XCTAssertEqual(a.options.map(\.declines), [false, true])
    }

    func testApprovalWithoutOptionsOffersApproveAndDecline() throws {
        var p = approval
        p["options"] = nil
        guard case .approval(let a) = try request("approval_request", p).form else { return XCTFail() }
        XCTAssertEqual(a.options, T3Approval.defaultOptions)
    }

    func testApprovalWithoutARequestIDIsLeftToT3() throws {
        var p = approval
        p["requestId"] = nil
        let r = try request("approval_request", p)
        XCTAssertEqual(r.form, .inT3)
        XCTAssertFalse(r.canAnswerHere)
    }

    func testQuestion() throws {
        let r = try request("user_input_request", question)
        XCTAssertEqual(r.kind, .question)
        XCTAssertEqual(r.title, "Which env?")
        guard case .question(let q) = r.form else { return XCTFail("question form") }
        XCTAssertEqual(q.requestID, "req-q")
        XCTAssertEqual(q.questions.first?.options.map(\.label), ["dev", "prod"])
    }

    func testSecret() throws {
        let r = try request("secret_request", secret, id: "turn-item:secret-request:abc")
        XCTAssertEqual(r.kind, .secret)
        XCTAssertEqual(r.title, "GRAFANA_TOKEN (read-only)")
        guard case .secret(let s) = r.form else { return XCTFail("secret form") }
        XCTAssertEqual(s.turnItemID, "turn-item:secret-request:abc", "T3 answers a secret by its turn item")
        XCTAssertEqual(s.label, "GRAFANA_TOKEN (read-only)")
        XCTAssertEqual(s.placeholder, "glsa_...")
        XCTAssertEqual(s.url?.host, "grafana.example.com")
    }

    func testSecretPageOnlyOpensWebLinks() {
        XCTAssertNotNil(T3SecretPrompt.pageURL("https://example.com/tokens"))
        XCTAssertNil(T3SecretPrompt.pageURL("javascript:alert(1)"))
        XCTAssertNil(T3SecretPrompt.pageURL("file:///etc/passwd"))
        XCTAssertNil(T3SecretPrompt.pageURL(nil))
    }

    func testLinkRequestsAreLeftToT3() throws {
        let r = try request("link_request", ["type": "link_request", "url": "https://vps.example", "reason": "", "linkStatus": "pending"])
        XCTAssertEqual(r.kind, .link)
        XCTAssertEqual(r.form, .inT3)
        XCTAssertNil(T3PendingRequest(turnItemType: "assistant_message", turnItemID: "x", threadID: "t", payload: [:]))
    }

    func testOnlyOpenRequestsCount() {
        let rows = [
            T3WaitingRequests.Row(turnItemID: "a", type: "approval_request", status: "waiting", payload: json(approval)),
            T3WaitingRequests.Row(turnItemID: "b", type: "approval_request", status: "completed", payload: json(approval)),
            T3WaitingRequests.Row(turnItemID: "c", type: "secret_request", status: "waiting",
                                  payload: json(secret.merging(["secretStatus": "saved"]) { $1 })),
            T3WaitingRequests.Row(turnItemID: "d", type: "secret_request", status: "waiting", payload: json(secret)),
            T3WaitingRequests.Row(turnItemID: "e", type: "user_input_request", status: "waiting", payload: "not json"),
        ]
        let open = T3WaitingRequests.parse(rows, threadID: "t-1")
        XCTAssertEqual(open.map(\.id), ["a", "d"])
        let w = T3WaitingRequests.summary(of: open)
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.kind, .secret, "The newest one names the card's state")
        XCTAssertEqual(w.title, "GRAFANA_TOKEN (read-only)")
    }

    // MARK: Commands

    func testDecisionCommand() {
        let c = T3Server.decisionCommand(threadID: "t-1", requestID: "r-1", decision: "decline", feedback: "  use make  ", commandID: "c")
        XCTAssertEqual(c["type"] as? String, "runtime-request.respond")
        XCTAssertEqual(c["requestId"] as? String, "r-1")
        XCTAssertEqual(c["decision"] as? String, "decline")
        XCTAssertEqual(c["feedback"] as? String, "use make")
        XCTAssertNil(c["answers"])
        XCTAssertNil(T3Server.decisionCommand(threadID: "t", requestID: "r", decision: "accept", feedback: " ")["feedback"])
    }

    func testSecretAnswer() throws {
        let save = T3Server.secretAnswerPayload(threadID: "t-1", turnItemID: "item", secret: "s3cr3t")
        XCTAssertEqual(save["threadId"] as? String, "t-1")
        XCTAssertEqual(save["turnItemId"] as? String, "item")
        XCTAssertEqual(save["answer"] as? [String: String], ["type": "save", "secret": "s3cr3t"])
        let decline = T3Server.secretAnswerPayload(threadID: "t-1", turnItemID: "item", secret: nil)
        XCTAssertEqual(decline["answer"] as? [String: String], ["type": "decline"])

        let frame = try T3Server.rpcFrame(tag: "secrets.answerRequest", payload: decline, requestID: "1")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        XCTAssertEqual(obj["tag"] as? String, "secrets.answerRequest")
        XCTAssertEqual(obj["_tag"] as? String, "Request")
    }

    func testErrorsNeverEchoTheSecret() {
        XCTAssertEqual(T3Server.redact("bad token s3cr3t here", secret: "s3cr3t"), "bad token ••• here")
        XCTAssertEqual(T3Server.redact("This secret request was already answered.", secret: "s3cr3t"),
                       "This secret request was already answered.")
        XCTAssertEqual(T3Server.redact("x", secret: nil), "x")
    }

    // MARK: Answering

    private final class Sent: @unchecked Sendable {
        var calls: [String] = []
    }

    private func responder(_ sent: Sent, fail: Bool = false) -> T3RequestResponder {
        T3RequestResponder(
            decide: { t, r, d, f in sent.calls.append("decide \(t) \(r) \(d) \(f ?? "-")"); if fail { throw T3Error(message: "no") } },
            answer: { t, r, a in sent.calls.append("answer \(t) \(r) \(a.keys.sorted())") },
            secret: { t, i, s in sent.calls.append("secret \(t) \(i) \(s == nil ? "decline" : "len \(s!.count)")") })
    }

    func testSendRoutesEachAnswerToItsCall() async throws {
        let sent = Sent()
        let r = responder(sent)
        let a = try request("approval_request", approval)
        guard case .approval(let ap) = a.form else { return XCTFail() }
        try await r.send(.decision(ap.options[0], feedback: "ignored on approve"), to: a, threadID: "t-1")
        try await r.send(.decision(ap.options[1], feedback: "too broad"), to: a, threadID: "t-1")
        try await r.send(.answers(["q1": "dev"]), to: try request("user_input_request", question), threadID: "t-1")
        let s = try request("secret_request", secret, id: "item-s")
        try await r.send(.secret("  tok\n"), to: s, threadID: "t-1")
        try await r.send(.secret(nil), to: s, threadID: "t-1")
        XCTAssertEqual(sent.calls, [
            "decide t-1 runtime-request:1 accept -",
            "decide t-1 runtime-request:1 decline too broad",
            "answer t-1 req-q [\"q1\"]",
            "secret t-1 item-s len 3",
            "secret t-1 item-s decline",
        ])
    }

    func testEmptySecretAndMismatchedAnswersAreRefused() async throws {
        let sent = Sent()
        let r = responder(sent)
        let s = try request("secret_request", secret)
        do { try await r.send(.secret("   "), to: s, threadID: "t"); XCTFail("empty secret sent") } catch {}
        do { try await r.send(.answers([:]), to: s, threadID: "t"); XCTFail("answers sent to a secret") } catch {}
        XCTAssertEqual(sent.calls, [])
    }

    @MainActor
    func testAnsweredRequestLeavesTheListEvenWhileT3StillListsIt() async throws {
        let sent = Sent()
        let a = try request("approval_request", approval, id: "a")
        let q = try request("user_input_request", question, id: "q")
        let listed = Box([a, q])
        let model = ThreadRequests(threadID: "t-1")
        model.load = { _ in listed.value }
        model.responder = responder(sent)
        await model.refresh()
        XCTAssertEqual(model.requests.map(\.id), ["a", "q"])

        guard case .approval(let ap) = a.form else { return XCTFail() }
        try await model.respond(a, .decision(ap.options[0], feedback: nil))
        XCTAssertEqual(model.requests.map(\.id), ["q"])
        await model.refresh()
        XCTAssertEqual(model.requests.map(\.id), ["q"], "T3 hasn't caught up yet: don't show the form again")

        listed.value = [q]
        await model.refresh()
        listed.value = [a, q]   // a new request that happens to reuse the id shows again once T3 had dropped it
        await model.refresh()
        XCTAssertEqual(model.requests.map(\.id), ["a", "q"])
    }

    @MainActor
    func testFailedAnswerKeepsTheRequest() async throws {
        let a = try request("approval_request", approval, id: "a")
        let model = ThreadRequests(threadID: "t-1")
        model.load = { _ in [a] }
        model.responder = responder(Sent(), fail: true)
        await model.refresh()
        guard case .approval(let ap) = a.form else { return XCTFail() }
        do { try await model.respond(a, .decision(ap.options[0], feedback: nil)); XCTFail("should throw") } catch {}
        XCTAssertEqual(model.requests.map(\.id), ["a"])
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
    }

    // MARK: Mate chat

    private func row(_ type: String, _ payload: [String: Any], status: String = "waiting", id: String = "i") -> T3TurnItemRow {
        T3TurnItemRow(turn_item_id: id, ordinal: 1, type: type, status: status, updated_at: "x", payload_json: json(payload))
    }

    func testMateChatDocksApprovalsAndSecrets() throws {
        let approvalItem = try XCTUnwrap(MateTranscript.item(from: row("approval_request", approval, id: "a")))
        XCTAssertEqual(MateTranscript.pendingRequest([approvalItem])?.kind, .approval)
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "running", items: [approvalItem]), .waitingForInput)

        let secretItem = try XCTUnwrap(MateTranscript.item(from: row("secret_request", secret, id: "s")))
        guard case .request(let text, let pending?) = secretItem.kind else { return XCTFail("request") }
        XCTAssertEqual(text, "Asked for GRAFANA_TOKEN (read-only)")
        XCTAssertEqual(pending.kind, .secret)
        XCTAssertEqual(MateTranscript.pendingRequest([approvalItem, secretItem])?.id, "s", "The newest waiting one")

        let saved = try XCTUnwrap(MateTranscript.item(from: row(
            "secret_request", secret.merging(["secretStatus": "saved"]) { $1 }, status: "completed")))
        guard case .request(let savedText, _) = saved.kind else { return XCTFail("request") }
        XCTAssertEqual(savedText, "Asked for GRAFANA_TOKEN (read-only) (saved)")
        XCTAssertNil(MateTranscript.pendingRequest([saved]))
    }

    // MARK: Notifications and the inbox

    func testNotificationSaysWhatTheAgentWaitsOn() {
        XCTAssertEqual(MateNotifications.inputTitle(.approval), "Agent needs your approval")
        XCTAssertEqual(MateNotifications.inputTitle(.question), "Agent has a question")
        XCTAssertEqual(MateNotifications.inputTitle(.secret), "Agent needs a secret")
        XCTAssertEqual(MateNotifications.inputTitle(nil), "Agent needs your input")
        var agent = CardAgent(threadID: "t", status: .running)
        agent.waitingRequest = "GRAFANA_TOKEN (read-only)"
        agent.waitingKind = .secret
        let n = MateNotifications.userNotifications(for: [.needsInput(lastMessage: nil)], agent: agent)
        XCTAssertEqual(n.map(\.title), ["Agent needs a secret"])
        XCTAssertEqual(n.first?.detail, "GRAFANA_TOKEN (read-only)")
    }

    func testInboxListsWaitingAgents() {
        let board = UUID(), col = UUID()
        func card(_ title: String, _ agent: CardAgent?) -> Card {
            Card(boardID: board, columnID: col, title: title, sortOrder: 0, agent: agent)
        }
        var waiting = CardAgent(threadID: "t-1", status: .running)
        waiting.waitingRequest = "Approve: rm -rf build"
        waiting.waitingKind = .approval
        var settled = waiting
        settled.settled = true
        let list = WaitingAgent.on([card("Fix export", waiting), card("Idle", CardAgent(threadID: "t-2", status: .completed)),
                                    card("Filed away", settled), card("No agent", nil)])
        XCTAssertEqual(list.map(\.cardTitle), ["Fix export"])
        XCTAssertEqual(list.first?.kind, .approval)
        XCTAssertEqual(InboxTray.barText([], waiting: 1), "1 agent waiting")
        XCTAssertEqual(InboxTray.barText([], waiting: 0), nil)
        XCTAssertTrue(InboxTray.isVisible(hasMinion: false, itemCount: 0, waitingCount: 2))
        XCTAssertFalse(InboxTray.isVisible(hasMinion: false, itemCount: 0, waitingCount: 0))
    }

    func testOlderStoreFilesDecodeWithoutAKind() throws {
        let data = Data(#"{"threadID":"t","status":"running","pendingRequestCount":0,"waitingRequest":"Which?","pullRequests":[],"startedAt":0}"#.utf8)
        let a = try JSONDecoder().decode(CardAgent.self, from: data)
        XCTAssertEqual(a.waitingRequest, "Which?")
        XCTAssertNil(a.waitingKind)
    }
}
