import XCTest
@testable import Clawban

@MainActor
final class MatePanelStateTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        suiteName = "clawban-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("panels-\(UUID()).json")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private func makeStore() -> AppStore { AppStore(fileURL: fileURL, panelDefaults: defaults) }

    func testNewBoardStartsClosedOnChatAtTheDefaultWidth() {
        let store = makeStore()
        let board = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        XCTAssertEqual(store.matePanel(for: board.id), MatePanelState())
        XCTAssertEqual(store.matePanelWidth(for: board.id), PanelWidth.mate.ideal)
    }

    func testTabAndWidthArePerBoard() {
        let store = makeStore()
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        let two = store.addBoard(Board(name: "Two", columns: Board.personalColumns()))
        store.openMatePanel(for: one.id, tab: .canvas)
        store.setMatePanelWidth(520, for: one.id)
        store.updateMatePanel(for: two.id) { $0.tab = .minion }

        XCTAssertEqual(store.matePanel(for: one.id), MatePanelState(isOpen: true, tab: .canvas, width: 520))
        XCTAssertEqual(store.matePanel(for: two.id), MatePanelState(isOpen: false, tab: .minion, width: nil))
        XCTAssertEqual(store.matePanelWidth(for: two.id), PanelWidth.mate.ideal)

        store.selectedBoardID = one.id
        XCTAssertTrue(store.matePanelOpen)
        store.selectedBoardID = two.id
        XCTAssertFalse(store.matePanelOpen)
        store.matePanelOpen = true
        XCTAssertTrue(store.matePanel(for: two.id).isOpen)
        XCTAssertEqual(store.matePanel(for: two.id).tab, .minion, "Opening keeps the board's tab")
    }

    func testWidthIsClampedToThePanelLimits() {
        let store = makeStore()
        let board = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        store.setMatePanelWidth(5000, for: board.id)
        XCTAssertEqual(store.matePanelWidth(for: board.id), PanelWidth.mate.max)
        store.setMatePanelWidth(10, for: board.id)
        XCTAssertEqual(store.matePanelWidth(for: board.id), PanelWidth.mate.min)
    }

    func testTheOldSharedWidthIsTheDefaultForBoardsWithoutOne() {
        PanelWidth.mate.save(450, in: defaults)
        let store = makeStore()
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        let two = store.addBoard(Board(name: "Two", columns: Board.personalColumns()))
        store.setMatePanelWidth(600, for: one.id)
        XCTAssertEqual(store.matePanelWidth(for: one.id), 600)
        XCTAssertEqual(store.matePanelWidth(for: two.id), 450)
    }

    func testStateSurvivesRelaunch() {
        let store = makeStore()
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        let two = store.addBoard(Board(name: "Two", columns: Board.personalColumns()))
        store.openMatePanel(for: one.id, tab: .minion)
        store.setMatePanelWidth(480, for: one.id)
        store.updateMatePanel(for: two.id) { $0.tab = .canvas }

        let reopened = makeStore()
        XCTAssertEqual(reopened.matePanel(for: one.id), MatePanelState(isOpen: true, tab: .minion, width: 480))
        XCTAssertEqual(reopened.matePanel(for: two.id), MatePanelState(isOpen: false, tab: .canvas, width: nil))
    }

    func testDeletingABoardForgetsItsPanel() {
        let store = makeStore()
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        store.openMatePanel(for: one.id, tab: .chat)
        store.deleteBoard(one.id)
        XCTAssertEqual(store.matePanel(for: one.id), MatePanelState())
        XCTAssertNil(defaults.data(forKey: MatePanelStates.key), "Nothing left to save")
    }

    func testSavingLeavesOutDefaultStatesAndLoadingSkipsBadIDs() throws {
        let id = UUID()
        MatePanelStates.save([id: MatePanelState(isOpen: true), UUID(): MatePanelState()], to: defaults)
        XCTAssertEqual(MatePanelStates.load(from: defaults), [id: MatePanelState(isOpen: true)])

        let raw = try JSONEncoder().encode(["not-a-uuid": MatePanelState(isOpen: true)])
        defaults.set(raw, forKey: MatePanelStates.key)
        XCTAssertEqual(MatePanelStates.load(from: defaults), [:])

        defaults.set(Data("garbage".utf8), forKey: MatePanelStates.key)
        XCTAssertEqual(MatePanelStates.load(from: defaults), [:], "An unreadable value starts every board fresh")
    }

    func testAStoreForAnotherFileKeepsPanelsInMemoryByDefault() {
        let store = AppStore(fileURL: fileURL)
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        store.openMatePanel(for: one.id, tab: .canvas)
        XCTAssertTrue(AppStore(fileURL: fileURL).matePanels.isEmpty)
    }
}
