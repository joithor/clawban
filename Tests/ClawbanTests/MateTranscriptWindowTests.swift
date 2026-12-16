import AppKit
import OSLog
import SwiftUI
import XCTest
@testable import Clawban

private func tool(_ i: Int, canvas: String? = nil) -> TranscriptItem {
    TranscriptItem(id: "i\(i)", ordinal: i, status: .completed, streaming: false, updatedAt: "",
                   kind: .tool(TranscriptTool(kind: .mcp, summary: canvas == nil ? "Ran `step \(i)`" : "Called clawban_canvas_publish",
                                              output: canvas.map { "Published. Canvas id: \($0)" })))
}

private func message(_ i: Int, lines: Int) -> TranscriptItem {
    TranscriptItem(id: "i\(i)", ordinal: i, status: .completed, streaming: false, updatedAt: "",
                   kind: .message(isUser: false, text: Array(repeating: "Line of item \(i).", count: lines).joined(separator: "\n\n"),
                                  images: [], fromAgent: false))
}

final class MateTranscriptWindowTests: XCTestCase {
    private func items(_ n: Int) -> [TranscriptItem] { (0..<n).map { tool($0) } }

    func testShortThreadShowsEverything() {
        let w = TranscriptWindow()
        XCTAssertEqual(w.start(in: []), 0)
        XCTAssertEqual(w.start(in: items(1)), 0)
        XCTAssertEqual(w.start(in: items(TranscriptWindow.step)), 0)
    }

    func testLongThreadShowsTailAndSlides() {
        let w = TranscriptWindow()
        XCTAssertEqual(w.start(in: items(121)), 1)
        XCTAssertEqual(w.start(in: items(1200)), 1080)
    }

    func testShowEarlierExpandsUntilNothingIsHidden() {
        var w = TranscriptWindow()
        let all = items(300)
        XCTAssertEqual(w.showEarlier(in: all), "i180", "the item that was first")
        XCTAssertEqual(w.start(in: all), 60)
        XCTAssertEqual(w.showEarlier(in: all), "i60")
        XCTAssertEqual(w.start(in: all), 0)
        XCTAssertNil(w.showEarlier(in: all))
        XCTAssertEqual(TranscriptWindow().start(in: all), 180, "a new thread's window starts over")
    }

    func testHeldWindowKeepsItsFirstItemWhileTheThreadGrows() {
        var w = TranscriptWindow()
        w.hold(in: items(200))
        XCTAssertEqual(w.start(in: items(200)), 80)
        XCTAssertEqual(w.start(in: items(500)), 80)
        w.release()
        XCTAssertEqual(w.start(in: items(500)), 380)
        // The held item is gone (the transcript was replaced): back to the tail.
        w.hold(in: items(200))
        XCTAssertEqual(w.start(in: (1000..<1300).map { tool($0) }), 180)
        w.hold(in: [])
        XCTAssertNil(w.heldID)
    }

    func testOnlyScrollingUnpins() {
        typealias Pin = TranscriptScrollPin
        let bottom = Pin.Sample(offset: 3200, content: 4000, container: 800)
        let scrolledUp = Pin.Sample(offset: 2000, content: 4000, container: 800)
        let cardAdded = Pin.Sample(offset: 3200, content: 4400, container: 800)
        let trayOpened = Pin.Sample(offset: 3200, content: 4000, container: 600)
        XCTAssertEqual(Pin.change(pinned: true, from: bottom, to: scrolledUp), .unpin)
        XCTAssertEqual(Pin.change(pinned: true, from: bottom, to: cardAdded), .follow)
        XCTAssertEqual(Pin.change(pinned: true, from: bottom, to: trayOpened), .follow)
        XCTAssertEqual(Pin.change(pinned: true, from: cardAdded, to: Pin.Sample(offset: 3600, content: 4400, container: 800)), .none)
        XCTAssertEqual(Pin.change(pinned: false, from: scrolledUp, to: Pin.Sample(offset: 2000, content: 4400, container: 800)), .none)
        XCTAssertEqual(Pin.change(pinned: false, from: scrolledUp, to: bottom), .pin)
    }
}

