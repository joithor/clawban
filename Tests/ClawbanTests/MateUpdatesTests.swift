import XCTest
@testable import Clawban

/// Running mates and minions are told once when their instructions change.
@MainActor
final class MateUpdatesTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-updates-\(UUID())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 2_000_000) }
    final class Sink: @unchecked Sendable {
        var sent: [(String, String)] = []
        var fail = false
    }
    struct SendFailed: Error {}

    private func setUp(mate: MateLink?, minion: MateLink? = nil) -> (AppStore, AgentMonitor, UUID, Clock, Sink) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        store.setMate(mate, for: b.id)
        store.setMinion(minion, for: b.id)
        let monitor = AgentMonitor(store: store)
        let clock = Clock(), sink = Sink()
        monitor.now = { clock.now }
        monitor.canMessageThreads = { true }
        monitor.sendToThread = { id, text in
            try await MainActor.run {
                if sink.fail { throw SendFailed() }
                sink.sent.append((id, text))
            }
        }
        return (store, monitor, b.id, clock, sink)
    }

    func testOldMateIsToldOnceThenMarkedCurrent() async {
        let (store, monitor, id, clock, sink) = setUp(mate: MateLink(threadID: "m-1"))
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(sink.sent.first?.0, "m-1")
        let text = sink.sent.first?.1 ?? ""
        XCTAssertTrue(text.hasPrefix("[Clawban] Your instructions as this board's mate have been updated."))
        XCTAssertTrue(text.contains("html_render"))
        XCTAssertTrue(text.contains("clawban_canvas_publish"))
        XCTAssertFalse(text.contains("clawban_tell_minion"), "No minion on this board")
        XCTAssertTrue(text.contains("Reply in one line to confirm."))
        XCTAssertEqual(store.board(id)?.mate?.instructionsVersion, MateUpdates.currentVersion)

        clock.now += AgentMonitor.instructionRetry + 60
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1, "Never sent twice for the same version")
    }

    func testCurrentMateGetsNothing() async {
        let link = MateLink(threadID: "m-1", instructionsVersion: MateUpdates.currentVersion)
        let (_, monitor, _, _, sink) = setUp(mate: link)
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty)
    }

    func testMinionGetsOnlyItsEntriesAndMateGetsTheSplit() async {
        let (store, monitor, id, _, sink) = setUp(mate: MateLink(threadID: "m-1"), minion: MateLink(threadID: "n-1"))
        await monitor.sendInstructionUpdates()
        let byThread = Dictionary(uniqueKeysWithValues: sink.sent.map { ($0.0, $0.1) })
        XCTAssertEqual(byThread.count, 2)
        let minion = byThread["n-1"] ?? ""
        XCTAssertTrue(minion.contains("this board's minion"))
        XCTAssertTrue(minion.contains("clawban_canvas_publish"))
        XCTAssertFalse(minion.contains("html_render"), "The minion doesn't talk to the user")
        XCTAssertFalse(minion.contains("You and your minion"))
        let mate = byThread["m-1"] ?? ""
        XCTAssertTrue(mate.contains("html_render"))
        XCTAssertTrue(mate.contains("You and your minion"))
        XCTAssertTrue(mate.contains("clawban_tell_minion"))
        XCTAssertEqual(store.board(id)?.mate?.instructionsVersion, MateUpdates.currentVersion)
        XCTAssertEqual(store.board(id)?.minion?.instructionsVersion, MateUpdates.currentVersion)
    }

    func testRolesAndPendingEntries() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        XCTAssertEqual(MateUpdates.role(of: "m", on: board), .mate)
        XCTAssertNil(MateUpdates.role(of: "x", on: board))
        XCTAssertEqual(MateUpdates.pending(since: nil, board: board, role: .mate).count, 17, "v1 draw + canvas, v2 events, v3 subtasks, v4 draw, v6 sketch, v7 multi-step, v8 rename, v9 chat budget, v10 themed canvases + canvas organizing, v11 ask with options, v12 show the board, v13 watch PRs, v15 missions, v16 agent questions, v17 mission canvas")
        board.minion = MateLink(threadID: "n")
        XCTAssertEqual(MateUpdates.role(of: "m", on: board), .mateWithMinion)
        XCTAssertEqual(MateUpdates.role(of: "n", on: board), .minion)
        XCTAssertEqual(MateUpdates.pending(since: nil, board: board, role: .mateWithMinion).count, 18, "… plus v14 inbox sooner, no doubles, v15 missions, v16 agent questions, v17 mission canvas")
        XCTAssertEqual(MateUpdates.pending(since: nil, board: board, role: .minion).count, 14, "v16 agent questions go to the mate, v14 no doubles, v1 canvas, v2 events, v3 subtasks, v4 inbox, v5 writing, v6 sketch, v7 multi-step, v8 rename, v10 themed canvases + canvas organizing, v11 no question tool, v13 watch PRs")
        XCTAssertTrue(MateUpdates.pending(since: MateUpdates.currentVersion, board: board, role: .mate).isEmpty)
        XCTAssertNil(MateUpdates.message(since: MateUpdates.currentVersion, board: board, role: .mate))
    }

    func testVersion11TeachesMatesToAskWithOptionsAndKeepsTheMinionOnTheInbox() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.mate = MateLink(threadID: "m")
        let solo = MateUpdates.message(since: 10, board: board, role: .mate) ?? ""
        XCTAssertTrue(solo.contains("Ask with options to pick from"))
        XCTAssertTrue(solo.contains("`AskUserQuestion`"))
        XCTAssertTrue(solo.contains("now the notification just says what you're asking"))
        XCTAssertFalse(solo.contains("No question tool"))
        board.minion = MateLink(threadID: "n")
        XCTAssertTrue((MateUpdates.message(since: 10, board: board, role: .mateWithMinion) ?? "").contains("`AskUserQuestion`"))
        let minion = MateUpdates.message(since: 10, board: board, role: .minion) ?? ""
        XCTAssertTrue(minion.contains("No question tool"))
        XCTAssertFalse(minion.contains("Ask with options to pick from"), "Nobody reads the minion's thread")
    }

    func testFailedSendKeepsTheVersionAndRetriesLater() async {
        let (store, monitor, id, clock, sink) = setUp(mate: MateLink(threadID: "m-1"))
        sink.fail = true
        await monitor.sendInstructionUpdates()
        XCTAssertNil(store.board(id)?.mate?.instructionsVersion)
        sink.fail = false
        clock.now += 61
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty, "No retry before the cooldown")
        clock.now += AgentMonitor.instructionRetry
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(store.board(id)?.mate?.instructionsVersion, MateUpdates.currentVersion)
    }

    func testNothingIsSentWhenThreadsCantBeMessaged() async {
        let (store, monitor, id, _, sink) = setUp(mate: MateLink(threadID: "m-1"))
        monitor.canMessageThreads = { false }
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty)
        XCTAssertNil(store.board(id)?.mate?.instructionsVersion)
    }

    func testLinkRefreshKeepsTheVersionButANewThreadDoesNot() {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        store.setMate(MateLink(threadID: "m-1", instructionsVersion: 1), for: b.id)
        store.setMate(MateLink(threadID: "m-1", link: "t3://thread/m-1", startedAt: .now), for: b.id)
        XCTAssertEqual(store.board(b.id)?.mate?.instructionsVersion, 1)
        XCTAssertEqual(store.board(b.id)?.mate?.link, "t3://thread/m-1")
        store.setMate(MateLink(threadID: "m-2"), for: b.id)
        XCTAssertNil(store.board(b.id)?.mate?.instructionsVersion)
        store.setMinion(MateLink(threadID: "n-1", instructionsVersion: 1), for: b.id)
        store.setMinion(MateLink(threadID: "n-1", link: "x"), for: b.id)
        XCTAssertEqual(store.board(b.id)?.minion?.instructionsVersion, 1)
        store.setInstructionsVersion(5, threadID: "other", boardID: b.id)
        XCTAssertEqual(store.board(b.id)?.minion?.instructionsVersion, 1, "Only the board's own threads")
    }

    func testOlderLinkJSONDecodesWithoutAVersion() throws {
        let json = #"{"threadID":"m-1","link":"t3://x","startedAt":700000000}"#
        let link = try JSONDecoder().decode(MateLink.self, from: Data(json.utf8))
        XCTAssertEqual(link.threadID, "m-1")
        XCTAssertNil(link.instructionsVersion)
        let again = try JSONDecoder().decode(MateLink.self, from: JSONEncoder().encode(MateLink(threadID: "a", instructionsVersion: 1)))
        XCTAssertEqual(again.instructionsVersion, 1)
    }

    // MARK: Start mate + minion

    final class Starts { var calls: [(title: String, prompt: String, model: T3ModelChoice?)] = []; var failTitles: [String] = [] }

    private func starter(_ starts: Starts) -> MateSession.ThreadStarter {
        { _, title, prompt, model in
            if starts.failTitles.contains(where: { title.contains($0) }) { throw SendFailed() }
            starts.calls.append((title, prompt, model))
            return (id: "t-\(starts.calls.count)", link: nil)
        }
    }

    private func t3Board() -> (AppStore, UUID) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        var b = Board(name: "Eng", columns: Board.personalColumns())
        b.t3 = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
        return (store, store.addBoard(b).id)
    }

    func testStartingAMateStartsTheMinionFirst() async throws {
        let (store, id) = t3Board()
        let starts = Starts()
        let r = try await MateSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertNil(r.minionError)
        XCTAssertEqual(starts.calls.count, 2)
        XCTAssertTrue(starts.calls[0].title.hasPrefix(MateSession.minionMarker))
        XCTAssertTrue(starts.calls[0].prompt.contains("You are the **minion**"))
        XCTAssertTrue(starts.calls[1].prompt.contains("You and your minion"), "The mate's prompt knows the minion")
        let board = try XCTUnwrap(store.board(id))
        XCTAssertEqual(board.minion?.threadID, "t-1")
        XCTAssertEqual(board.mate?.threadID, "t-2")
        XCTAssertEqual(board.minion?.instructionsVersion, MateUpdates.currentVersion)
        XCTAssertEqual(board.mate?.instructionsVersion, MateUpdates.currentVersion)
    }

    func testMateAndMinionUseTheBoardsModels() async throws {
        let (store, id) = t3Board()
        var b = try XCTUnwrap(store.board(id))
        let big = T3ModelChoice(provider: "claudeAgent", model: "big"), small = T3ModelChoice(provider: "codex", model: "small")
        b.models = BoardModels(mate: big, minion: small)
        store.updateBoard(b)
        let starts = Starts()
        _ = try await MateSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertEqual(starts.calls.map(\.model), [small, big])
    }

    func testAnExistingMinionIsKept() async throws {
        let (store, id) = t3Board()
        store.setMinion(MateLink(threadID: "n-0"), for: id)
        let starts = Starts()
        _ = try await MateSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertEqual(starts.calls.count, 1)
        XCTAssertEqual(store.board(id)?.minion?.threadID, "n-0")
        XCTAssertEqual(store.board(id)?.mate?.threadID, "t-1")
    }

    func testMinionFailureStillStartsTheMateAlone() async throws {
        let (store, id) = t3Board()
        let starts = Starts()
        starts.failTitles = [MateSession.minionMarker]
        let r = try await MateSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertNotNil(r.minionError)
        XCTAssertNil(store.board(id)?.minion)
        XCTAssertEqual(store.board(id)?.mate?.threadID, "t-1")
        XCTAssertFalse(starts.calls[0].prompt.contains("You and your minion"))
    }

    func testMateFailureKeepsTheMinion() async {
        let (store, id) = t3Board()
        let starts = Starts()
        starts.failTitles = ["mate]"]
        do {
            _ = try await MateSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
            XCTFail("The mate's failure is thrown")
        } catch {}
        XCTAssertEqual(store.board(id)?.minion?.threadID, "t-1")
        XCTAssertNil(store.board(id)?.mate)
    }
}
