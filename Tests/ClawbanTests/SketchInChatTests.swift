import XCTest
@testable import Clawban

@MainActor
final class SketchInChatTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-sketchchat-\(UUID())/store.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func tool(_ id: String, _ summary: String, _ output: String) -> TranscriptItem {
        TranscriptItem(id: id, ordinal: 0, status: .completed, streaming: false, updatedAt: "",
                       kind: .tool(TranscriptTool(kind: .mcp, summary: summary, output: output)))
    }

    func testSketchesShowInlineLikeCanvases() {
        let items = [
            tool("a", "Called clawban_sketch", "Published canvas \"Plan\". Canvas id: sk-1\n\nThe sketch is shown"),
            tool("b", "Called clawban_canvas_publish", "Canvas id: cv-1"),
            tool("c", "Called clawban_sketch", "Canvas id: sk-1"),
            tool("d", "Called clawban_board_status", "Canvas id: nope"),
        ]
        XCTAssertEqual(MateTranscript.inlineCanvases(items), ["b": "cv-1", "c": "sk-1"],
                       "Latest call per canvas only; other tools never show a canvas")
    }

    func testSketchResultTellsTheMateToKeepItsReplyShort() async throws {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "Plans", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "m-1"), for: board.id)
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.opener = { _ in true }
        let out = await r.call(name: "clawban_sketch",
                               arguments: ["title": "Order", "blocks": [["type": "steps", "items": [["label": "Foundation"]]]]],
                               context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertFalse(out.isError, out.text)
        let id = try XCTUnwrap((out.data as? [String: Any])?["id"] as? String)
        XCTAssertTrue(out.text.contains("Canvas id: \(id)"))
        XCTAssertTrue(out.text.hasSuffix(SketchGuide.afterDrawing))
    }

    func testChatBudgetIsInMatePromptsAndSentAsV9() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        XCTAssertTrue(MateSession.prompt(for: board, role: .mate).contains(MateSession.chatBudget))
        XCTAssertFalse(MateSession.prompt(for: board, role: .minion).contains(MateSession.chatBudget))
        XCTAssertTrue(MateUpdates.message(since: 8, board: board, role: .mate)?.contains(MateSession.chatBudget) == true)
        board.minion = MateLink(threadID: "n")
        XCTAssertTrue(MateUpdates.message(since: 8, board: board, role: .mateWithMinion)?.contains(MateSession.chatBudget) == true)
        XCTAssertFalse(MateUpdates.message(since: 8, board: board, role: .minion)?.contains(MateSession.chatBudget) ?? false)
    }
}
