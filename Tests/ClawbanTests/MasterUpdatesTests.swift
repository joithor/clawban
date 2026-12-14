import XCTest
@testable import Clawban

/// Running masters and minions are told once when their instructions change.
@MainActor
final class MasterUpdatesTests: XCTestCase {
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

    private func setUp(master: MasterLink?, minion: MasterLink? = nil) -> (AppStore, AgentMonitor, UUID, Clock, Sink) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        store.setMaster(master, for: b.id)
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

    func testOldMasterIsToldOnceThenMarkedCurrent() async {
        let (store, monitor, id, clock, sink) = setUp(master: MasterLink(threadID: "m-1"))
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(sink.sent.first?.0, "m-1")
        let text = sink.sent.first?.1 ?? ""
        XCTAssertTrue(text.hasPrefix("[Clawban] Your instructions as this board's master have been updated."))
        XCTAssertTrue(text.contains("html_render"))
        XCTAssertTrue(text.contains("clawban_canvas_publish"))
        XCTAssertFalse(text.contains("clawban_tell_minion"), "No minion on this board")
        XCTAssertTrue(text.contains("Reply in one line to confirm."))
        XCTAssertEqual(store.board(id)?.master?.instructionsVersion, MasterUpdates.currentVersion)

        clock.now += AgentMonitor.instructionRetry + 60
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1, "Never sent twice for the same version")
    }

    func testCurrentMasterGetsNothing() async {
        let link = MasterLink(threadID: "m-1", instructionsVersion: MasterUpdates.currentVersion)
        let (_, monitor, _, _, sink) = setUp(master: link)
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty)
    }

    func testMinionGetsOnlyItsEntriesAndMasterGetsTheSplit() async {
        let (store, monitor, id, _, sink) = setUp(master: MasterLink(threadID: "m-1"), minion: MasterLink(threadID: "n-1"))
        await monitor.sendInstructionUpdates()
        let byThread = Dictionary(uniqueKeysWithValues: sink.sent.map { ($0.0, $0.1) })
        XCTAssertEqual(byThread.count, 2)
        let minion = byThread["n-1"] ?? ""
        XCTAssertTrue(minion.contains("this board's minion"))
        XCTAssertTrue(minion.contains("clawban_canvas_publish"))
        XCTAssertFalse(minion.contains("html_render"), "The minion doesn't talk to the user")
        XCTAssertFalse(minion.contains("You and your minion"))
        let master = byThread["m-1"] ?? ""
        XCTAssertTrue(master.contains("html_render"))
        XCTAssertTrue(master.contains("You and your minion"))
        XCTAssertTrue(master.contains("clawban_tell_minion"))
        XCTAssertEqual(store.board(id)?.master?.instructionsVersion, MasterUpdates.currentVersion)
        XCTAssertEqual(store.board(id)?.minion?.instructionsVersion, MasterUpdates.currentVersion)
    }

    func testRolesAndPendingEntries() {
        var board = Board(name: "B", columns: Board.personalColumns())
        board.master = MasterLink(threadID: "m")
        XCTAssertEqual(MasterUpdates.role(of: "m", on: board), .master)
        XCTAssertNil(MasterUpdates.role(of: "x", on: board))
        XCTAssertEqual(MasterUpdates.pending(since: nil, board: board, role: .master).count, 7, "v1 draw + canvas, v2 events, v3 subtasks, v4 draw, v6 sketch, v7 multi-step")
        board.minion = MasterLink(threadID: "n")
        XCTAssertEqual(MasterUpdates.role(of: "m", on: board), .masterWithMinion)
        XCTAssertEqual(MasterUpdates.role(of: "n", on: board), .minion)
        XCTAssertEqual(MasterUpdates.pending(since: nil, board: board, role: .masterWithMinion).count, 7)
        XCTAssertEqual(MasterUpdates.pending(since: nil, board: board, role: .minion).count, 7, "v1 canvas, v2 events, v3 subtasks, v4 inbox, v5 writing, v6 sketch, v7 multi-step")
        XCTAssertTrue(MasterUpdates.pending(since: MasterUpdates.currentVersion, board: board, role: .master).isEmpty)
        XCTAssertNil(MasterUpdates.message(since: MasterUpdates.currentVersion, board: board, role: .master))
    }

    func testFailedSendKeepsTheVersionAndRetriesLater() async {
        let (store, monitor, id, clock, sink) = setUp(master: MasterLink(threadID: "m-1"))
        sink.fail = true
        await monitor.sendInstructionUpdates()
        XCTAssertNil(store.board(id)?.master?.instructionsVersion)
        sink.fail = false
        clock.now += 61
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty, "No retry before the cooldown")
        clock.now += AgentMonitor.instructionRetry
        await monitor.sendInstructionUpdates()
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(store.board(id)?.master?.instructionsVersion, MasterUpdates.currentVersion)
    }

    func testNothingIsSentWhenThreadsCantBeMessaged() async {
        let (store, monitor, id, _, sink) = setUp(master: MasterLink(threadID: "m-1"))
        monitor.canMessageThreads = { false }
        await monitor.sendInstructionUpdates()
        XCTAssertTrue(sink.sent.isEmpty)
        XCTAssertNil(store.board(id)?.master?.instructionsVersion)
    }

    func testLinkRefreshKeepsTheVersionButANewThreadDoesNot() {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let b = store.addBoard(Board(name: "Eng", columns: Board.personalColumns()))
        store.setMaster(MasterLink(threadID: "m-1", instructionsVersion: 1), for: b.id)
        store.setMaster(MasterLink(threadID: "m-1", link: "t3://thread/m-1", startedAt: .now), for: b.id)
        XCTAssertEqual(store.board(b.id)?.master?.instructionsVersion, 1)
        XCTAssertEqual(store.board(b.id)?.master?.link, "t3://thread/m-1")
        store.setMaster(MasterLink(threadID: "m-2"), for: b.id)
        XCTAssertNil(store.board(b.id)?.master?.instructionsVersion)
        store.setMinion(MasterLink(threadID: "n-1", instructionsVersion: 1), for: b.id)
        store.setMinion(MasterLink(threadID: "n-1", link: "x"), for: b.id)
        XCTAssertEqual(store.board(b.id)?.minion?.instructionsVersion, 1)
        store.setInstructionsVersion(5, threadID: "other", boardID: b.id)
        XCTAssertEqual(store.board(b.id)?.minion?.instructionsVersion, 1, "Only the board's own threads")
    }

    func testOlderLinkJSONDecodesWithoutAVersion() throws {
        let json = #"{"threadID":"m-1","link":"t3://x","startedAt":700000000}"#
        let link = try JSONDecoder().decode(MasterLink.self, from: Data(json.utf8))
        XCTAssertEqual(link.threadID, "m-1")
        XCTAssertNil(link.instructionsVersion)
        let again = try JSONDecoder().decode(MasterLink.self, from: JSONEncoder().encode(MasterLink(threadID: "a", instructionsVersion: 1)))
        XCTAssertEqual(again.instructionsVersion, 1)
    }

    // MARK: Start master + minion

    final class Starts { var calls: [(title: String, prompt: String)] = []; var failTitles: [String] = [] }

    private func starter(_ starts: Starts) -> MasterSession.ThreadStarter {
        { _, title, prompt in
            if starts.failTitles.contains(where: { title.contains($0) }) { throw SendFailed() }
            starts.calls.append((title, prompt))
            return (id: "t-\(starts.calls.count)", link: nil)
        }
    }

    private func t3Board() -> (AppStore, UUID) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        var b = Board(name: "Eng", columns: Board.personalColumns())
        b.t3 = T3Link(projectID: "p-1", projectTitle: "repo", workspaceRoot: "/nonexistent/repo")
        return (store, store.addBoard(b).id)
    }

    func testStartingAMasterStartsTheMinionFirst() async throws {
        let (store, id) = t3Board()
        let starts = Starts()
        let r = try await MasterSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertNil(r.minionError)
        XCTAssertEqual(starts.calls.count, 2)
        XCTAssertTrue(starts.calls[0].title.hasPrefix(MasterSession.minionMarker))
        XCTAssertTrue(starts.calls[0].prompt.contains("You are the **minion**"))
        XCTAssertTrue(starts.calls[1].prompt.contains("You and your minion"), "The master's prompt knows the minion")
        let board = try XCTUnwrap(store.board(id))
        XCTAssertEqual(board.minion?.threadID, "t-1")
        XCTAssertEqual(board.master?.threadID, "t-2")
        XCTAssertEqual(board.minion?.instructionsVersion, MasterUpdates.currentVersion)
        XCTAssertEqual(board.master?.instructionsVersion, MasterUpdates.currentVersion)
    }

    func testAnExistingMinionIsKept() async throws {
        let (store, id) = t3Board()
        store.setMinion(MasterLink(threadID: "n-0"), for: id)
        let starts = Starts()
        _ = try await MasterSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertEqual(starts.calls.count, 1)
        XCTAssertEqual(store.board(id)?.minion?.threadID, "n-0")
        XCTAssertEqual(store.board(id)?.master?.threadID, "t-1")
    }

    func testMinionFailureStillStartsTheMasterAlone() async throws {
        let (store, id) = t3Board()
        let starts = Starts()
        starts.failTitles = [MasterSession.minionMarker]
        let r = try await MasterSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
        XCTAssertNotNil(r.minionError)
        XCTAssertNil(store.board(id)?.minion)
        XCTAssertEqual(store.board(id)?.master?.threadID, "t-1")
        XCTAssertFalse(starts.calls[0].prompt.contains("You and your minion"))
    }

    func testMasterFailureKeepsTheMinion() async {
        let (store, id) = t3Board()
        let starts = Starts()
        starts.failTitles = ["master]"]
        do {
            _ = try await MasterSession.startWithMinion(boardID: id, store: store, startThread: starter(starts))
            XCTFail("The master's failure is thrown")
        } catch {}
        XCTAssertEqual(store.board(id)?.minion?.threadID, "t-1")
        XCTAssertNil(store.board(id)?.master)
    }
}
