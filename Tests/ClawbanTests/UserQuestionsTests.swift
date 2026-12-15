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
