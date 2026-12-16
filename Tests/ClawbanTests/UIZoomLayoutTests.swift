import XCTest
import SwiftUI
@testable import Clawban

/// ⌘+ must make things bigger on screen: the content lays out in `window / zoom` and is drawn back up to fill the
/// window, and clicks still land on what's drawn there.
/// An AppKit-backed control (like the composer or a web view) that counts mouse-downs.
private struct ClickCatcher: NSViewRepresentable {
    var onDown: () -> Void
    final class V: NSView {
        var onDown: () -> Void = {}
        override func mouseDown(with event: NSEvent) { onDown() }
    }
    func makeNSView(context: Context) -> V { let v = V(); v.onDown = onDown; return v }
    func updateNSView(_ v: V, context: Context) { v.onDown = onDown }
}

@MainActor
final class UIZoomLayoutTests: XCTestCase {
    final class Box { var size = CGSize.zero; var clicks = 0 }

    private func mount(zoom: Double, _ box: Box, native: Bool = false) -> NSWindow {
        UserDefaults.standard.set(zoom, forKey: UIZoom.key)
        let host = NSHostingView(rootView: UIZoomContainer {
            GeometryReader { g in
                ZStack(alignment: .bottomTrailing) {
                    Color.clear
                    if native { ClickCatcher { box.clicks += 1 }.frame(width: 60, height: 30) }
                    else { Button("x") { box.clicks += 1 }.frame(width: 60, height: 30) }
                }
                .frame(width: g.size.width, height: g.size.height)
                .onAppear { box.size = g.size }
                .onChange(of: g.size) { _, s in box.size = s }
            }
        })
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        return window
    }

    override func tearDown() { UserDefaults.standard.removeObject(forKey: UIZoom.key) }

    func testZoomLaysContentOutSmallerSoItFillsTheWindow() {
        let box = Box()
        let window = mount(zoom: 1.5, box)
        defer { window.orderOut(nil) }
        XCTAssertEqual(box.size.width, 1000 / 1.5, accuracy: 2)
        XCTAssertEqual(box.size.height, (window.contentView?.frame.height ?? 0) / 1.5, accuracy: 2)
    }

    private func click(zoom: Double, native: Bool = false) throws -> Int {
        let box = Box()
        let window = mount(zoom: zoom, box, native: native)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        // The button is in the bottom-right corner of the zoomed layout, which is the window's bottom-right corner.
        let p = NSPoint(x: content.frame.width - 30 * zoom, y: 15 * zoom)
        if native {
            // AppKit-backed controls (composer, web views): hit-testing at the drawn position must find the view.
            let hit = content.hitTest(try XCTUnwrap(content.superview).convert(p, from: nil))
            return hit is ClickCatcher.V ? 1 : 0
        }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return box.clicks
    }

    func testClickAtNormalSize() throws { XCTAssertEqual(try click(zoom: 1), 1) }
    func testClickLandsOnTheButtonWhereItIsDrawnWhenZoomed() throws { XCTAssertEqual(try click(zoom: 1.5), 1) }
    func testClickOnAnAppKitControlAtNormalSize() throws { XCTAssertEqual(try click(zoom: 1, native: true), 1) }
    func testClickLandsOnAnAppKitControlWhenZoomed() throws { XCTAssertEqual(try click(zoom: 1.5, native: true), 1) }
}
