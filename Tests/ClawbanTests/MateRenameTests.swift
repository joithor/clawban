import XCTest
@testable import Clawban

/// The mate used to be called the master. Saved data, links and threads from before the rename keep working.
@MainActor
final class MateRenameTests: XCTestCase {
    func testStoreFilesKeepTheMasterKeys() throws {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m-1")
        board.notifyMate = false
        board.mateInstructions = "Be brief"
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as? [String: Any])
        XCTAssertNotNil(json["master"])
        XCTAssertEqual(json["notifyMaster"] as? Bool, false)
        XCTAssertEqual(json["masterInstructions"] as? String, "Be brief")
        XCTAssertNil(json["mate"])

        let decoded = try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board))
        XCTAssertEqual(decoded.mate?.threadID, "m-1")
        XCTAssertEqual(decoded.notifyMate, false)
        XCTAssertEqual(decoded.mateInstructions, "Be brief")

        var card = Card(boardID: board.id, columnID: board.columns[0].id, title: "C")
        card.isHandsOffBinding = true
        let cardJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        XCTAssertEqual(cardJSON["masterHandsOff"] as? Bool, true)
        XCTAssertTrue(try JSONDecoder().decode(Card.self, from: JSONEncoder().encode(card)).isHandsOff)
    }

    func testOldMasterLinksOpenTheMate() throws {
        let id = UUID()
        XCTAssertEqual(DeepLink(url: try XCTUnwrap(URL(string: "clawban://board/\(id.uuidString)/master"))), .mate(id))
        XCTAssertEqual(DeepLink(url: try XCTUnwrap(URL(string: "clawban://board/\(id.uuidString)/mate"))), .mate(id))
        XCTAssertEqual(DeepLink.mate(id).url.absoluteString, "clawban://board/\(id.uuidString)/mate")
    }

    func testOldToolAndArgumentNamesStillWork() {
        let (tell, tellArgs) = ToolRouter.renamedFromMaster("clawban_tell_master", ["message": "hi"])
        XCTAssertEqual(tell, "clawban_tell_mate")
        XCTAssertEqual(tellArgs["message"] as? String, "hi")

        let (set, setArgs) = ToolRouter.renamedFromMaster("clawban_set_master", ["make_me_master": false, "master_thread_id": "t"])
        XCTAssertEqual(set, "clawban_set_mate")
        XCTAssertEqual(setArgs["make_me_mate"] as? Bool, false)
        XCTAssertEqual(setArgs["mate_thread_id"] as? String, "t")
        XCTAssertNil(setArgs["make_me_master"])

        let (_, resolveArgs) = ToolRouter.renamedFromMaster("clawban_inbox_resolve", ["by": "master"])
        XCTAssertEqual(resolveArgs["by"] as? String, "mate")

        let (_, startArgs) = ToolRouter.renamedFromMaster("clawban_create_board", ["start_master": false])
        XCTAssertEqual(startArgs["start_mate"] as? Bool, false)
    }

    func testOldMasterNotesShowAsMateNotes() {
        XCTAssertEqual(ChatNote.classify("[Master] Start PLA-2.", fromAgent: true)?.kind, .mate)
        XCTAssertEqual(ChatNote.classify("[Mate] Start PLA-2.", fromAgent: true)?.kind, .mate)
    }
}
