import XCTest
@testable import Clawban

@MainActor
final class MateInstructionsTests: XCTestCase {
    private func board(_ instructions: String? = nil) -> Board {
        var b = Board(name: "Eng", columns: Board.personalColumns())
        b.mateInstructions = instructions
        return b
    }

    func testNothingSetMeansNoSection() {
        XCTAssertNil(MateInstructions.text(board: board(), global: nil))
        XCTAssertNil(MateInstructions.text(board: board("  \n "), global: "   "))
        XCTAssertEqual(MateInstructions.section(board(), global: nil), "")
    }

    func testGlobalAndBoardCombine() {
        XCTAssertEqual(MateInstructions.text(board: board(), global: " Be terse. "), "Be terse.")
        XCTAssertEqual(MateInstructions.text(board: board("Check CI."), global: nil), "Check CI.")
        XCTAssertEqual(MateInstructions.text(board: board("Check CI."), global: "Be terse."),
                       "For every board:\nBe terse.\n\nFor this board:\nCheck CI.")
    }

    func testGlobalReadsFromDefaults() {
        let d = UserDefaults(suiteName: "mi-\(UUID().uuidString)")!
        XCTAssertNil(MateInstructions.global(d))
        d.set("  Always check the PR bot  ", forKey: MateInstructions.globalKey)
        XCTAssertEqual(MateInstructions.global(d), "Always check the PR bot")
    }

    func testMatePromptCarriesTheInstructions() {
        let p = MateSession.prompt(for: board("Wait for Rounds."))
        XCTAssertTrue(p.contains("## The user's standing instructions"))
        XCTAssertTrue(p.contains("Wait for Rounds."))
        XCTAssertTrue(p.contains("clawban_board_status"))
    }

    func testMatePromptMakesItAMinionThatAsksWhenUnsure() {
        let p = MateSession.prompt(for: board(""))
        XCTAssertTrue(p.contains("Work like the user's minion"))
        XCTAssertTrue(p.contains("Ask when you're not sure"))
        XCTAssertTrue(p.contains("`clawban_notify_user` with kind `question`"))
        XCTAssertTrue(p.contains("turns green and ready for review"))
        XCTAssertFalse(p.contains("Do not change anything until the user asks"))
    }

    func testOldStoresDecodeWithoutInstructions() throws {
        let b = board("x")
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(b)) as! [String: Any]
        json.removeValue(forKey: "masterInstructions")
        let decoded = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.mateInstructions)
    }
}