/// The real chat view in a window, with the mix that froze the app: short tool rows between tall web cards.
@MainActor
final class MateTranscriptLayoutTests: XCTestCase {
    private var dir: URL!
    private var window: NSWindow!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// Mixed heights: mostly 26-pt tool rows, some long messages, and 340-pt canvas cards (web views).
    private func mixed(_ range: Range<Int>) -> [TranscriptItem] {
        range.map { i in
            switch i % 20 {
            case 5: message(i, lines: 12)
            case 10: tool(i, canvas: "cv-\(i)")
            case 15: message(i, lines: 2)
            default: tool(i)
            }
        }
    }

    private struct Host: View {
        var model: Model
        var body: some View { MateConversation(board: model.board, chat: model.chat) }
    }
    @Observable final class Model {
        var board: Board
        var chat: MateChat
        init(board: Board, chat: MateChat) { self.board = board; self.chat = chat }
    }

    private func mount(_ items: [TranscriptItem]) throws -> (Model, NSScrollView) {
        let store = AppStore(fileURL: dir.appendingPathComponent("store.json"))
        let empty = store.addBoard(Board(name: "Freeze", columns: Board.projectColumns()))
        for i in stride(from: 10, to: 400, by: 20) {
            try store.publishCanvas(boardID: empty.id, id: "cv-\(i)", title: "Canvas \(i)",
                                    html: "<h1>Canvas \(i)</h1>", queries: nil)
        }
        let board = try XCTUnwrap(store.board(empty.id))
        let chat = MateChat(threadID: "t-\(UUID())")
        chat.load(items)
        let model = Model(board: board, chat: chat)
        let view = Host(model: model)
            .environment(store).environment(AgentMonitor(store: store)).environment(ThemeStore.shared)
        window = NSWindow.forTest(NSRect(x: 40, y: 40, width: 420, height: 700))
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        // Wait for the transcript to be built and its height to settle, not a fixed time: on a busy machine (the CI
        // runner is also someone's Mac) the first layout can take well over a second.
        var found: NSScrollView?
        var lastHeight: CGFloat = -1, steady = 0
        let deadline = Date().addingTimeInterval(5)
        spin(0.3)
        while Date() < deadline, steady < 3 {
            spin(0.1)
            guard let t = transcript() else { continue }
            let height = t.documentView?.frame.height ?? 0
            steady = height == lastHeight ? steady + 1 : 0
            lastHeight = height
            found = t
        }
        return (model, try XCTUnwrap(found, "the transcript's scroll view never appeared"))
    }

