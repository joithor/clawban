import AppKit
import SwiftUI
import XCTest
@testable import Clawban

/// The mate panel beside the board: the board makes room at once on open and takes it back only after the panel
/// has slid out, and the panel fills the height at the board's saved width.
@MainActor
final class MatePanelColumnTests: XCTestCase {
    private var dir: URL!
    private var window: NSWindow!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("column-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: end) }
    }

    private func mount(_ view: some View) {
        window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1200, height: 700), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: 1200, height: 700))
        window.orderFrontRegardless()
        spin(0.6)
    }

    /// The board canvas runs in its own hosting view, nested in the window's.
    private func canvasWidth() throws -> CGFloat {
        func nested(_ v: NSView) -> [NSView] {
            v.subviews.flatMap { [$0] + nested($0) }.filter { String(describing: type(of: $0)).contains("HostingView<") }
        }
        return try XCTUnwrap(nested(try XCTUnwrap(window.contentView)).map(\.frame.width).max())
    }

    func testBoardNarrowsOnOpenAndWidensAfterTheSlide() throws {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let board = store.addBoard(Board(name: "Room", columns: Board.projectColumns()))
        store.selectedBoardID = board.id
        store.setMatePanelWidth(400, for: board.id)
        let agents = AgentMonitor(store: store)
        mount(BoardView(board: board, editingBoard: .constant(nil))
            .environment(store).environment(agents).environment(LinearSync(store: store)).environment(ThemeStore.shared))
        XCTAssertEqual(try canvasWidth(), 1200, accuracy: 1)

        withAnimation(Theme.springy) { store.matePanelOpen = true }
        spin(0.1)
        XCTAssertEqual(try canvasWidth(), 799, accuracy: 1, "narrows at once, by the panel and its divider")
        spin(1)
        XCTAssertEqual(try canvasWidth(), 799, accuracy: 1)
        withAnimation(Theme.springy) { store.matePanelOpen = false }
        spin(0.15)
        XCTAssertEqual(try canvasWidth(), 799, accuracy: 1, "keeps the room while the panel slides out")
        spin(1)
        XCTAssertEqual(try canvasWidth(), 1200, accuracy: 1)
    }

    func testColumnFillsTheHeightAtItsSavedWidth() {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let board = store.addBoard(Board(name: "Room", columns: Board.projectColumns()))
        store.setMatePanelWidth(400, for: board.id)
        let layout = CardPanelLayout()
        layout.safe = CGRect(x: 0, y: 0, width: 1200, height: 700)
        var size = CGSize.zero
        mount(Color.clear.overlay(alignment: .trailing) {
            MatePanelColumn(board: board, editingBoard: .constant(nil), layout: layout)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        }
        .environment(store).environment(AgentMonitor(store: store)).environment(ThemeStore.shared))
        XCTAssertEqual(size.width, 401, accuracy: 1)
        XCTAssertEqual(size.height, 700, accuracy: 1)
    }
}
