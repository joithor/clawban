import XCTest
@testable import Clawban

/// Vitalize canvases linked to a board: parsing links, the store, the MCP tools and the prompts that carry them.
@MainActor
final class BoardCanvasLinkTests: XCTestCase {
    private func makeStore() -> (AppStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-canvas-\(UUID()).json")
        return (AppStore(fileURL: url), url)
    }

    func testParseID() {
        XCTAssertEqual(LinkedCanvas.parseID("https://studio.vitalize.build/c/abc123"), "abc123")
        XCTAssertEqual(LinkedCanvas.parseID("  https://studio.vitalize.build/c/abc-123_X?v=2#top "), "abc-123_X")
        XCTAssertEqual(LinkedCanvas.parseID("studio.vitalize.build/c/abc123/"), "abc123")
        XCTAssertEqual(LinkedCanvas.parseID("abc123"), "abc123")
        XCTAssertNil(LinkedCanvas.parseID(""))
        XCTAssertNil(LinkedCanvas.parseID("https://studio.vitalize.build/workflows/abc"))
        XCTAssertNil(LinkedCanvas.parseID("not a canvas"))
        XCTAssertEqual(LinkedCanvas(id: "abc123", title: "T").url.absoluteString, "https://studio.vitalize.build/c/abc123")
    }

    func testStoreLinksOnceAndUnlinks() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let b = store.addBoard(Board(name: "B", columns: Board.personalColumns()))
        XCTAssertTrue(try XCTUnwrap(store.board(b.id)).linkedCanvases.isEmpty)
        store.linkCanvas(id: "c1", title: nil, to: b.id)
        store.linkCanvas(id: "c1", title: "Tracker", to: b.id)
        store.linkCanvas(id: "c2", title: "Other", to: b.id)
        XCTAssertEqual(store.board(b.id)?.linkedCanvases.map(\.id), ["c1", "c2"])
        XCTAssertEqual(store.board(b.id)?.linkedCanvases.first?.title, "Tracker")
        store.unlinkCanvas(id: "c1", from: b.id)
        store.unlinkCanvas(id: "c2", from: b.id)
        XCTAssertNil(store.board(b.id)?.canvases, "an empty list is stored as nil")
    }

    func testOldStoresWithoutCanvasesDecode() throws {
        let board = Board(name: "B", columns: Board.personalColumns())
        let data = try JSONEncoder().encode(board)
        let decoded = try JSONDecoder().decode(Board.self, from: data)
        XCTAssertNil(decoded.canvases)
    }

    func testMCPLinkGetAndUnlink() async throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let b = store.addBoard(Board(name: "Triage", columns: Board.personalColumns()))
        let r = ToolRouter(store: store, linear: nil, agents: nil)

        let empty = await r.call(name: "clawban_get_canvases", arguments: ["board": "Triage"])
        XCTAssertFalse(empty.isError, empty.text)
        XCTAssertEqual((empty.data as? [String: Any])?["canvases"] as? [[String: Any]] != nil, true)

        let linked = await r.call(name: "clawban_link_canvas",
                                  arguments: ["board": "Triage", "canvas": "https://studio.vitalize.build/c/zz9", "title": "Backlog"])
        XCTAssertFalse(linked.isError, linked.text)
        XCTAssertEqual(store.board(b.id)?.linkedCanvases.first?.title, "Backlog")
        let canvases = try XCTUnwrap((linked.data as? [String: Any])?["canvases"] as? [[String: Any]])
        XCTAssertEqual(canvases.first?["link"] as? String, "https://studio.vitalize.build/c/zz9")

        let info = await r.call(name: "clawban_get_board", arguments: ["board": "Triage"])
        XCTAssertEqual((info.data as? [String: Any])?["canvases"] as? [[String: Any]] != nil, true)

        let bad = await r.call(name: "clawban_link_canvas", arguments: ["board": "Triage", "canvas": "no good"])
        XCTAssertTrue(bad.isError)

        let gone = await r.call(name: "clawban_unlink_canvas", arguments: ["board": "Triage", "canvas": "zz9"])
        XCTAssertFalse(gone.isError, gone.text)
        XCTAssertTrue(try XCTUnwrap(store.board(b.id)).linkedCanvases.isEmpty)
        let again = await r.call(name: "clawban_unlink_canvas", arguments: ["board": "Triage", "canvas": "zz9"])
        XCTAssertTrue(again.isError)
    }

    func testCallerDefaultsToItsOwnBoard() async throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let b = store.addBoard(Board(name: "Mine", columns: Board.personalColumns()))
        _ = store.addBoard(Board(name: "Other", columns: Board.personalColumns()))
        var card = try XCTUnwrap(store.addCard(title: "C", boardID: b.id, columnID: b.columns[0].id))
        card.agent = CardAgent(threadID: "thread-1")
        store.updateCard(card)
        let r = ToolRouter(store: store, linear: nil, agents: nil)

        let ok = await r.call(name: "clawban_link_canvas", arguments: ["canvas": "abc"], context: ToolContext(t3ThreadID: "thread-1"))
        XCTAssertFalse(ok.isError, ok.text)
        XCTAssertEqual(store.board(b.id)?.linkedCanvases.map(\.id), ["abc"])
        let none = await r.call(name: "clawban_get_canvases", arguments: [:])
        XCTAssertTrue(none.isError, "no board and no known caller")
    }

    func testPromptsMentionLinkedCanvases() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let b = store.addBoard(Board(name: "B", columns: Board.personalColumns()))
        let plain = try XCTUnwrap(store.board(b.id))
        XCTAssertEqual(BoardCanvasPrompt.section(plain), "")
        store.linkCanvas(id: "c9", title: "Tracker", to: b.id)
        let board = try XCTUnwrap(store.board(b.id))
        let card = try XCTUnwrap(store.addCard(title: "Do it", boardID: b.id, columnID: b.columns[0].id))

        let agentPrompt = AgentMonitor.prompt(for: card, board: board, extra: "")
        XCTAssertTrue(agentPrompt.contains("https://studio.vitalize.build/c/c9"))
        XCTAssertTrue(agentPrompt.contains("canvas__get"))
        XCTAssertTrue(MateSession.prompt(for: board).contains("https://studio.vitalize.build/c/c9"))
        XCTAssertFalse(AgentMonitor.prompt(for: card, board: plain, extra: "").contains("studio.vitalize.build"))
    }
}
