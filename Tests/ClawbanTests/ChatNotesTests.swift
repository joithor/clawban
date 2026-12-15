import XCTest
@testable import Clawban

final class ChatNotesTests: XCTestCase {
    func testMinionNoteDropsPrefixAndHint() throws {
        let text = "[Minion] FYI: Sid answered the **PLA-1591** questions in the agent's thread." + ChatNote.hints[0]
        let note = try XCTUnwrap(ChatNote.classify(text, fromAgent: true))
        XCTAssertEqual(note.kind, .minion)
        XCTAssertEqual(note.body, "FYI: Sid answered the **PLA-1591** questions in the agent's thread.")
        XCTAssertEqual(note.summary, "FYI: Sid answered the PLA-1591 questions in the agent's thread.")
    }

    func testOtherKinds() {
        XCTAssertEqual(ChatNote.classify("[Mate] Start PLA-2." + ChatNote.hints[1], fromAgent: true)?.body, "Start PLA-2.")
        XCTAssertEqual(ChatNote.classify("[Clawban] PLA-1 \"x\": agent finished.", fromAgent: true)?.kind, .clawban)
        XCTAssertEqual(ChatNote.classify("You are the **minion** for the Clawban board", fromAgent: true)?.kind, .instructions)
    }

    func testTheUsersOwnMessagesStayBubbles() {
        XCTAssertNil(ChatNote.classify("[Minion] typed by hand in T3", fromAgent: false), "Typed by the user in T3")
        XCTAssertNil(ChatNote.classify("Can you look at PLA-1839?", fromAgent: true), "Typed in Clawban's composer")
    }
}
