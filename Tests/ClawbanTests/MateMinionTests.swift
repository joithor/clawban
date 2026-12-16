import XCTest
@testable import Clawban

/// A board's mate talks with the user; its minion runs the board and gets the events.
@MainActor
final class MateMinionTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claw-minion-\(UUID())/store.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func setup(minion: Bool = true) -> (ToolRouter, AppStore, Board, Box) {
        let store = AppStore(fileURL: fileURL)
        let board = store.addBoard(Board(name: "Plans", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "mate-1"), for: board.id)
        if minion { store.setMinion(MateLink(threadID: "minion-1"), for: board.id) }
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.opener = { _ in true }
        let sent = Box()
        r.t3Send = { sent.items.append(($0, $1)) }
        r.notifier = { title, _, _, _, _ in sent.notified.append(title) }
        return (r, store, store.board(board.id)!, sent)
    }

    final class Box { var items: [(String, String)] = []; var notified: [String] = [] }

    func testEventsGoToTheMinionWhenThereIsOne() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "mate-1")
        let card = Card(boardID: board.id, columnID: board.columns[0].id, title: "C")
        let agent = CardAgent(threadID: "t-1", status: .running)
        XCTAssertEqual(MateNotifications.mateThread(for: card, board: board, agent: agent), "mate-1")
        board.minion = MateLink(threadID: "minion-1")
        XCTAssertEqual(MateNotifications.mateThread(for: card, board: board, agent: agent), "minion-1")
        // Neither thread is told about itself as if it were a card's agent.
        for t in ["mate-1", "minion-1"] {
            XCTAssertNil(MateNotifications.mateThread(for: card, board: board, agent: CardAgent(threadID: t, status: .running)))
        }
    }

    func testMinionTellsMateAndMateTellsMinion() async {
        let (r, store, b, sent) = setup()
        let up = await r.call(name: "clawban_tell_mate", arguments: ["message": "Need a prod login for PLA-1"],
                              context: ToolContext(t3ThreadID: "minion-1"))
        XCTAssertFalse(up.isError, up.text)
        XCTAssertTrue(sent.items.isEmpty, "The mate isn't messaged: it goes to the inbox")
        XCTAssertEqual(store.board(b.id)?.openInbox.first?.summary, "Need a prod login for PLA-1")

        let down = await r.call(name: "clawban_tell_minion", arguments: ["message": "Focus on PLA-2 first"],
                                context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertFalse(down.isError, down.text)
        XCTAssertEqual(sent.items.last?.0, "minion-1")
        XCTAssertTrue(sent.items.last?.1.hasPrefix("[Mate] Focus on PLA-2") == true)

        let toSelf = await r.call(name: "clawban_tell_mate", arguments: ["message": "x"],
                                  context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertTrue(toSelf.isError)
    }

    func testTellMinionWithoutOneIsRefused() async {
        let (r, _, _, sent) = setup(minion: false)
        let res = await r.call(name: "clawban_tell_minion", arguments: ["message": "x"], context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertTrue(res.isError)
        XCTAssertTrue(sent.items.isEmpty)
    }

    func testMinionCannotNotifyTheUserButTheMateCan() async {
        let (r, _, _, sent) = setup()
        let minion = await r.call(name: "clawban_notify_user", arguments: ["message": "Done"], context: ToolContext(t3ThreadID: "minion-1"))
        XCTAssertTrue(minion.isError)
        XCTAssertTrue(minion.text.contains("clawban_tell_mate"))
        XCTAssertTrue(sent.notified.isEmpty)
        let mate = await r.call(name: "clawban_notify_user", arguments: ["message": "Done"], context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertFalse(mate.isError, mate.text)
        XCTAssertEqual(sent.notified.count, 1)
    }

    func testStatusReminderFitsTheCaller() async {
        let (r, _, b, _) = setup()
        let m = await r.call(name: "clawban_board_status", arguments: ["board": b.name], context: ToolContext(t3ThreadID: "minion-1"))
        XCTAssertTrue(m.text.contains("you are this board's minion"))
        let mate = await r.call(name: "clawban_board_status", arguments: ["board": b.name], context: ToolContext(t3ThreadID: "mate-1"))
        XCTAssertTrue(mate.text.contains("clawban_tell_minion"))
        XCTAssertTrue(mate.text.contains("Minion thread: minion-1"))
    }

    func testCanvasToolsWorkFromTheMinion() async {
        let (r, store, b, _) = setup()
        let res = await r.call(name: "clawban_canvas_publish", arguments: ["html": "<h1>Status</h1>", "title": "Status"],
                               context: ToolContext(t3ThreadID: "minion-1"))
        XCTAssertFalse(res.isError, res.text)
        XCTAssertEqual(store.board(b.id)?.boardCanvases.count, 1)
    }

    func testPromptsPerRole() {
        var board = Board(name: "B", columns: Board.personalColumns())
        let solo = MateSession.prompt(for: board)
        XCTAssertTrue(solo.contains("Work like the user's minion"))
        XCTAssertFalse(solo.contains("You and your minion"))

        board.minion = MateLink(threadID: "minion-1")
        let mate = MateSession.prompt(for: board)
        XCTAssertTrue(mate.contains("You and your minion"))
        XCTAssertTrue(mate.contains("clawban_tell_minion"))

        let minion = MateSession.prompt(for: board, role: .minion)
        XCTAssertTrue(minion.contains("You and the mate"))
        XCTAssertTrue(minion.contains("Run the board."))
        XCTAssertTrue(minion.contains("`clawban_notify_user` is refused for you"))
        XCTAssertFalse(minion.contains("**Ask when you're not sure.**"), "The minion asks through the mate")
        XCTAssertTrue(minion.contains("[Clawban]"))
    }

    func testMatesAskWithAPickerAndTheMinionNeverDoes() {
        var board = Board(name: "B", columns: Board.personalColumns())
        let solo = MateSession.prompt(for: board)
        XCTAssertTrue(solo.contains(MateSession.askWithOptions))
        XCTAssertTrue(solo.contains("`AskUserQuestion`"))
        XCTAssertTrue(solo.contains("don't add an \"Other\" option"))
        XCTAssertFalse(solo.contains("put the options and the one you would pick in the message"), "Options go in the picker now")
        XCTAssertFalse(solo.contains(MateSession.minionNoAskTool))

        board.minion = MateLink(threadID: "minion-1")
        let mate = MateSession.prompt(for: board)
        XCTAssertTrue(mate.contains(MateSession.askWithOptions))
        XCTAssertFalse(mate.contains(MateSession.minionNoAskTool))

        let minion = MateSession.prompt(for: board, role: .minion)
        XCTAssertFalse(minion.contains("Ask with options to pick from"), "Nobody reads the minion's thread")
        XCTAssertTrue(minion.contains(MateSession.minionNoAskTool))
        XCTAssertTrue(MateNotifications.operatingReminder.contains("AskUserQuestion"))
        XCTAssertTrue(MateNotifications.mateWithMinionReminder.contains("AskUserQuestion"))
        XCTAssertTrue(MateNotifications.minionReminder.contains("never your built-in question tool"))
    }

    func testMatesAskTheUserAnAgentsQuestionAndTheMinionLeavesItToThem() {
        var board = Board(name: "B", columns: Board.personalColumns())
        let solo = MateSession.prompt(for: board)
        XCTAssertTrue(solo.contains(MateSession.relayAgentQuestions))
        XCTAssertTrue(solo.contains("`clawban_answer_agent` {card, answers}"))
        XCTAssertFalse(solo.contains("the user answers it themselves in T3"))
        board.minion = MateLink(threadID: "minion-1")
        let mate = MateSession.prompt(for: board)
        XCTAssertTrue(mate.contains(MateSession.relayAgentQuestions))
        XCTAssertTrue(mate.contains("The one `[Clawban]` event you do get"))
        let minion = MateSession.prompt(for: board, role: .minion)
        XCTAssertFalse(minion.contains(MateSession.relayAgentQuestions))
        XCTAssertTrue(minion.contains("Clawban sends it to the mate"))
        XCTAssertFalse(minion.contains("the user answers it in T3 themselves"))
    }

    func testOlderBoardsDecodeWithoutAMinion() throws {
        let board = Board(name: "B", columns: Board.personalColumns())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as? [String: Any])
        json["minion"] = nil
        let decoded = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.minion)
    }

    func testUserFacingMatesDrawLongAnswersInChat() {
        var board = Board(name: "B", columns: Board.personalColumns())
        XCTAssertTrue(MateSession.prompt(for: board).contains("`html_render`"))
        board.minion = MateLink(threadID: "minion-1")
        XCTAssertTrue(MateSession.prompt(for: board).contains("`html_render`"))
        XCTAssertFalse(MateSession.prompt(for: board, role: .minion).contains("`html_render`"), "The minion doesn't talk to the user")
        XCTAssertTrue(MateNotifications.operatingReminder.contains("clawban_sketch"))
        XCTAssertTrue(MateNotifications.mateWithMinionReminder.contains("clawban_sketch"))
    }

    func testT3LinksInChatGoToTheApp() {
        XCTAssertTrue(ChatLinks.isT3(URL(string: "https://app.t3.codes/thread/abc")!))
        XCTAssertFalse(ChatLinks.isT3(URL(string: "https://github.com/x/y/pull/1")!))
        XCTAssertFalse(ChatLinks.isT3(URL(string: "https://evilt3.codes/x")!))
        XCTAssertFalse(ChatLinks.isT3(URL(string: "clawban://card/1")!))
    }
}
