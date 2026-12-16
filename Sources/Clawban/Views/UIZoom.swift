import SwiftUI
import AppKit

/// App-wide text/UI size, like a browser's zoom: ⌘+ and ⌘− step it, ⌘0 resets. The window's content is laid out
/// at 1/scale of the window and drawn at `scale`, so every fixed point size, spacing and web view grows together.
enum UIZoom {
    static let key = "uiZoom"
    static let range: ClosedRange<Double> = 0.7...1.8
    static let step = 0.1

    static func clamped(_ z: Double) -> Double {
        guard z.isFinite else { return 1 }
        return min(range.upperBound, max(range.lowerBound, (z * 10).rounded() / 10))
    }

    static func zoomedIn(_ z: Double) -> Double { clamped(z + step) }
    static func zoomedOut(_ z: Double) -> Double { clamped(z - step) }
}

/// Wraps the window content: it's laid out in `window / zoom` and drawn `zoom` times bigger from the top-left, so it
/// fills the window again with everything (fixed point sizes, spacing, web views) grown together. SwiftUI does the
/// hit-testing through its own transform. (An earlier version shrank the window's content-view bounds instead, which
/// current macOS no longer honors for layout: the content stayed full size and showed only its top-left corner.)
struct UIZoomContainer<Content: View>: View {
    @AppStorage(UIZoom.key) private var stored = 1.0
    @ViewBuilder var content: () -> Content

    var body: some View {
        let zoom = UIZoom.clamped(stored)
        GeometryReader { g in
            content()
                .frame(width: g.size.width / zoom, height: g.size.height / zoom)
                .scaleEffect(zoom, anchor: .topLeading)
                .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        }
        // ⌘+ without Shift (the "=" key) alongside the menu's ⌘+.
        .background(Button("") { stored = UIZoom.zoomedIn(stored) }.keyboardShortcut("=", modifiers: .command).opacity(0).accessibilityHidden(true))
    }
}

/// The View menu's zoom items.
struct UIZoomCommands: Commands {
    @AppStorage(UIZoom.key) private var stored = 1.0

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("Make Text Bigger") { stored = UIZoom.zoomedIn(stored) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(UIZoom.clamped(stored) >= UIZoom.range.upperBound)
            Button("Make Text Smaller") { stored = UIZoom.zoomedOut(stored) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(UIZoom.clamped(stored) <= UIZoom.range.lowerBound)
            Button("Actual Size") { stored = 1 }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(UIZoom.clamped(stored) == 1)
        }
    }
}
