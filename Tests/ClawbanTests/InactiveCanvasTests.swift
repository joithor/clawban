import SwiftUI
import XCTest
@testable import Clawban

@MainActor
final class InactiveCanvasTests: XCTestCase {
    private func store() -> AppStore {
        AppStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("clawban-test-\(UUID().uuidString).json"))
    }

    private func canvas(_ store: AppStore, board: Board, active: Bool) -> BoardCanvas {
        BoardCanvas(board: board, drag: BoardDragController(), search: "", showDone: true,
                    isActive: active, addRequest: .constant(nil), onImport: { _ in }, onNewSession: { _ in }, onImportSession: { _ in })
    }

    func testOnlySelectedCanvasIsActive() {
        var alive = AliveBoards()
        let a = UUID(), b = UUID(), c = UUID()
        alive.visit(a); alive.visit(b); alive.visit(c)
        let selected = b
        let active = alive.rendered(selected: selected).filter { $0 == selected }
        XCTAssertEqual(active, [b])
        XCTAssertEqual(alive.rendered(selected: selected).count, 3)
    }

    func testHiddenCanvasesAreEqualButActiveOnesNever() {
        let s = store()
        let board = s.boards[0]
        XCTAssertTrue(canvas(s, board: board, active: false) == canvas(s, board: board, active: false))
        XCTAssertFalse(canvas(s, board: board, active: true) == canvas(s, board: board, active: true))
        XCTAssertFalse(canvas(s, board: board, active: false) == canvas(s, board: board, active: true))
    }

    func testFrozenCopyKeepsDataAsOfTheCopy() {
        let s = store()
        let board = s.boards[0]
        let column = board.columns[0]
        let before = s.cards(in: board.id).count
        let frozen = AppStore(frozenCopyOf: s)
        _ = s.addCard(title: "later", boardID: board.id, columnID: column.id)
        XCTAssertEqual(s.cards(in: board.id).count, before + 1)
        XCTAssertEqual(frozen.cards(in: board.id).count, before)
    }

    func testPanelWidthsUseGivenSuite() {
        let suite = "InactiveCanvasTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        PanelWidth.master.save(555, in: d)
        XCTAssertEqual(PanelWidth.master.saved(in: d), 555)
        XCTAssertNotEqual(AppDefaults.demoSuite, "")
    }
}
