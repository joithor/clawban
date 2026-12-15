import XCTest
@testable import Clawban

/// Canvas descriptions and favorites, and how a board's canvases are ordered.
@MainActor
final class CanvasOrganizeTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-canvas-org-\(UUID())/store.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func setup() -> (ToolRouter, AppStore, Board) {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "Plans", columns: Board.personalColumns()))
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.opener = { _ in true }
        r.grafana = { GrafanaClient() }
        return (r, store, board)
    }

    private func canvas(_ id: String, _ seconds: TimeInterval, favorite: Bool? = nil) -> MateCanvas {
        MateCanvas(id: id, title: id, updatedAt: Date(timeIntervalSince1970: seconds), favorite: favorite)
    }

    // MARK: Ordering

    func testOrderingPutsFavoritesFirstThenNewest() {
        let list = [canvas("old", 100), canvas("fav-old", 50, favorite: true), canvas("new", 300),
                    canvas("fav-new", 200, favorite: true), canvas("not-fav", 250, favorite: false)]
        XCTAssertEqual(MateCanvas.ordered(list).map(\.id), ["fav-new", "fav-old", "new", "not-fav", "old"])
        XCTAssertEqual(MateCanvas.preferred(in: list)?.id, "fav-new", "The newest favorite is shown by default")
        XCTAssertEqual(MateCanvas.preferred(in: [canvas("a", 1), canvas("b", 2)])?.id, "b", "No favorite: the newest")
        XCTAssertNil(MateCanvas.preferred(in: []))
    }

    // MARK: Storage

    func testOldCanvasJSONStillDecodes() throws {
        let old = #"{"id":"abc","title":"Status","version":3,"updatedAt":700000000}"#
        let c = try JSONDecoder().decode(MateCanvas.self, from: Data(old.utf8))
        XCTAssertEqual(c.id, "abc")
        XCTAssertEqual(c.version, 3)
        XCTAssertNil(c.summary)
        XCTAssertNil(c.favorite)
        XCTAssertFalse(c.isFavorite)
    }

    func testDescriptionIsStoredUnderItsToolName() throws {
        var c = canvas("abc", 1, favorite: true)
        c.summary = "Plan and status"
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        XCTAssertEqual(json["description"] as? String, "Plan and status")
        XCTAssertEqual(json["favorite"] as? Bool, true)
        let back = try JSONDecoder().decode(MateCanvas.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back, c)
    }

    func testStoreKeepsDescriptionAndFavoriteWhenOmittedAndSurvivesReload() throws {
        let (_, store, board) = setup()
        let c = try store.publishCanvas(boardID: board.id, id: nil, title: "Status", html: "x", queries: nil,
                                        summary: "  Plan\nand status  ", favorite: true)
        XCTAssertEqual(c.summary, "Plan and status", "One line, trimmed")
        XCTAssertTrue(c.isFavorite)
        let again = try store.publishCanvas(boardID: board.id, id: c.id, title: nil, html: "y", queries: nil)
        XCTAssertEqual(again.summary, "Plan and status")
        XCTAssertTrue(again.isFavorite)
        let cleared = try store.publishCanvas(boardID: board.id, id: c.id, title: nil, html: "z", queries: nil,
                                              summary: "", favorite: false)
        XCTAssertNil(cleared.summary)
        XCTAssertNil(cleared.favorite)
        store.setCanvasFavorite(true, id: c.id, boardID: board.id)
        let fav = try XCTUnwrap(store.board(board.id)?.boardCanvases.first)
        XCTAssertTrue(fav.isFavorite)
        XCTAssertEqual(fav.version, cleared.version, "Favoriting isn't an update")
        store.saveNow()
        XCTAssertEqual(AppStore(fileURL: fileURL).board(board.id)?.boardCanvases.first?.isFavorite, true)
    }

    // MARK: Tools

    func testPublishToolTakesDescriptionAndFavoriteAndKeepsThem() async throws {
        let (r, store, board) = setup()
        let out = await r.call(name: "clawban_canvas_publish", arguments: [
            "board": board.name, "html": "<h1>Hi</h1>", "title": "Status",
            "description": "Plan and status of the move", "favorite": true])
        XCTAssertFalse(out.isError, out.text)
        let data = try XCTUnwrap(out.data as? [String: Any])
        let id = try XCTUnwrap(data["id"] as? String)
        XCTAssertEqual(data["description"] as? String, "Plan and status of the move")
        XCTAssertEqual(data["favorite"] as? Bool, true)
        XCTAssertFalse(out.text.contains("no description"))

        let again = await r.call(name: "clawban_canvas_publish", arguments: ["board": board.name, "id": id, "html": "<h1>Two</h1>"])
        XCTAssertFalse(again.isError, again.text)
        let stored = try XCTUnwrap(store.board(board.id)?.boardCanvases.first)
        XCTAssertEqual(stored.summary, "Plan and status of the move")
        XCTAssertTrue(stored.isFavorite)
        XCTAssertEqual(stored.version, 2)

        let bare = await r.call(name: "clawban_canvas_publish", arguments: ["board": board.name, "html": "x", "title": "Other"])
        XCTAssertTrue(bare.text.contains("no description"), "A canvas without one is nudged to add it")

        let list = await r.call(name: "clawban_canvas_list", arguments: ["board": board.name])
        XCTAssertTrue(list.text.hasPrefix("★ Status"), "Favorites first: \(list.text)")
        XCTAssertTrue(list.text.contains("Plan and status of the move"))
        let rows = try XCTUnwrap((list.data as? [String: Any])?["canvases"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Status", "Other"])
        XCTAssertEqual(rows.first?["favorite"] as? Bool, true)

        let got = await r.call(name: "clawban_canvas_get", arguments: ["board": board.name, "id": id])
        XCTAssertEqual((got.data as? [String: Any])?["description"] as? String, "Plan and status of the move")
        XCTAssertTrue(got.text.contains("Plan and status of the move"))
    }

    func testSketchToolTakesDescriptionAndFavorite() async throws {
        let (r, store, board) = setup()
        let blocks: [[String: Any]] = [["type": "note", "text": "Hello"]]
        let out = await r.call(name: "clawban_sketch", arguments: [
            "board": board.name, "title": "Plan", "blocks": blocks, "description": "The whole plan", "favorite": "true"])
        XCTAssertFalse(out.isError, out.text)
        let id = try XCTUnwrap((out.data as? [String: Any])?["id"] as? String)
        var stored = try XCTUnwrap(store.board(board.id)?.boardCanvases.first)
        XCTAssertEqual(stored.summary, "The whole plan")
        XCTAssertTrue(stored.isFavorite)

        let redraw = await r.call(name: "clawban_sketch", arguments: ["board": board.name, "id": id, "blocks": blocks])
        XCTAssertFalse(redraw.isError, redraw.text)
        stored = try XCTUnwrap(store.board(board.id)?.boardCanvases.first)
        XCTAssertEqual(stored.summary, "The whole plan", "Omitted on a redraw: kept")
        XCTAssertTrue(stored.isFavorite)
        XCTAssertEqual(stored.version, 2)
    }

    func testToolSchemasListTheNewArguments() throws {
        for name in ["clawban_canvas_publish", "clawban_sketch"] {
            let tool = try XCTUnwrap(ToolRouter.tools.first { $0["name"] as? String == name })
            let props = try XCTUnwrap((tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any], name)
            XCTAssertNotNil(props["description"], name)
            XCTAssertEqual((props["favorite"] as? [String: Any])?["type"] as? String, "boolean", name)
        }
        XCTAssertTrue(MateSession.prompt(for: Board(name: "B", columns: [])).contains("favorite: true"))
    }

    // MARK: Mate updates

    func testVersion10TellsEveryRoleAboutDescriptionsAndFavorites() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        for role: MateSession.Role in [.mate, .mateWithMinion, .minion] {
            let v10 = MateUpdates.pending(since: 9, board: board, role: role).filter { $0.version == 10 }.map(\.text)
            XCTAssertEqual(v10, [MateUpdates.themedCanvases, MateUpdates.canvasOrganizing], "\(role)")
            let msg = MateUpdates.message(since: 9, board: board, role: role) ?? ""
            XCTAssertTrue(msg.contains("description") && msg.contains("favorite"), "\(role)")
        }
        XCTAssertGreaterThanOrEqual(MateUpdates.currentVersion, 10)
    }
}
