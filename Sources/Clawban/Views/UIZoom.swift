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

/// Zooms the window the way AppKit does natively: the content view's bounds are made 1/zoom of its frame, so
/// SwiftUI lays out in the smaller space, everything is drawn `zoom` times bigger, and AppKit converts mouse points
/// through the bounds, so buttons, text fields, menus and web views all stay clickable. (A SwiftUI `scaleEffect`
/// looked the same but left AppKit-backed controls hit-testing at their unscaled positions.)
private struct ZoomApplier: NSViewRepresentable {
    var zoom: Double

    final class Coordinator { var observer: NSObjectProtocol?; weak var view: NSView? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        context.coordinator.view = v
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let zoom = zoom
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = nsView.window, let content = window.contentView else { return }
            Self.apply(zoom, to: content)
            // Resizing the window resets the bounds ratio on some paths; re-assert it.
            if coordinator.observer == nil {
                coordinator.observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak window] _ in
                    guard let window, let content = window.contentView else { return }
                    let z = UserDefaults.standard.object(forKey: UIZoom.key) as? Double ?? 1
                    Self.apply(UIZoom.clamped(z), to: content)
                }
            }
        }
    }

    static func apply(_ zoom: Double, to content: NSView) {
        let size = NSSize(width: content.frame.width / zoom, height: content.frame.height / zoom)
        if abs(content.bounds.width - size.width) > 0.5 || abs(content.bounds.height - size.height) > 0.5 {
            content.setBoundsSize(size)
        }
    }
}

/// Wraps the window content; see `ZoomApplier`.
struct UIZoomContainer<Content: View>: View {
    @AppStorage(UIZoom.key) private var stored = 1.0
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .background(ZoomApplier(zoom: UIZoom.clamped(stored)))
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
