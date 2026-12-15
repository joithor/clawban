import SwiftUI

extension EnvironmentValues {
    /// The pointer is over the enclosing card or column header. Set by `CardChrome` and `HoverScope`,
    /// so only views that read it re-render as the pointer crosses the board.
    @Entry var rowHovered = false
}

/// Tells the views inside that the pointer is over them (`rowHovered`), without re-evaluating the parent.
struct HoverScope: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .environment(\.rowHovered, hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// A pencil that only shows while its `HoverScope` is hovered. It keeps its room, so nothing shifts.
struct HoverPencil: View {
    @Environment(\.rowHovered) private var hovered
    var help: String
    var action: () -> Void

    var body: some View {
        HeaderIconButton(symbol: "pencil", help: help, action: action)
            .accessibilityLabel(help)
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
    }
}

/// A name being edited in place. Return, a click elsewhere or losing focus saves; Esc cancels.
struct InlineNameField: View {
    var placeholder: String
    var lines: Int
    /// Called once: with the new name, or nil when it was cancelled or left as it was (so an untouched draft never
    /// overwrites a name that synced in meanwhile).
    var onEnd: (String?) -> Void

    @State private var draft: String
    @State private var original: String
    @State private var ended = false
    @FocusState private var focused: Bool

    init(placeholder: String, name: String, lines: Int = 1, onEnd: @escaping (String?) -> Void) {
        self.placeholder = placeholder
        self.lines = lines
        self.onEnd = onEnd
        _draft = State(initialValue: name)
        _original = State(initialValue: name)
    }

    var body: some View {
        TextField(placeholder, text: $draft, axis: lines > 1 ? .vertical : .horizontal)
            .textFieldStyle(.plain)
            .lineLimit(1...lines)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(Theme.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.accent.opacity(0.7), lineWidth: 1))
            .background(OutsideClick { end(save: true) })
            .background(CancelWhenInactive { end(save: true) })
            .focused($focused)
            .onAppear { focused = true }
            .onSubmit { end(save: true) }
            .onExitCommand { end(save: false) }
            .onChange(of: focused) { _, now in if !now { end(save: true) } }
            .onDisappear { end(save: true) }
    }

    private func end(save: Bool) {
        guard !ended else { return }
        ended = true
        onEnd(save && draft != original ? draft : nil)
    }
}

/// Calls `action` on a mouse-down anywhere outside this view. Clicking a board's background or another card
/// doesn't take focus from a text field by itself. The click still does what it normally does.
private struct OutsideClick: NSViewRepresentable {
    var action: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.action = action }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let inside = event.window === self.window
                        && self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                    if !inside { self.action() }
                }
                return event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
