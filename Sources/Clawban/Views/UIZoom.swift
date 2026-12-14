import SwiftUI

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

/// Lays its one child out in 1/zoom of the space it is offered and reports `zoom` times the child's size. At 1 it is
/// the identity, so the window's layout (safe areas, full-height sidebar) is untouched at 100%.
private struct ZoomLayout: Layout {
    var zoom: Double

    private func scaled(_ p: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: p.width.map { $0 / zoom }, height: p.height.map { $0 / zoom })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let s = v.sizeThatFits(scaled(proposal))
        return CGSize(width: s.width * zoom, height: s.height * zoom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width / zoom, height: bounds.height / zoom))
    }
}

/// Wraps the window content: drawn at `zoom`, laid out at 1/zoom of the window, so every fixed point size, spacing
/// and web view grows together.
struct UIZoomContainer<Content: View>: View {
    @AppStorage(UIZoom.key) private var stored = 1.0
    @ViewBuilder var content: () -> Content

    var body: some View {
        let zoom = UIZoom.clamped(stored)
        ZoomLayout(zoom: zoom) {
            content().scaleEffect(zoom, anchor: .topLeading)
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
