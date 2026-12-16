import XCTest
import SwiftUI
@testable import Clawban

/// ⌘+ makes text bigger by laying it out at a bigger point size (sharp, clicks land where it's drawn), not by
/// drawing the window scaled up: the content keeps the window's own size.
@MainActor
final class UIZoomLayoutTests: XCTestCase {
    override func tearDown() { UserDefaults.standard.removeObject(forKey: UIZoom.key) }

    private func fittingSize<V: View>(zoom: Double, _ view: V) -> CGSize {
        UserDefaults.standard.set(zoom, forKey: UIZoom.key)
        let host = NSHostingView(rootView: UIZoomContainer { view.fixedSize() })
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testTextGrowsWithTheZoom() {
        for text in [AnyView(Text("Board name").uiFont(size: 13)), AnyView(Text("PLA-1946").uiFont(.caption))] {
            let one = fittingSize(zoom: 1, text)
            let bigger = fittingSize(zoom: 1.5, text)
            XCTAssertEqual(bigger.width / one.width, 1.5, accuracy: 0.15)
            XCTAssertEqual(bigger.height / one.height, 1.5, accuracy: 0.2)
        }
    }

    func testTransformStillApplies() {
        let plain = fittingSize(zoom: 1.5, Text("1111").uiFont(size: 13))
        let bold = fittingSize(zoom: 1.5, Text("1111").uiFont(size: 13) { $0.weight(.black) })
        XCTAssertGreaterThan(bold.width, plain.width)
    }

    func testContentKeepsTheWindowSize() {
        final class Box { var size = CGSize.zero }
        let box = Box()
        UserDefaults.standard.set(1.5, forKey: UIZoom.key)
        let host = NSHostingView(rootView: UIZoomContainer {
            GeometryReader { g in Color.clear.onAppear { box.size = g.size } }
        })
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 800), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(box.size.width, 1000, accuracy: 1)
    }
}
