import SwiftUI
import AppKit

/// App-wide text size: ⌘+ and ⌘− step it, ⌘0 resets. Text and icons are laid out at the new size (`uiFont` and
/// `\.uiTextScale`), not drawn scaled up, so they stay sharp and clicks land where they're drawn; spacing stays put.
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

/// Wraps the window content and hands the text scale down to every `uiFont`, sheet and popover inside.
/// (An earlier version laid the content out smaller and drew it bigger with `scaleEffect`: text went blurry and
/// AppKit-backed views, the board's scroll views among them, took clicks at their unzoomed positions.)
struct UIZoomContainer<Content: View>: View {
    @AppStorage(UIZoom.key) private var stored = 1.0
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .environment(\.uiTextScale, UIZoom.clamped(stored))
            // ⌘+ without Shift (the "=" key) alongside the menu's ⌘+.
            .background(Button("") { stored = UIZoom.zoomedIn(stored) }.keyboardShortcut("=", modifiers: .command).opacity(0).accessibilityHidden(true))
    }
}

extension EnvironmentValues {
    /// The ⌘+ / ⌘− text scale; 1 is actual size.
    @Entry var uiTextScale: Double = 1
}

extension View {
    /// `.font(.system(size:weight:design:))` at the ⌘+ / ⌘− text scale. `transform` adds `.monospacedDigit()` and such.
    func uiFont(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil,
                _ transform: @escaping (Font) -> Font = { $0 }) -> some View {
        modifier(UIFontModifier(size: size, style: nil, weight: weight, design: design, transform: transform))
    }

    /// `.font(.caption)` and the other text styles at the ⌘+ / ⌘− text scale.
    func uiFont(_ style: Font.TextStyle, _ transform: @escaping (Font) -> Font = { $0 }) -> some View {
        modifier(UIFontModifier(size: UIFontModifier.pointSize(of: style), style: style, weight: nil, design: nil,
                                transform: transform))
    }
}

struct UIFontModifier: ViewModifier {
    @Environment(\.uiTextScale) private var scale
    var size: CGFloat
    var style: Font.TextStyle?
    var weight: Font.Weight?
    var design: Font.Design?
    var transform: (Font) -> Font

    func body(content: Content) -> some View {
        content.font(transform(font))
    }

    /// At actual size a text style stays the system's own font; zoomed it's the same point size times the scale.
    private var font: Font {
        if let style, scale == 1 { return .system(style) }
        return .system(size: size * scale, weight: style == .headline ? .bold : weight, design: design)
    }

    /// The macOS point size of each text style.
    static func pointSize(of style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        @unknown default: 13
        }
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