    /// The transcript's scroll view: the tallest one (the composer has its own).
    private func transcript() -> NSScrollView? {
        func all(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(all) }
        return window.contentView.flatMap { all($0).max { $0.frame.height < $1.frame.height } }
    }

    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: end) }
    }

    /// Distance from the viewport's bottom to the content's bottom.
    private func gap(_ s: NSScrollView) -> CGFloat {
        (s.documentView?.frame.height ?? 0) - s.contentView.bounds.maxY
    }

    /// Moves the clip view inside a live scroll, as a trackpad does. The live-scroll notifications matter: without
    /// them SwiftUI can put its own offset back on the next content change. Synthetic wheel events don't work, since
    /// they're dropped when the window isn't visible (a locked Mac).
    private func scroll(_ s: NSScrollView, to y: CGFloat) {
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        s.contentView.scroll(to: NSPoint(x: 0, y: y))
        s.reflectScrolledClipView(s.contentView)
        center.post(name: NSScrollView.didLiveScrollNotification, object: s)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: s)
        spin(0.2)
    }

    /// CPU share of the main thread while nothing changes. The freeze ran at 100%.
    private func idleCPU() -> Double {
        func cpu() -> Double { var t = timespec(); clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t); return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }
        spin(0.5)
        let before = cpu()
        spin(1)
        return cpu() - before
    }

    /// The freeze was a loop that kept updating with nothing changing, so this watches an idle stretch: high CPU or
    /// "multiple times per frame" warnings while idle. Warnings from the updates just before don't count: on a busy
    /// machine a burst of loads can land several in one frame and log one, which isn't the freeze.
    private func assertQuiet(_ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        spin(0.3)
        let idleFrom = Date()
        XCTAssertLessThan(idleCPU(), 0.4, "main thread keeps working while \(what)", file: file, line: line)
        let log = try OSLogStore(scope: .currentProcessIdentifier)
        // `position(date:)` is only a starting hint and can return earlier entries, so filter by date too.
        let warnings = try log.getEntries(at: log.position(date: idleFrom))
            .filter { $0.date >= idleFrom }
            .map(\.composedMessage).filter { $0.contains("tried to update multiple times per frame") }
        XCTAssertEqual(warnings, [], file: file, line: line)
    }

    func testOpensAtBottomAndFollowsNewItems() throws {
        let (model, s) = try mount(mixed(0..<240))
        XCTAssertGreaterThan(s.documentView?.frame.height ?? 0, 2000)
        XCTAssertEqual(gap(s), 0, accuracy: 2, "opens at the bottom")

        var items = model.chat.items
        for i in 240..<262 {
            items += mixed(i..<(i + 1))
            model.chat.load(items)
            spin(0.03)
        }
        // The last message streams in, growing by more than the pin's tolerance at once.
        for lines in [1, 8, 20, 40] {
            items[items.count - 1] = message(261, lines: lines)
            model.chat.load(items)
            spin(0.15)
            XCTAssertEqual(gap(s), 0, accuracy: 2, "follows \(lines) streamed lines")
        }
        try assertQuiet("pinned")
    }

    func testOpensAtBottomWhenItemsLoadLater() throws {
        let (model, s) = try mount([])
        model.chat.load(mixed(0..<240))
        spin(0.4)
        XCTAssertEqual(gap(s), 0, accuracy: 2)
    }

    func testScrolledUpStaysPutWhileItemsArrive() throws {
        let (model, s) = try mount(mixed(0..<240))
        scroll(s, to: 900)
        let height = s.documentView?.frame.height ?? 0
        var items = model.chat.items
        for i in 240..<262 {
            items += mixed(i..<(i + 1))
            model.chat.load(items)
            spin(0.03)
        }
        spin(0.2)
        XCTAssertEqual(s.contentView.bounds.minY, 900, accuracy: 1)
        XCTAssertGreaterThan(s.documentView?.frame.height ?? 0, height + 500, "the new items are below, none dropped above")
        try assertQuiet("scrolled up")

        // Back at the bottom it follows again.
        scroll(s, to: (s.documentView?.frame.height ?? 0) - s.contentView.bounds.height)
        spin(0.3)
        model.chat.load(items + [message(262, lines: 20)])
        spin(0.3)
        XCTAssertEqual(gap(s), 0, accuracy: 2)
    }

    func testShowEarlierKeepsThePlaceAndAnotherThreadStartsOver() throws {
        let (model, s) = try mount(mixed(0..<400))
        scroll(s, to: 0)
        let before = s.documentView?.frame.height ?? 0
        // The button is the first row, under the stack's 12-pt padding.
        click(NSPoint(x: s.contentView.bounds.midX, y: 22), in: s)
        spin(0.5)
        let added = (s.documentView?.frame.height ?? 0) - before
        XCTAssertGreaterThan(added, 1000, "earlier items were built")
        // What was first is now at the top of the viewport, not the bottom and not the new top. It sat 12 pt of
        // padding plus the button's row down.
        XCTAssertEqual(s.contentView.bounds.minY, added + 42, accuracy: 12)
        try assertQuiet("showing earlier items")

        let other = MateChat(threadID: "t-\(UUID())")
        other.load(mixed(0..<400))
        model.chat = other
        spin(0.5)
        XCTAssertEqual(s.documentView?.frame.height ?? 0, before, accuracy: 2, "default window again")
        XCTAssertEqual(gap(s), 0, accuracy: 2)
    }

    private func click(_ p: NSPoint, in s: NSScrollView) {
        guard let doc = s.documentView else { return XCTFail("no document") }
        let at = doc.convert(doc.isFlipped ? p : NSPoint(x: p.x, y: doc.bounds.height - p.y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(e)
            spin(0.05)
        }
    }
}
