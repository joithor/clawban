import AppKit
import SwiftUI
import XCTest
@testable import Clawban

/// Answering an agent's question from the chat: parsing it, collecting the answer, and the command T3 gets.
final class UserQuestionsTests: XCTestCase {
    private let payload = #"""
        {"type":"user_input_request","requestId":"req-1","questions":[
          {"id":"q1","question":"Which app?","multiSelect":false,
           "options":[{"label":"Replace","description":"Start over"},{"label":"Restyle"}]},
          {"id":"q2","question":"Which data?","multiSelect":true,"options":[{"label":"Bay"},{"label":"UVA"}]}]}
        """#

    private func item(_ payload: String, status: String = "waiting") throws -> TranscriptItem {
        try XCTUnwrap(MateTranscript.item(from: T3TurnItemRow(
            turn_item_id: "i", ordinal: 1, type: "user_input_request", status: status, updated_at: "x", payload_json: payload)))
    }

    func testPendingQuestionsOnlyWhileWaiting() throws {
        let q = try XCTUnwrap(MateTranscript.pendingQuestions([item(payload)]))
        XCTAssertEqual(q.requestID, "req-1")
        XCTAssertEqual(q.questions.map(\.id), ["q1", "q2"])
        XCTAssertEqual(q.questions.map(\.multiSelect), [false, true])
        XCTAssertEqual(q.questions[0].options, [.init(label: "Replace", detail: "Start over"), .init(label: "Restyle")])
        XCTAssertNil(try MateTranscript.pendingQuestions([item(payload, status: "completed")]))
    }

    func testADescriptionThatOnlyRepeatsTheLabelIsDropped() throws {
        let i = try item(#"{"requestId":"r","questions":[{"id":"q","question":"Which?","options":[{"label":"A","description":"A"},{"label":"B","description":" Bee "},{"label":"C","description":""}]}]}"#)
        let q = try XCTUnwrap(MateTranscript.pendingQuestions([i]))
        XCTAssertEqual(q.questions[0].options, [.init(label: "A"), .init(label: "B", detail: "Bee"), .init(label: "C")])
    }

    func testQuestionWithoutARequestIDIsLeftToT3() throws {
        let i = try item(#"{"questions":[{"id":"q","question":"Why?"}]}"#)
        XCTAssertNil(MateTranscript.pendingQuestions([i]))
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "running", items: [i]), .waitingForInput)
    }

    func testAnswers() throws {
        let q = try XCTUnwrap(MateTranscript.pendingQuestions([item(payload)]))
        var a = QuestionAnswers(q.questions)
        a.toggle(option: 0, question: 0)
        a.toggle(option: 1, question: 0)
        XCTAssertEqual(a.entries[0].picked, [1], "single choice keeps one pick")
        a.type("Something else ", question: 0)
        XCTAssertEqual(a.entries[0].picked, [], "a typed answer replaces the pick")
        XCTAssertFalse(a.isComplete)
        a.type("  ", question: 1)
        XCTAssertEqual(a.answeredCount, 1, "blank text is no answer")
        a.toggle(option: 1, question: 1)
        a.toggle(option: 0, question: 1)
        a.type("Both", question: 1)
        XCTAssertTrue(a.isComplete)
        XCTAssertEqual(a.payload["q1"] as? String, "Something else")
        XCTAssertEqual(a.payload["q2"] as? [String], ["Bay", "UVA", "Both"])
        a.toggle(option: 0, question: 0)
        XCTAssertEqual(a.payload["q1"] as? String, "Replace", "picking replaces typed text")
    }

    func testAnswerCommand() throws {
        let c = T3Server.answerCommand(threadID: "th", requestID: "req-1", answers: ["q1": "A", "q2": ["B"]], commandID: "c")
        XCTAssertEqual(Set(c.keys), ["type", "commandId", "threadId", "requestId", "answers"])
        XCTAssertEqual(c["type"] as? String, "runtime-request.respond")
        XCTAssertEqual(c["requestId"] as? String, "req-1")
        XCTAssertNoThrow(try T3Server.dispatchFrame(command: c, requestID: "1"))
    }
}

/// The form shares the mate panel with the transcript and the inbox tray. All of it has to fit, or the last question
/// and Send end up below the window.
@MainActor
final class QuestionFormLayoutTests: XCTestCase {
    func testALongFormAndAnOpenInboxFitInThePanel() throws {
        for height in [420.0, 700, 1000] { try check(height: height) }
    }

    private func check(height: CGFloat) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claw-form-\(UUID())/store.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AppStore(fileURL: file)
        let board = store.addBoard(Board(name: "Plans", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "mate-1"), for: board.id)
        for i in 0..<8 {
            store.addInboxItem(InboxItem(kind: .decision, summary: "Item \(i)", detail: "Detail"), to: board.id)
        }
        store.inboxExpandRequest = board.id

        let options = (0..<4).map { ["label": "Option \($0)", "description": "What it does"] }
        let questions = (0..<3).map { ["id": "q\($0)", "question": "Question \($0)?", "options": options] as [String: Any] }
        let json = try JSONSerialization.data(withJSONObject: ["requestId": "r", "questions": questions])
        let item = try XCTUnwrap(MateTranscript.item(from: T3TurnItemRow(
            turn_item_id: "i", ordinal: 1, type: "user_input_request", status: "waiting", updated_at: "x",
            payload_json: String(decoding: json, as: UTF8.self))))
        let chat = MateChat(threadID: "mate-1", items: [item])
        XCTAssertNotNil(chat.pendingRequest)

        let host = NSHostingView(rootView: MateConversation(board: try XCTUnwrap(store.board(board.id)), chat: chat)
            .environment(store).environment(AgentMonitor(store: store))
            .frame(width: 600, height: height))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        // The heights settle over a few layout passes.
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        // Top to bottom: transcript, inbox, form.
        let frames = scrollViews(in: host).map { $0.convert($0.bounds, to: host) }
            .map { host.isFlipped ? $0 : CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height) }
            .sorted { $0.minY < $1.minY }
        XCTAssertEqual(frames.count, 3, "panel \(height): \(frames)")
        let form = try XCTUnwrap(frames.last)
        XCTAssertGreaterThan(form.height, 100, "panel \(height)")
        XCTAssertLessThanOrEqual(form.maxY, height - 35, "room for Send under the questions, panel \(height)")
        XCTAssertGreaterThanOrEqual(frames[0].minY, 0, "nothing pushed over the top, panel \(height)")
    }

    /// The outermost scroll views.
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { v in (v as? NSScrollView).map { [$0] } ?? scrollViews(in: v) }
    }
}
