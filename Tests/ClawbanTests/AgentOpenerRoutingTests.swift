import XCTest
@testable import Clawban

@MainActor
final class AgentOpenerRoutingTests: XCTestCase {
    private var savedT3Handler: (@MainActor (String) -> Void)!
    private var savedRexHandler: (@Sendable (String, String) async -> String?)?

    override func setUp() {
        super.setUp()
        savedT3Handler = AgentOpener.t3OpenHandler
        savedRexHandler = AgentOpener.rexFocusHandler
    }

    override func tearDown() {
        AgentOpener.t3OpenHandler = savedT3Handler
        AgentOpener.rexFocusHandler = savedRexHandler
        super.tearDown()
    }

    func testT3AndRexCardsRouteThroughAgentOpenerWithFinishAckAndBanner() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("opener-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = AppStore(fileURL: tmp)
        let board = store.addBoard(Board(name: "Mix", columns: Board.personalColumns()))
        let colID = board.columns[0].id

        var openedT3Links: [String] = []
        AgentOpener.t3OpenHandler = { openedT3Links.append($0) }

        final class RexFocusRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [(String, String)] = []
            func record(_ s: String, _ b: String) { lock.withLock { calls.append((s, b)) } }
            var values: [(String, String)] { lock.withLock { calls } }
        }
        let recorder = RexFocusRecorder()
        AgentOpener.rexFocusHandler = { sid, bid in
            recorder.record(sid, bid)
            return RexClient.remoteControlWarning
        }

        // 1. T3 card routes to T3Client.open and clears unread finish.
        var t3Card = try XCTUnwrap(store.addCard(title: "T3 Task", boardID: board.id, columnID: colID))
        t3Card.agent = CardAgent(threadID: "t3-1", link: "t3://thread/t3-1", status: .completed, lastFinishedAt: .now)
        store.updateCard(t3Card)
        XCTAssertTrue(store.card(t3Card.id)?.agent?.hasUnreadFinish() == true)

        let t3Warn = await AgentOpener.open(card: t3Card, store: store)
        XCTAssertNil(t3Warn)
        XCTAssertEqual(openedT3Links, ["t3://thread/t3-1"])
        XCTAssertFalse(store.card(t3Card.id)?.agent?.hasUnreadFinish() == true)

        // 2. Rex card routes to Rex focus handler, marks finish read, and surfaces Remote Control notice.
        var rexCard = try XCTUnwrap(store.addCard(title: "Rex Task", boardID: board.id, columnID: colID))
        rexCard.agent = CardAgent(
            threadID: "rex:block:1a2b",
            status: .completed,
            lastFinishedAt: .now,
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_0123456789abcdef0123456789abcdef",
                             sessionID: "session:abcd", windowID: "window:1111", blockID: "block:1a2b",
                             cli: .claude, model: nil, worktreeKind: .clove)
        )
        store.updateCard(rexCard)
        XCTAssertTrue(store.card(rexCard.id)?.agent?.hasUnreadFinish() == true)

        let rexWarn = await AgentOpener.open(card: rexCard, store: store)
        XCTAssertEqual(rexWarn, RexClient.remoteControlWarning)
        XCTAssertEqual(store.notice, RexClient.remoteControlWarning)
        XCTAssertEqual(recorder.values.count, 1)
        XCTAssertEqual(recorder.values.first?.0, "session:abcd")
        XCTAssertEqual(recorder.values.first?.1, "block:1a2b")
        XCTAssertFalse(store.card(rexCard.id)?.agent?.hasUnreadFinish() == true)

        // 3. Mate links also route by runtime.
        let rexMate = MateLink(
            threadID: "rex:block:9999",
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                             sessionID: "session:beef", windowID: "window:2222", blockID: "block:9999",
                             cli: .codex, model: nil, worktreeKind: .none)
        )
        _ = await AgentOpener.open(mate: rexMate, store: store)
        XCTAssertEqual(recorder.values.count, 2)
        XCTAssertEqual(recorder.values.last?.0, "session:beef")
        XCTAssertEqual(recorder.values.last?.1, "block:9999")
    }

    func testPastedLinkRouterAndAgentHoldBranchByRuntime() {
        let boardID = UUID()
        let colID = UUID()
        var rexCard = Card(boardID: boardID, columnID: colID, title: "Rex PR")
        let pr = PullRequestRef(number: 42, url: "https://github.com/org/repo/pull/42", state: "open")
        rexCard.agent = CardAgent(
            threadID: "rex:block:cafe",
            status: .running,
            pullRequests: [pr],
            runtime: .rex,
            rex: RexAgentRef(agentID: "cb_11111111111111111111111111111111",
                             sessionID: "session:1234", windowID: "window:5678", blockID: "block:cafe",
                             cli: .claude, model: nil, worktreeKind: .git)
        )

        XCTAssertEqual(
            PastedLinkRouter.action(for: "https://github.com/org/repo/pull/42", cards: [rexCard]),
            .openRex(sessionID: "session:1234", blockID: "block:cafe")
        )

        let rexHold = AgentHold.reason(rexCard.agent!, column: "Doing", nextColumn: "In Review")
        XCTAssertTrue(rexHold?.help.contains("running in Rex") == true)

        let t3Agent = CardAgent(threadID: "t3-1", status: .running, pullRequests: [pr])
        let t3Hold = AgentHold.reason(t3Agent, column: "Doing", nextColumn: "In Review")
        XCTAssertTrue(t3Hold?.help.contains("running in T3") == true)
    }
}
