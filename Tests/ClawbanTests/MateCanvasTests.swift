import WebKit
import XCTest
@testable import Clawban

@MainActor
final class MateCanvasTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-canvas-\(UUID())/store.json")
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
        return (r, store, board)
    }

    // MARK: Document wrapper

    func testDocumentPutsThePolicyFirstInHead() {
        for html in ["<h1>Hi</h1>", "<html><body><h1>Hi</h1></body></html>",
                     "<!doctype html><html><head><title>t</title></head><body>x</body></html>",
                     "<HTML><HEAD lang=en><script>evil()</script></HEAD><body>x</body></HTML>"] {
            let doc = CanvasHTML.document(for: html)
            let csp = doc.range(of: "Content-Security-Policy")
            XCTAssertNotNil(csp, html)
            if let script = doc.range(of: "<script>evil()") { XCTAssertTrue(csp!.lowerBound < script.lowerBound, html) }
            XCTAssertTrue(doc.contains("connect-src 'none'"))
            XCTAssertTrue(doc.contains("window.clawban"))
            XCTAssertEqual(doc.components(separatedBy: "id=\"clawban-runtime\"").count, 2, "Once: \(html)")
        }
    }

    // MARK: Store

    func testPublishUpdateGetAndDelete() throws {
        let (_, store, board) = setup()
        let c = try store.publishCanvas(boardID: board.id, id: nil, title: "Status", html: "<h1>One</h1>", queries: nil)
        XCTAssertEqual(c.version, 1)
        XCTAssertEqual(store.canvasHTML(id: c.id), "<h1>One</h1>")
        let again = try store.publishCanvas(boardID: board.id, id: c.id, title: nil, html: "<h1>Two</h1>", queries: nil)
        XCTAssertEqual(again.version, 2)
        XCTAssertEqual(again.title, "Status", "A missing title keeps the old one")
        XCTAssertEqual(store.canvasHTML(id: c.id), "<h1>Two</h1>")
        XCTAssertEqual(store.board(board.id)?.boardCanvases.count, 1)
        // It survives a reload.
        store.saveNow()
        let reopened = AppStore(fileURL: fileURL)
        XCTAssertEqual(reopened.board(board.id)?.boardCanvases.first?.version, 2)
        store.deleteCanvas(id: c.id, from: board.id)
        XCTAssertNil(store.canvasHTML(id: c.id))
        XCTAssertTrue(store.board(board.id)?.boardCanvases.isEmpty == true)
    }

    func testPublishRefusesBadIDsAndHugePages() throws {
        let (_, store, board) = setup()
        XCTAssertThrowsError(try store.publishCanvas(boardID: board.id, id: "../etc", title: nil, html: "x", queries: nil))
        XCTAssertNil(store.canvasHTML(id: "../store"))
        let huge = String(repeating: "a", count: AppStore.canvasHTMLLimit + 1)
        XCTAssertThrowsError(try store.publishCanvas(boardID: board.id, id: nil, title: nil, html: huge, queries: nil))
    }

    // MARK: Tools

    func testPublishToolFromTheMateThread() async throws {
        let (r, store, board) = setup()
        store.setMate(MateLink(threadID: "m-1"), for: board.id)
        r.grafana = { GrafanaClient() }
        let out = await r.call(name: "clawban_canvas_publish", arguments: ["html": "<h1>Hi</h1>", "title": "Status"],
                               context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertFalse(out.isError, out.text)
        let id = try XCTUnwrap((out.data as? [String: Any])?["id"] as? String)
        XCTAssertTrue(out.text.contains("Canvas id: \(id)"), "The chat finds the canvas from this line")
        let got = await r.call(name: "clawban_canvas_get", arguments: [:], context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertTrue(got.text.contains("<h1>Hi</h1>"))
        let list = await r.call(name: "clawban_canvas_list", arguments: [:], context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertTrue(list.text.contains("Status"))
        let del = await r.call(name: "clawban_canvas_delete", arguments: ["id": id], context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertFalse(del.isError)
        let empty = await r.call(name: "clawban_canvas_get", arguments: [:], context: ToolContext(t3ThreadID: "m-1"))
        XCTAssertTrue(empty.isError)
    }

    func testPublishChecksDeclaredQueriesAgainstGrafana() async throws {
        let (r, _, board) = setup()
        var client = GrafanaClient(baseURL: URL(string: "https://g.example.com"), token: "t")
        client.transport = { req in
            if req.url?.path == "/api/datasources" {
                return (Data(#"[{"uid":"p1","name":"mimir","type":"prometheus"},{"uid":"l1","name":"loki","type":"loki"}]"#.utf8), 200)
            }
            return (Data(#"{"results":{"A":{"frames":[]}}}"#.utf8), 200)
        }
        r.grafana = { client }
        let ok = await r.call(name: "clawban_canvas_publish", context: ToolContext(), args: [
            "board": board.name, "html": "x", "data": ["cpu": ["datasource": "mimir", "expr": "up"]]])
        XCTAssertFalse(ok.isError, ok.text)
        XCTAssertTrue(ok.text.contains("returned no rows"), ok.text)
        let denied = await r.call(name: "clawban_canvas_publish", context: ToolContext(), args: [
            "board": board.name, "html": "x", "data": ["logs": ["datasource": "loki", "expr": "{a=\"b\"}"]]])
        XCTAssertTrue(denied.text.contains("may only read Prometheus and ClickHouse"), denied.text)
        let both = await r.call(name: "clawban_canvas_publish", context: ToolContext(), args: [
            "board": board.name, "html": "x", "data": ["q": ["datasource": "mimir", "expr": "up", "sql": "select 1"]]])
        XCTAssertTrue(both.isError)
        let badName = await r.call(name: "clawban_canvas_publish", context: ToolContext(), args: [
            "board": board.name, "html": "x", "data": ["a b": ["datasource": "mimir", "expr": "up"]]])
        XCTAssertTrue(badName.isError)
    }

    func testToolsAreListed() {
        let names = Set(ToolRouter.tools.compactMap { $0["name"] as? String })
        for n in ["clawban_canvas_publish", "clawban_canvas_get", "clawban_canvas_list", "clawban_canvas_delete",
                  "clawban_grafana_datasources", "clawban_grafana_query"] { XCTAssertTrue(names.contains(n), n) }
        XCTAssertTrue(JSONSerialization.isValidJSONObject(["tools": ToolRouter.tools]))
    }

    func testMatePromptTellsItToSpeakThroughTheCanvas() {
        let p = MateSession.prompt(for: Board(name: "B", columns: []))
        XCTAssertTrue(p.contains("Speak through the canvas"))
        XCTAssertTrue(p.contains("clawban_canvas_publish"))
    }

    // MARK: Grafana

    func testGrafanaURLAndRange() {
        XCTAssertEqual(GrafanaClient.normalizedURL("grafana.example.com/")?.absoluteString, "https://grafana.example.com")
        XCTAssertEqual(GrafanaClient.normalizedURL("http://localhost:3000")?.absoluteString, "http://localhost:3000")
        XCTAssertNil(GrafanaClient.normalizedURL("  "))
        XCTAssertNil(GrafanaClient.normalizedURL("ftp://x"))
        XCTAssertEqual(GrafanaClient.rangeSeconds("15m"), 900)
        XCTAssertEqual(GrafanaClient.rangeSeconds("6h"), 21600)
        XCTAssertEqual(GrafanaClient.rangeSeconds("7d"), 604800)
        XCTAssertEqual(GrafanaClient.rangeSeconds("nonsense"), 3600)
    }

    func testGrafanaTimeSeriesShapingMergesSeriesOnTime() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"results":{"A":{"frames":[
         {"schema":{"fields":[{"name":"Time","type":"time"},{"name":"Value","type":"number","labels":{"ns":"api"}}]},"data":{"values":[[1000,2000,3000],[1,2,3]]}},
         {"schema":{"fields":[{"name":"Time","type":"time"},{"name":"Value","type":"number","labels":{"ns":"web"}}]},"data":{"values":[[2000,3000],[10,20]]}}
        ]}}}
        """#.utf8))
        let r = try GrafanaClient.shape(json, legend: nil)
        XCTAssertEqual(r.columns, ["time", "api", "web"])
        XCTAssertEqual(r.rows.count, 3)
        XCTAssertEqual(r.rows[0].compactMap { $0 }, [1000, 1], "web has no point at 1000")
        XCTAssertEqual(r.rows[2].compactMap { $0 }, [3000, 3, 20])
        let named = try GrafanaClient.shape(json, legend: "pods in {{ns}}")
        XCTAssertEqual(named.columns, ["time", "pods in api", "pods in web"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(r.json))
    }

    func testGrafanaTableAndErrors() throws {
        let table = try JSONSerialization.jsonObject(with: Data(#"""
        {"results":{"A":{"frames":[{"schema":{"fields":[{"name":"repo","type":"string"},{"name":"n","type":"number"}]},"data":{"values":[["a","b"],[3,4]]}}]}}}
        """#.utf8))
        let r = try GrafanaClient.shape(table, legend: nil)
        XCTAssertFalse(r.isTimeSeries)
        XCTAssertEqual(r.textRows, [["a", "3"], ["b", "4"]])
        let err = try JSONSerialization.jsonObject(with: Data(#"{"results":{"A":{"error":"parse error"}}}"#.utf8))
        XCTAssertThrowsError(try GrafanaClient.shape(err, legend: nil))
    }

    func testGrafanaSendsTheTokenAndNeverLeaksItInErrors() async throws {
        var seen: URLRequest?
        var client = GrafanaClient(baseURL: URL(string: "https://g.example.com"), token: "sekret-token")
        client.transport = { req in seen = req; return (Data(#"{"message":"nope"}"#.utf8), 403) }
        do { _ = try await client.datasources(); XCTFail("should throw") } catch {
            XCTAssertFalse(error.localizedDescription.contains("sekret-token"))
        }
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "Authorization"), "Bearer sekret-token")
        XCTAssertThrowsError(try { _ = try GrafanaClient().datasourcesRequestForTest() }())
    }

    // MARK: Board data and the web page

    func testBoardSnapshotIsValidJSONWithColumnsAndAgents() throws {
        let (_, store, board) = setup()
        let col = try XCTUnwrap(board.column(for: .todo) ?? board.columns.first)
        let card = try XCTUnwrap(store.addCard(title: "Fix export", boardID: board.id, columnID: col.id))
        store.setAgent(CardAgent(threadID: "t", status: .running,
                                 pullRequests: [PullRequestRef(number: 5, url: "u", state: "open")]), for: card.id)
        let snap = CanvasBoardData.snapshot(board: store.board(board.id)!, cards: store.cards(in: board.id), pr: { _ in nil })
        XCTAssertTrue(JSONSerialization.isValidJSONObject(snap))
        let text = CanvasBoardData.jsonString(snap)
        XCTAssertTrue(text.contains("Fix export") && text.contains("\"agentsWorking\":1"), text)
        XCTAssertEqual(CanvasBoardData.jsonString("a \"quote\""), "\"a \\\"quote\\\"\"")
    }

    func testRuntimeRunsInAWebViewAndTheNetworkIsBlocked() async throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let html = """
        <div id="d"></div><div id="c"></div>
        <script>
        clawban.diagram('#d',{nodes:[{id:'a',label:'Plan',status:'done'},{id:'b',label:'Build',status:'running'}],edges:[['a','b']]});
        clawban.chart.line('#c',{columns:['time','x'],rows:[[1000,1],[2000,3]]});
        window.__fetchResult='pending';
        fetch('https://example.com').then(()=>window.__fetchResult='LOADED',()=>window.__fetchResult='blocked');
        </script>
        """
        let loaded = expectation(description: "loaded")
        let delegate = LoadDelegate { loaded.fulfill() }
        web.navigationDelegate = delegate
        web.loadHTMLString(CanvasHTML.document(for: html), baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        try await Task.sleep(for: .milliseconds(300))
        let svgs = try await web.evaluateJavaScript("document.querySelectorAll('svg').length") as? Int
        XCTAssertEqual(svgs, 2, "The diagram and the chart both drew")
        let rects = try await web.evaluateJavaScript("document.querySelectorAll('#d rect').length") as? Int
        XCTAssertEqual(rects, 2)
        let fetched = try await web.evaluateJavaScript("window.__fetchResult") as? String
        XCTAssertEqual(fetched, "blocked", "The page can't reach the network")
        // Live board data.
        _ = try await web.evaluateJavaScript("window.__clawbanBoard({name:'Plans',columns:[]})")
        let name = try await web.evaluateJavaScript("clawban.board.name") as? String
        XCTAssertEqual(name, "Plans")
        withExtendedLifetime(delegate) {}
    }

    private final class LoadDelegate: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done() }
    }
}

private extension ToolRouter {
    func call(name: String, context: ToolContext, args: [String: Any]) async -> ToolResult {
        await call(name: name, arguments: args, context: context)
    }
}

private extension GrafanaClient {
    func datasourcesRequestForTest() throws -> Bool {
        if !isConfigured { throw GrafanaError("not configured") }
        return true
    }
}

final class ChatHTMLRenderTests: XCTestCase {
    func testHTMLRenderResultPointsAtStoredPage() {
        let out: [String: Any] = [
            "content": "{\"htmlRender\":{\"attachmentId\":\"abc-123-html\",\"title\":\"Days\",\"height\":900}}",
            "structuredContent": ["htmlRender": ["attachmentId": "abc-123-html", "title": "Days", "height": 900]],
        ]
        let page = MateTranscript.htmlPage(out)
        XCTAssertEqual(page?.attachmentID, "abc-123-html")
        XCTAssertEqual(page?.title, "Days")
        XCTAssertEqual(page?.height, 900)
        XCTAssertEqual(page?.url?.lastPathComponent, "abc-123-html.html")
        // Only the string form of the result, as older rows stored it.
        XCTAssertEqual(MateTranscript.htmlPage(out["content"])?.attachmentID, "abc-123-html")
        XCTAssertNil(MateTranscript.htmlPage("nothing here"))
    }

    func testAttachmentIDCannotEscapeTheFolder() {
        XCTAssertNil(TranscriptHTMLPage(attachmentID: "../../etc/passwd", title: "", height: 100).url)
    }

    func testPlainDocumentKeepsPageStyleAndBlocksNetwork() {
        let doc = CanvasHTML.plainDocument(for: "<html><head><style>body{color:red}</style></head><body>x</body></html>")
        XCTAssertTrue(doc.contains("connect-src 'none'"))
        XCTAssertTrue(doc.contains("color:red"))
        XCTAssertFalse(doc.contains("clawban-runtime"))
    }
}
