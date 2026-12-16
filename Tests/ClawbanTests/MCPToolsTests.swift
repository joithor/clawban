import AppKit
import XCTest
@testable import Clawban

@MainActor
final class MCPToolsTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-mcp-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private func router() -> (ToolRouter, AppStore) {
        let store = AppStore(fileURL: fileURL)
        let router = ToolRouter(store: store, linear: nil, agents: nil)
        router.t3Projects = { [] }
        router.t3Threads = { _ in T3ThreadListing() }
        router.detectBranch = { _ in "main" }
        router.opener = { _ in true }
        router.t3Requests = { _ in [] }
        return (router, store)
    }

    private func call(_ r: ToolRouter, _ name: String, _ args: [String: Any], thread: String? = nil) async -> ToolResult {
        await r.call(name: name, arguments: args, context: ToolContext(t3ThreadID: thread))
    }

    func testToolDefinitionsAreValidJSON() {
        let tools = ToolRouter.tools
        XCTAssertTrue(JSONSerialization.isValidJSONObject(["tools": tools]))
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertTrue(names.contains("clawban_create_board"))
        XCTAssertTrue(names.contains("clawban_delete_board"))
        for t in tools { XCTAssertEqual((t["inputSchema"] as? [String: Any])?["type"] as? String, "object") }
    }

    func testNotifyUserFromMateThreadLinksToItsMateChat() async throws {
        let (r, store) = router()
        var sent: [(title: String, body: String, link: DeepLink?, urgent: Bool)] = []
        r.notifier = { title, body, _, link, urgent in sent.append((title, body, link, urgent)) }
        let created = await call(r, "clawban_create_board", ["name": "Plans", "kind": "personal"], thread: "mate-thread")
        let info = try XCTUnwrap(created.data as? [String: Any])
        let boardID = try XCTUnwrap(UUID(uuidString: info["id"] as? String ?? ""))
        XCTAssertEqual(store.board(boardID)?.mate?.threadID, "mate-thread")

        let asked = await call(r, "clawban_notify_user", ["message": "Ship the migration first?"], thread: "mate-thread")
        XCTAssertFalse(asked.isError, asked.text)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].title, "Mate has a question")
        XCTAssertEqual(sent[0].link, .mate(boardID))
        XCTAssertTrue(sent[0].urgent)
        XCTAssertTrue(sent[0].body.contains("Plans"))
        XCTAssertTrue(asked.text.contains("AskUserQuestion"), "A question goes on to the picker")

        let fyi = await call(r, "clawban_notify_user", ["message": "Two PRs merged.", "kind": "update"], thread: "mate-thread")
        XCTAssertFalse(fyi.isError)
        XCTAssertFalse(sent[1].urgent)
        XCTAssertFalse(fyi.text.contains("AskUserQuestion"))
    }

    func testNotifyUserRejectsEmptyMessageAndBadKind() async {
        let (r, _) = router()
        r.notifier = { _, _, _, _, _ in XCTFail("should not notify") }
        let empty = await call(r, "clawban_notify_user", ["message": "  "])
        XCTAssertTrue(empty.isError)
        let bad = await call(r, "clawban_notify_user", ["message": "hi", "kind": "shout"])
        XCTAssertTrue(bad.isError)
    }

    func testCreateAddGetStatusFlow() async throws {
        let (r, store) = router()

        let created = await call(r, "clawban_create_board", ["name": "MCP Plan", "kind": "personal"], thread: "thread-123")
        XCTAssertFalse(created.isError, created.text)
        let info = try XCTUnwrap(created.data as? [String: Any])
        let boardID = try XCTUnwrap(UUID(uuidString: info["id"] as? String ?? ""))
        let board = try XCTUnwrap(store.board(boardID))
        XCTAssertEqual(board.name, "MCP Plan")
        XCTAssertFalse(board.isLinear)
        XCTAssertEqual(board.mate?.threadID, "thread-123", "The calling thread becomes mate by default")
        XCTAssertTrue(created.text.contains("clawban://board/\(boardID.uuidString)"))

        let added = await call(r, "clawban_add_cards", ["board": "mcp plan", "cards": [
            ["title": "Design schema", "notes": "Tables and indexes", "priority": "high"],
            ["title": "Write API", "column": "in progress", "labels": ["blocked"], "due_date": "2020-01-02"],
        ]])
        XCTAssertFalse(added.isError, added.text)
        let cards = store.cards(in: boardID)
        XCTAssertEqual(cards.count, 2)
        let schema = try XCTUnwrap(cards.first { $0.title == "Design schema" })
        XCTAssertEqual(schema.priority, .high)
        XCTAssertEqual(schema.columnID, board.column(for: .todo)?.id, "Cards go to To Do by default")
        let api = try XCTUnwrap(cards.first { $0.title == "Write API" })
        XCTAssertEqual(api.columnID, board.column(for: .inProgress)?.id)
        XCTAssertEqual(api.labels, ["blocked"])

        let got = await call(r, "clawban_get_board", ["board": boardID.uuidString])
        XCTAssertFalse(got.isError, got.text)
        let columns = try XCTUnwrap((got.data as? [String: Any])?["columns"] as? [[String: Any]])
        let allTitles = columns.flatMap { ($0["cards"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String } }
        XCTAssertEqual(Set(allTitles), ["Design schema", "Write API"])
        XCTAssertEqual(((got.data as? [String: Any])?["mate"] as? [String: Any])?["thread_id"] as? String, "thread-123")

        let status = await call(r, "clawban_board_status", ["board": DeepLink.board(boardID).string])
        XCTAssertFalse(status.isError, status.text)
        let sd = try XCTUnwrap(status.data as? [String: Any])
        XCTAssertEqual((sd["counts"] as? [String: Int])?["To Do"], 1)
        XCTAssertEqual((sd["counts"] as? [String: Int])?["In Progress"], 1)
        XCTAssertEqual(sd["blocked"] as? [String], [api.id.uuidString])
        XCTAssertEqual(sd["overdue"] as? [String], [api.id.uuidString])
        XCTAssertTrue(status.text.contains("Mate thread: thread-123"))

        // Validation: a bad card rejects the whole batch.
        let bad = await call(r, "clawban_add_cards", ["board": boardID.uuidString, "cards": [["title": "ok"], ["title": "x", "priority": "huge"]]])
        XCTAssertTrue(bad.isError)
        XCTAssertEqual(store.cards(in: boardID).count, 2)
    }

    func testCardLookupByTitleAndLinearIdentifier() async throws {
        let (r, store) = router()
        let board = store.addBoard(Board(name: "Lookup", columns: Board.projectColumns()))
        let todo = try XCTUnwrap(board.column(for: .todo))
        let a = try XCTUnwrap(store.addCard(title: "Fix login bug", boardID: board.id, columnID: todo.id))
        var b = try XCTUnwrap(store.addCard(title: "Ship onboarding", boardID: board.id, columnID: todo.id))
        b.linear = CardLinear(issueID: "issue-1", identifier: "ENG-42", url: "https://linear.app/acme/issue/ENG-42/x")
        store.updateCard(b)

        XCTAssertEqual(try r.resolveCard("fix login bug").id, a.id, "Title match is case-insensitive")
        XCTAssertEqual(try r.resolveCard("eng-42").id, b.id, "Linear identifier match")
        XCTAssertEqual(try r.resolveCard(a.id.uuidString).id, a.id)
        XCTAssertEqual(try r.resolveCard(DeepLink.card(b.id).string).id, b.id)
        XCTAssertThrowsError(try r.resolveCard("nope"))

        let moved = await call(r, "clawban_update_card", ["card": "ENG-42", "column": "review", "priority": "urgent"])
        XCTAssertFalse(moved.isError, moved.text)
        XCTAssertEqual(store.card(b.id)?.columnID, board.column(for: .review)?.id)
        XCTAssertEqual(store.card(b.id)?.priority, .urgent)
    }

    func testCardLookupByGitHubURL() async throws {
        let (r, store) = router()
        let board = store.addBoard(Board(name: "GH", columns: Board.projectColumns()))
        let todo = try XCTUnwrap(board.column(for: .todo))
        var a = try XCTUnwrap(store.addCard(title: "Fix login bug", boardID: board.id, columnID: todo.id))
        a.agent = CardAgent(threadID: "t-a", branch: "sid/fix-login", pullRequests: [
            PullRequestRef(number: 12, url: "https://github.com/acme/web/pull/12", state: "open", repository: "acme/web")])
        store.updateCard(a)
        var b = try XCTUnwrap(store.addCard(title: "Ship onboarding", boardID: board.id, columnID: todo.id))
        b.agent = CardAgent(threadID: "t-b", pullRequests: [
            PullRequestRef(number: 12, url: "https://github.com/acme/api/pull/12", state: "open")])
        store.updateCard(b)

        XCTAssertEqual(try r.resolveCard("https://github.com/acme/web/pull/12").id, a.id)
        XCTAssertEqual(try r.resolveCard("https://github.com/acme/web/pull/12/files#diff-1").id, a.id)
        XCTAssertEqual(try r.resolveCard("github.com/ACME/API/pull/12").id, b.id, "Repo from the PR URL, any case, no scheme")
        XCTAssertEqual(try r.resolveCard("acme/web#12").id, a.id)
        XCTAssertEqual(try r.resolveCard("api#12").id, b.id)
        XCTAssertEqual(try r.resolveCard("https://github.com/acme/web/tree/sid/fix-login").id, a.id)
        XCTAssertThrowsError(try r.resolveCard("#12"), "A bare number is too loose")
        XCTAssertThrowsError(try r.resolveCard("https://github.com/acme/web/pull/99"))
        XCTAssertThrowsError(try r.resolveCard("https://github.com/acme/other/pull/12"))
    }

    func testGitHubRefParsing() {
        XCTAssertEqual(GitHubRef.parse("https://github.com/o/r/pull/7"), .pullRequest(repo: "o/r", number: 7))
        XCTAssertEqual(GitHubRef.parse("o/r#7"), .pullRequest(repo: "o/r", number: 7))
        XCTAssertEqual(GitHubRef.parse("https://github.com/o/r/tree/a/b"), .branch(repo: "o/r", name: "a/b"))
        XCTAssertNil(GitHubRef.parse("https://example.com/o/r/pull/7"))
        XCTAssertNil(GitHubRef.parse("Fix login bug"))
        XCTAssertNil(GitHubRef.parse("ENG-42"))
    }

    func testDeleteBoardNeedsExactNameAndPersonalBoard() async throws {
        let (r, store) = router()
        let personal = store.addBoard(Board(name: "Scratch", columns: Board.personalColumns()))
        _ = store.addCard(title: "x", boardID: personal.id, columnID: personal.columns[0].id)
        let linear = store.addBoard(Board(name: "Eng", columns: [], linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")))

        let wrong = await call(r, "clawban_delete_board", ["board": personal.id.uuidString, "confirm_name": "scratch"])
        XCTAssertTrue(wrong.isError)
        XCTAssertNotNil(store.board(personal.id))

        let refused = await call(r, "clawban_delete_board", ["board": "Eng", "confirm_name": "Eng"])
        XCTAssertTrue(refused.isError)
        XCTAssertNotNil(store.board(linear.id))

        let ok = await call(r, "clawban_delete_board", ["board": "Scratch", "confirm_name": "Scratch"])
        XCTAssertFalse(ok.isError, ok.text)
        XCTAssertNil(store.board(personal.id))
        XCTAssertTrue(store.cards(in: personal.id).isEmpty)
    }

    func testSetMateUsesCallingThread() async throws {
        let (r, store) = router()
        let board = store.addBoard(Board(name: "M", columns: Board.personalColumns()))
        let noThread = await call(r, "clawban_set_mate", ["board": "M"])
        XCTAssertTrue(noThread.isError)
        let set = await call(r, "clawban_set_mate", ["board": "M"], thread: "t-9")
        XCTAssertFalse(set.isError, set.text)
        XCTAssertEqual(store.board(board.id)?.mate?.threadID, "t-9")
        _ = await call(r, "clawban_set_mate", ["board": "M", "clear": true])
        XCTAssertNil(store.board(board.id)?.mate)
    }

    func testUnknownToolIsAnError() async {
        let (r, _) = router()
        let res = await call(r, "clawban_nope", [:])
        XCTAssertTrue(res.isError)
        XCTAssertEqual((res.mcpJSON["isError"] as? Bool), true)
    }

    func testOldBoardJSONWithoutMasterDecodes() throws {
        var board = Board(name: "Old", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "x")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(board)) as? [String: Any])
        XCTAssertNotNil(obj["master"])
        obj.removeValue(forKey: "master")
        let old = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try AppStore.decoder.decode(Board.self, from: old)
        XCTAssertEqual(decoded.name, "Old")
        XCTAssertNil(decoded.mate)

        // A whole store file from before the mate feature loads without falling back to a fresh store.
        let data = AppData(boards: [decoded], cards: [])
        var storeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(data)) as? [String: Any])
        storeObj["boards"] = [obj]
        try JSONSerialization.data(withJSONObject: storeObj).write(to: fileURL)
        let store = AppStore(fileURL: fileURL)
        XCTAssertEqual(store.boards.map(\.name), ["Old"])
    }

    func testDeepLinkRoundTrip() {
        let id = UUID()
        for link in [DeepLink.board(id), .mate(id), .card(id)] {
            XCTAssertEqual(DeepLink(url: link.url), link, link.string)
        }
        XCTAssertEqual(DeepLink.board(id).string, "clawban://board/\(id.uuidString)")
        XCTAssertEqual(DeepLink.mate(id).string, "clawban://board/\(id.uuidString)/mate")
        XCTAssertEqual(DeepLink(url: URL(string: "CLAWBAN://card/\(id.uuidString.lowercased())")!), .card(id))
        XCTAssertNil(DeepLink(url: URL(string: "clawban://board/not-a-uuid")!))
        XCTAssertNil(DeepLink(url: URL(string: "https://board/\(id.uuidString)")!))
        XCTAssertNil(DeepLink(url: URL(string: "clawban://elsewhere/\(id.uuidString)")!))
        XCTAssertTrue(DeepLink.card(id).markdown.contains("(clawban://card/"))
    }

    // MARK: Board icons

    private func makeBoard(_ store: AppStore, _ name: String = "Icons") -> Board {
        store.addBoard(Board(name: name, columns: Board.personalColumns()))
    }

    private func tempFile(_ ext: String, _ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-icon-\(UUID()).\(ext)")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func pngData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testSetBoardIconEmojiThenClear() async throws {
        let (r, store) = router()
        let b = makeBoard(store)
        let set = await call(r, "clawban_set_board_icon", ["board": "icons", "emoji": "🚀 rocket"])
        XCTAssertFalse(set.isError, set.text)
        XCTAssertEqual(store.board(b.id)?.icon, .emoji("🚀"))
        XCTAssertTrue(set.text.contains("clawban://board/\(b.id.uuidString)"))
        XCTAssertEqual(((set.data as? [String: Any])?["icon"] as? [String: String])?["emoji"], "🚀")

        let notEmoji = await call(r, "clawban_set_board_icon", ["board_id": b.id.uuidString, "emoji": ":tada:"])
        XCTAssertTrue(notEmoji.isError)
        let two = await call(r, "clawban_set_board_icon", ["board": "icons", "emoji": "🚀", "clear": true])
        XCTAssertTrue(two.isError, "Exactly one source")
        let none = await call(r, "clawban_set_board_icon", ["board": "icons"])
        XCTAssertTrue(none.isError)

        let cleared = await call(r, "clawban_set_board_icon", ["board_id": b.id.uuidString, "clear": true])
        XCTAssertFalse(cleared.isError, cleared.text)
        XCTAssertNil(store.board(b.id)?.icon)
    }

    func testSetBoardIconRejectsNonHTTPSURL() async {
        let (r, store) = router()
        let b = makeBoard(store)
        for url in ["http://slackmojis.com/emojis/1.gif", "file:///etc/passwd", "not a url"] {
            let res = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "image_url": url])
            XCTAssertTrue(res.isError, url)
            XCTAssertTrue(res.text.contains("https"), res.text)
        }
        XCTAssertNil(store.board(b.id)?.icon)
        let created = await call(r, "clawban_create_board", ["name": "Nope", "kind": "personal", "icon_image_url": "http://x.com/a.png"])
        XCTAssertTrue(created.isError)
        XCTAssertFalse(store.boards.contains { $0.name == "Nope" }, "A bad icon doesn't leave a board behind")
    }

    func testSetBoardIconRejectsNonImageFile() async throws {
        let (r, store) = router()
        let b = makeBoard(store)
        let fake = try tempFile("png", Data("definitely not a png".utf8))
        let res = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "image_path": fake.path])
        XCTAssertTrue(res.isError)
        XCTAssertNil(store.board(b.id)?.icon)
        let relative = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "image_path": "icon.png"])
        XCTAssertTrue(relative.isError)
    }

    func testSetBoardIconImageFileIsStoredAndReplaced() async throws {
        let (r, store) = router()
        let b = makeBoard(store)
        let png = try tempFile("img", try pngData())
        let res = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "image_path": png.path])
        XCTAssertFalse(res.isError, res.text)
        let name = try XCTUnwrap(store.board(b.id)?.icon?.imageFileName)
        XCTAssertTrue(name.hasPrefix(b.id.uuidString + "-") && name.hasSuffix(".png"), name)
        let file = store.iconsDirectory.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        _ = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "emoji": "🧹"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The replaced image is deleted")

        _ = await call(r, "clawban_set_board_icon", ["board": b.id.uuidString, "image_path": png.path])
        let second = store.iconsDirectory.appendingPathComponent(try XCTUnwrap(store.board(b.id)?.icon?.imageFileName))
        store.deleteBoard(b.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path), "Deleting the board deletes its image")
    }

    // MARK: Agent tools

    func testAgentToolsErrorWithoutAgent() async {
        let (r, store) = router()
        let b = makeBoard(store, "Agents")
        _ = store.addCard(title: "No agent here", boardID: b.id, columnID: b.columns[0].id)
        for (tool, extra) in [("clawban_send_to_agent", ["message": "hi"]), ("clawban_read_agent", [:]), ("clawban_detach_agent", [:])] {
            var args: [String: Any] = ["card": "No agent here"]
            args.merge(extra) { a, _ in a }
            let res = await call(r, tool, args)
            XCTAssertTrue(res.isError, tool)
            XCTAssertTrue(res.text.contains("has no agent"), "\(tool): \(res.text)")
        }
    }

    private static func questionRequest(thread: String) -> T3PendingRequest? {
        T3PendingRequest(turnItemType: "user_input_request", turnItemID: "item-1", threadID: thread, payload: [
            "requestId": "req-1",
            "questions": [["id": "apply", "header": "Apply", "question": "Apply infra/planetscale now?", "multiSelect": false,
                           "options": [["label": "Apply", "description": "Run terraform apply"], ["label": "Wait"]]],
                          ["id": "envs", "question": "Which branches get the SQL?", "multiSelect": true,
                           "options": [["label": "dev-a"], ["label": "dev-b"]]]],
        ])
    }

    func testMateAsksTheUserAnAgentsQuestionAndPassesTheirAnswerOn() async throws {
        let (r, store) = router()
        let b = makeBoard(store, "Agents")
        let card = try XCTUnwrap(store.addCard(title: "Debezium S1", boardID: b.id, columnID: b.columns[0].id))
        store.setAgent(CardAgent(threadID: "t-1", status: .waiting), for: card.id)
        var requests = [try XCTUnwrap(Self.questionRequest(thread: "t-1"))]
        r.t3Requests = { _ in requests }
        r.t3Conversation = { id, _ in (T3ThreadSnapshot(threadID: id, status: .waiting, pendingRequestCount: 1, pullRequests: []), []) }
        var answered: [(String, String, [String: Any])] = []
        r.t3Answer = { answered.append(($0, $1, $2)) }

        // read_agent shows the questions, with ids and options, so the mate can ask them word for word.
        let read = await call(r, "clawban_read_agent", ["card": "debezium s1"])
        XCTAssertFalse(read.isError, read.text)
        XCTAssertTrue(read.text.contains("clawban_answer_agent"), read.text)
        let qs = try XCTUnwrap((read.data as? [String: Any])?["pending_questions"] as? [[String: Any]])
        XCTAssertEqual(qs.map { $0["id"] as? String }, ["apply", "envs"])
        XCTAssertEqual(qs[0]["question"] as? String, "Apply infra/planetscale now?")
        let options = try XCTUnwrap(qs[0]["options"] as? [[String: String]])
        XCTAssertEqual(options, [["label": "Apply", "description": "Run terraform apply"], ["label": "Wait"]])
        XCTAssertEqual(qs[1]["multi_select"] as? Bool, true)

        // Every question needs an answer, and the ids must be the agent's.
        let partial = await call(r, "clawban_answer_agent", ["card": "debezium s1", "answers": ["apply": "Wait"]])
        XCTAssertTrue(partial.isError)
        XCTAssertTrue(partial.text.contains("No answer for envs"), partial.text)
        let unknown = await call(r, "clawban_answer_agent", ["card": "debezium s1", "answers": ["q9": "Wait"]])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(unknown.text.contains("Unknown question id(s) q9"), unknown.text)
        XCTAssertTrue(answered.isEmpty)

        // The minion never answers.
        store.setMinion(MateLink(threadID: "minion-1"), for: b.id)
        let byMinion = await call(r, "clawban_answer_agent", ["card": "debezium s1", "answers": ["apply": "Wait", "envs": ["dev-b"]]],
                                  thread: "minion-1")
        XCTAssertTrue(byMinion.isError)
        XCTAssertTrue(answered.isEmpty)

        // The user's answer goes to T3 as the card's Answer form sends it: a string, or a list for multi-select.
        let ok = await call(r, "clawban_answer_agent", ["card": "debezium s1",
                                                        "answers": ["apply": " Wait until Monday ", "envs": "dev-b"]],
                            thread: "mate-1")
        XCTAssertFalse(ok.isError, ok.text)
        XCTAssertEqual(answered.count, 1)
        XCTAssertEqual(answered[0].0, "t-1")
        XCTAssertEqual(answered[0].1, "req-1")
        XCTAssertEqual(answered[0].2["apply"] as? String, "Wait until Monday")
        XCTAssertEqual(answered[0].2["envs"] as? [String], ["dev-b"])

        // Approvals and secrets stay with the user's Answer button.
        requests = [try XCTUnwrap(T3PendingRequest(turnItemType: "secret_request", turnItemID: "s-1", threadID: "t-1",
                                                   payload: ["label": "DEBEZIUM_PASSWORD", "secretStatus": "pending"]))]
        let secret = await call(r, "clawban_answer_agent", ["card": "debezium s1", "answers": ["apply": "x"]])
        XCTAssertTrue(secret.isError)
        XCTAssertTrue(secret.text.contains("Answer button"), secret.text)
        let readSecret = await call(r, "clawban_read_agent", ["card": "debezium s1"])
        let other = try XCTUnwrap((readSecret.data as? [String: Any])?["other_requests"] as? [[String: String]])
        XCTAssertEqual(other.first?["kind"], "secret")
        XCTAssertEqual(answered.count, 1)
    }

    func testReadSendAndDetachAgent() async throws {
        let (r, store) = router()
        let b = makeBoard(store, "Agents")
        let card = try XCTUnwrap(store.addCard(title: "Build it", boardID: b.id, columnID: b.columns[0].id))
        store.setAgent(CardAgent(threadID: "t-1", status: .waiting, branch: "clawban/build"), for: card.id)
        var sent: [(String, String)] = []
        r.t3Send = { sent.append(($0, $1)) }
        r.t3Conversation = { id, n in
            let msgs = (0..<60).map { T3Message(role: $0 % 2 == 0 ? "user" : "assistant", text: String(repeating: "x", count: 3000)) }
            return (T3ThreadSnapshot(threadID: id, status: .waiting, pendingRequestCount: 1, branch: "clawban/build",
                                     pullRequests: [PullRequestRef(number: 7, url: "https://github.com/o/r/pull/7", state: "open")]),
                    Array(msgs.suffix(n)))
        }
        let read = await call(r, "clawban_read_agent", ["card": "build it", "messages": 99])
        XCTAssertFalse(read.isError, read.text)
        let d = try XCTUnwrap(read.data as? [String: Any])
        let messages = try XCTUnwrap(d["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 50, "Capped at 50")
        XCTAssertLessThanOrEqual(messages[0]["text"]?.count ?? 0, 2001)
        XCTAssertEqual(d["needs_input"] as? Bool, true)
        XCTAssertEqual(d["branch"] as? String, "clawban/build")
        XCTAssertTrue(read.text.contains("clawban://card/\(card.id.uuidString)"))

        // The agent is waiting on the user's question: the mate can't answer it, and nothing is sent.
        let refused = await call(r, "clawban_send_to_agent", ["card": card.id.uuidString, "message": "Use option B"])
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("waiting for the user's answer"), refused.text)
        XCTAssertTrue(sent.isEmpty)

        // Once the user has answered and the agent runs again, feedback goes through.
        store.setAgent(CardAgent(threadID: "t-1", status: .running, branch: "clawban/build"), for: card.id)
        r.t3Conversation = { id, _ in (T3ThreadSnapshot(threadID: id, status: .running, pendingRequestCount: 0, pullRequests: []), []) }
        let send = await call(r, "clawban_send_to_agent", ["card": card.id.uuidString, "message": "Use option B"])
        XCTAssertFalse(send.isError, send.text)
        XCTAssertEqual(sent.first?.0, "t-1")
        XCTAssertEqual(sent.first?.1, "Use option B")

        // deliver: now steers the running turn; if T3 refuses, it falls back to the queue.
        var steered: [String] = []
        r.t3SendNow = { _, m in steered.append(m) }
        let now = await call(r, "clawban_send_to_agent", ["card": card.id.uuidString, "message": "Stop, don't republish", "deliver": "now"])
        XCTAssertFalse(now.isError, now.text)
        XCTAssertEqual(steered, ["Stop, don't republish"])
        XCTAssertEqual(sent.count, 1, "Not also queued")
        r.t3SendNow = { _, _ in throw T3Error(message: "T3 isn't running.") }
        let fallback = await call(r, "clawban_send_to_agent", ["card": card.id.uuidString, "message": "Stop again", "deliver": "now"])
        XCTAssertFalse(fallback.isError, fallback.text)
        XCTAssertTrue(fallback.text.contains("queued"), fallback.text)
        XCTAssertEqual(sent.last?.1, "Stop again")

        let detach = await call(r, "clawban_detach_agent", ["card": card.id.uuidString])
        XCTAssertFalse(detach.isError, detach.text)
        XCTAssertNil(store.card(card.id)?.agent)
    }

    func testSettleThread() async throws {
        let store = AppStore(fileURL: fileURL)
        let monitor = AgentMonitor(store: store)
        monitor.backgroundWork = { _ in nil }
        let log = SettleLog()
        monitor.settleThread = { id, on in log.add(id, on) }
        let r = ToolRouter(store: store, linear: nil, agents: monitor)
        let b = makeBoard(store, "Agents")
        let card = try XCTUnwrap(store.addCard(title: "Ship it", boardID: b.id, columnID: b.columns[0].id))

        store.setAgent(CardAgent(threadID: "t-run", status: .running), for: card.id)
        let running = await call(r, "clawban_settle_thread", ["card": "Ship it"])
        XCTAssertTrue(running.isError)
        XCTAssertTrue(running.text.contains("still running"), running.text)
        XCTAssertTrue(log.calls.isEmpty)

        store.setAgent(CardAgent(threadID: "t-done", status: .completed), for: card.id)
        let settle = await call(r, "clawban_settle_thread", ["card": "Ship it"])
        XCTAssertFalse(settle.isError, settle.text)
        XCTAssertEqual(store.card(card.id)?.agent?.isSettled, true)

        let unsettle = await call(r, "clawban_settle_thread", ["card": "Ship it", "settled": false])
        XCTAssertFalse(unsettle.isError, unsettle.text)
        XCTAssertEqual(store.card(card.id)?.agent?.settled, nil)
        XCTAssertEqual(log.calls.map(\.0), ["t-done", "t-done"])
        XCTAssertEqual(log.calls.map(\.1), [true, false])

        monitor.settleThread = { _, _ in throw T3Error(message: "No orchestration projection exists") }
        let failed = await call(r, "clawban_settle_thread", ["card": "Ship it"])
        XCTAssertTrue(failed.isError)
        XCTAssertTrue(failed.text.contains("No orchestration projection"), failed.text)
        XCTAssertEqual(store.card(card.id)?.agent?.settled, nil, "Not marked settled when T3 refuses")
    }

    // MARK: Mate notifications

    func testMateNotificationsBaselineAndDedupe() {
        var n = MateNotifications()
        let card = UUID()
        var a = CardAgent(threadID: "t", status: .waiting, lastMessage: "Which DB?")
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "State at launch is only the baseline")
        a.status = .running
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.answered(nil)], "The user answered the baseline question")

        a.status = .waiting
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.needsInput(lastMessage: "Which DB?")])
        a.status = .running
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "That question's answer was already told")
        a.status = .waiting
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "The same question isn't sent twice")
        a.status = .running
        _ = n.observe(cardID: card, agent: a)
        a.status = .waiting
        a.lastMessage = "And which cache?"
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.needsInput(lastMessage: "And which cache?")], "A new question is")

        a.status = .running
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.answered(nil)], "Its answer is told too")
        let pr = PullRequestRef(number: 3, url: "https://github.com/o/r/pull/3", state: "open")
        a.status = .completed
        a.lastMessage = "Done, PR open."
        a.pullRequests = [pr]
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.prOpened(pr), .completed(lastMessage: "Done, PR open.")])
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "No change, nothing new")

        var merged = pr
        merged.state = "merged"
        a.pullRequests = [merged]
        XCTAssertEqual(n.observe(cardID: card, agent: a), [.prMerged(merged)])
        a.pullRequests = [pr]
        _ = n.observe(cardID: card, agent: a)
        a.pullRequests = [merged]
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "A merge is reported once")

        a.status = .running
        _ = n.observe(cardID: card, agent: a)
        a.status = .failed
        XCTAssertEqual(n.observe(cardID: card, agent: a), [], "Failures are told by the monitor, with T3's error")

        // A new thread on the card starts a new baseline.
        let fresh = CardAgent(threadID: "t2", status: .waiting)
        XCTAssertEqual(n.observe(cardID: card, agent: fresh), [])
    }

    func testMateNotificationMessageFormat() {
        let id = UUID()
        let card = Card(id: id, boardID: UUID(), columnID: UUID(), title: "Explore incorporating Mythos into the planner pipeline today",
                        linear: CardLinear(issueID: "i", identifier: "PLA-1548", url: "https://linear.app/x"))
        let line = MateNotifications.line(for: card, .needsInput(lastMessage: String(repeating: "q", count: 400)))
        XCTAssertTrue(line.hasPrefix("[Clawban] PLA-1548 \"Explore incorporating Mythos"), line)
        XCTAssertTrue(line.contains("agent needs your input — \"" + String(repeating: "q", count: 300) + "…\""), line)
        XCTAssertTrue(line.hasSuffix("Card: clawban://card/\(id.uuidString)."), line)
        let one = MateNotifications.message(lines: [line])
        XCTAssertTrue(one.hasSuffix(MateNotifications.replyHint))
        XCTAssertTrue(MateNotifications.replyHint.contains("clawban_answer_agent: never answer it yourself"))
        XCTAssertTrue(line.contains("ask them it here with your question tool"), line)
        XCTAssertTrue(line.contains("never answer it yourself, and don't send them to T3"), line)
        let answered = MateNotifications.line(for: card, .answered("Use Postgres"))
        XCTAssertTrue(answered.contains("the user answered the agent's question — \"Use Postgres\""), answered)
        XCTAssertEqual(MateNotifications.message(lines: [line, line]).split(separator: "\n").count, 3)
    }

    // MARK: Hands-off cards

    private func handsOffCard(_ store: AppStore, _ r: ToolRouter) throws -> (Board, Card) {
        let b = makeBoard(store, "Hands")
        var card = try XCTUnwrap(store.addCard(title: "Mine", boardID: b.id, columnID: b.columns[0].id))
        store.setAgent(CardAgent(threadID: "t-h", status: .waiting, lastMessage: "secret msg"), for: card.id)
        card = try XCTUnwrap(store.card(card.id))
        card.mateHandsOff = true
        store.updateCard(card)
        return (b, try XCTUnwrap(store.card(card.id)))
    }

    func testHandsOffCardRefusesAgentAndEditTools() async throws {
        let (r, store) = router()
        let (_, card) = try handsOffCard(store, r)
        var sent = 0
        r.t3Send = { _, _ in sent += 1 }
        r.t3Conversation = { _, _ in XCTFail("must not read the thread"); throw ToolError("no") }
        let calls: [(String, [String: Any])] = [
            ("clawban_update_card", ["card": "Mine", "title": "Changed"]),
            ("clawban_start_agent", ["card": "Mine"]),
            ("clawban_send_to_agent", ["card": "Mine", "message": "hi"]),
            ("clawban_detach_agent", ["card": "Mine"]),
            ("clawban_read_agent", ["card": "Mine"]),
            ("clawban_settle_thread", ["card": "Mine"]),
        ]
        for (name, args) in calls {
            let res = await call(r, name, args)
            XCTAssertTrue(res.isError, name)
            XCTAssertTrue(res.text.contains("hands-off") && res.text.contains("user handles this card themselves"), res.text)
        }
        XCTAssertEqual(sent, 0)
        let now = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(now.title, "Mine")
        XCTAssertEqual(now.agent?.threadID, "t-h", "Not detached")
        // Summary reads stay allowed, and the flag can't be set or cleared on an existing card through update_card
        // (import_t3_thread only chooses initial ownership when creating a new card).
        let got = await call(r, "clawban_get_board", ["board": "Hands"])
        XCTAssertFalse(got.isError)
        XCTAssertFalse(got.text.contains("secret msg"))
        XCTAssertFalse(ToolRouter.tools.contains { tool in
            (tool["name"] as? String) != "clawban_import_t3_thread"
                && ((tool["inputSchema"] as? [String: Any])?["properties"].map { "\($0)".contains("hands") } ?? false)
        })
    }

    func testHandsOffMarkedInBoardAndStatus() async throws {
        let (r, store) = router()
        let (b, card) = try handsOffCard(store, r)
        let status = await call(r, "clawban_board_status", ["board": b.name])
        let d = try XCTUnwrap(status.data as? [String: Any])
        XCTAssertEqual(d["hands_off"] as? [String], [card.id.uuidString])
        XCTAssertEqual(d["waiting"] as? [String], [], "A hands-off agent isn't reported as waiting")
        XCTAssertTrue(status.text.contains("Hands-off"))

        let info = r.cardInfo(card, board: b)
        XCTAssertEqual(info["hands_off"] as? Bool, true)
        XCTAssertNotNil(info["hands_off_note"])
        XCTAssertNil(info["agent"])
    }

    func testMateIsNotToldAboutHandsOffCards() throws {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "mate-1")
        let agent = CardAgent(threadID: "t-1", status: .running)
        var card = Card(boardID: board.id, columnID: board.columns[0].id, title: "C")
        XCTAssertEqual(MateNotifications.mateThread(for: card, board: board, agent: agent), "mate-1")
        card.mateHandsOff = true
        XCTAssertNil(MateNotifications.mateThread(for: card, board: board, agent: agent))
        let merged = MateNotifications.userNotifications(for: [.prMerged(PullRequestRef(number: 25120, url: "u"))],
                                                           agent: agent)
        XCTAssertEqual(merged.map(\.title), [], "A merge doesn't notify the user")
    }

    func testOldCardJSONWithoutHandsOffDecodes() throws {
        var card = Card(boardID: UUID(), columnID: UUID(), title: "Old")
        card.mateHandsOff = true
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(card)) as? [String: Any])
        XCTAssertEqual(obj["masterHandsOff"] as? Bool, true)
        obj.removeValue(forKey: "masterHandsOff")
        let old = try AppStore.decoder.decode(Card.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.mateHandsOff)
        XCTAssertFalse(old.isHandsOff)
    }

    // MARK: PR labels

    func testPRNumberAndSummaryFormatting() {
        XCTAssertEqual(PRLogic.numberLabel(25120), "#25120")
        let o = { PullRequestRef(number: $0, url: "u\($0)", state: "open") }
        let m = { PullRequestRef(number: $0, url: "u\($0)", state: "merged") }
        XCTAssertEqual(PRLogic.statusSummary([o(25120)])?.text, "PR #25120 open")
        XCTAssertEqual(PRLogic.statusSummary([m(25120)])?.text, "Merged · PR #25120")
        XCTAssertEqual(PRLogic.statusSummary([o(1), o(2)])?.text, "2 PRs open")
        XCTAssertEqual(PRLogic.statusSummary([o(1), m(2)])?.text, "1 open · 1 merged")
        XCTAssertNil(PRLogic.statusSummary([]))
        XCTAssertEqual(PRLogic.menuTitle(o(25120), title: "Fix"), "#25120 · Fix · open")
    }
}

private final class SettleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, Bool)] = []
    var calls: [(String, Bool)] { lock.withLock { _calls } }
    func add(_ id: String, _ on: Bool) { lock.withLock { _calls.append((id, on)) } }
}
