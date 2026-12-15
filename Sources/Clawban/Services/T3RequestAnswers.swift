import Foundation
import Observation

/// The user's answer to a request a thread waits on.
enum T3RequestResponse {
    /// An approval option, with optional feedback for the agent when it declines.
    case decision(T3Approval.Option, feedback: String?)
    /// Question id to the answer (a list for a multi-select question).
    case answers([String: Any])
    /// The secret to save, or nil to decline. Held only until it's sent.
    case secret(String?)
}

/// Sends the user's answer to a request a T3 thread waits on. Replaced in tests and `-demo` runs.
struct T3RequestResponder {
    var decide: (_ threadID: String, _ requestID: String, _ decision: String, _ feedback: String?) async throws -> Void
    var answer: (_ threadID: String, _ requestID: String, _ answers: [String: Any]) async throws -> Void
    /// `secret` nil declines. Implementations must never log or keep the value.
    var secret: (_ threadID: String, _ turnItemID: String, _ secret: String?) async throws -> Void

    /// T3 itself, connecting Clawban to T3 first if it isn't (as Settings → T3 Code does).
    static let live = T3RequestResponder(
        decide: { thread, request, decision, feedback in
            try await connectIfNeeded()
            try await T3Server.decide(threadID: thread, requestID: request, decision: decision, feedback: feedback)
        },
        answer: { thread, request, answers in
            try await connectIfNeeded()
            try await T3Server.answer(threadID: thread, requestID: request, answers: answers)
        },
        secret: { thread, item, secret in
            try await connectIfNeeded()
            try await T3Server.answerSecret(threadID: thread, turnItemID: item, secret: secret)
        })

    /// `-demo`: nothing leaves the app.
    static let demo = T3RequestResponder(decide: { _, _, _, _ in }, answer: { _, _, _ in }, secret: { _, _, _ in })

    static var current: T3RequestResponder { ClawbanApp.isDemo ? .demo : .live }

    /// Checks the answer fits the request and sends it. A secret loses surrounding whitespace (a pasted newline);
    /// an empty one is refused rather than sent.
    func send(_ response: T3RequestResponse, to request: T3PendingRequest, threadID: String) async throws {
        switch (request.form, response) {
        case (.approval(let a), .decision(let option, let feedback)):
            try await decide(threadID, a.requestID, option.decision, option.declines ? feedback : nil)
        case (.question(let q), .answers(let answers)):
            try await answer(threadID, q.requestID, answers)
        case (.secret(let s), .secret(let secret)):
            let value = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value, value.isEmpty { throw T3Error(message: "Enter the secret first.") }
            try await self.secret(threadID, s.turnItemID, value)
        default:
            throw T3Error(message: "This request can only be answered in T3.")
        }
    }

    private static func connectIfNeeded() async throws {
        if !T3Server.hasToken { try await T3Server.connect() }
    }
}

/// The requests one thread waits on, kept fresh while a view shows them, and the user's answers to them.
@MainActor @Observable
final class ThreadRequests {
    let threadID: String
    private(set) var requests: [T3PendingRequest] = []
    private(set) var loaded = false
    /// Requests answered here that T3 may still list for a moment; hidden so the form doesn't flash back.
    @ObservationIgnored private var answered: Set<String> = []

    @ObservationIgnored var load: @Sendable (String) -> [T3PendingRequest]? = { T3WaitingRequests.requests(threadID: $0) }
    @ObservationIgnored var responder = T3RequestResponder.current

    init(threadID: String) { self.threadID = threadID }

    /// The threads' models, so the card popover and the inbox share one per thread.
    private static var cache: [String: ThreadRequests] = [:]

    static func forThread(_ threadID: String) -> ThreadRequests {
        if let m = cache[threadID] { return m }
        let m = ThreadRequests(threadID: threadID)
        if ClawbanApp.isDemo { m.load = { DemoRequests.requests(threadID: $0) } }
        cache[threadID] = m
        return m
    }

    var answerable: [T3PendingRequest] { requests.filter(\.canAnswerHere) }

    func refresh() async {
        let load = load, thread = threadID
        guard let fresh = await Task.detached(operation: { load(thread) }).value else { loaded = true; return }
        answered.formIntersection(fresh.map(\.id))
        let shown = fresh.filter { !answered.contains($0.id) }
        if shown != requests { requests = shown }
        loaded = true
    }

    /// Sends the user's answer; once T3 takes it the request leaves the list.
    func respond(_ request: T3PendingRequest, _ response: T3RequestResponse) async throws {
        try await responder.send(response, to: request, threadID: threadID)
        done(request)
    }

    private func done(_ request: T3PendingRequest) {
        answered.insert(request.id)
        requests.removeAll { $0.id == request.id }
        if ClawbanApp.isDemo { DemoRequests.answered.insert(request.id) }
    }
}

/// Staged requests for `-demo` runs, one of each kind, on the demo cards that wait for input.
enum DemoRequests {
    static var answered: Set<String> = []

    static func requests(threadID: String) -> [T3PendingRequest]? {
        all(threadID: threadID).filter { !answered.contains($0.id) }
    }

    static func all(threadID: String) -> [T3PendingRequest] {
        let payloads: [(String, [String: Any])] = [
            ("approval_request", ["requestId": "demo-approval", "requestKind": "command",
                                  "prompt": "rm -rf build/TestDD && xcodebuild test -scheme Trailhead",
                                  "reason": "Claude Code can't be sure it read this command the way the shell will.",
                                  "options": [["decision": "decline", "label": "Decline"], ["decision": "accept", "label": "Approve"]]]),
            ("user_input_request", ["requestId": "demo-question",
                                    "questions": [["id": "q1", "header": "Delete confirmation",
                                                   "question": "Should deleting a trip ask first, or offer Undo?",
                                                   "multiSelect": false,
                                                   "options": [["label": "Ask first", "description": "A confirmation dialog"],
                                                               ["label": "Offer Undo", "description": "A toast with Undo for 10 s"]]]]]),
            ("secret_request", ["label": "MAPBOX_TOKEN (read-only)", "reason": "The elevation chart reads Mapbox's terrain API.",
                                "placeholder": "pk.…", "url": "https://account.mapbox.com/access-tokens/", "secretStatus": "pending"]),
        ]
        return payloads.enumerated().compactMap { i, p in
            T3PendingRequest(turnItemType: p.0, turnItemID: "demo-\(threadID)-\(i)", threadID: threadID, payload: p.1)
        }
    }
}
