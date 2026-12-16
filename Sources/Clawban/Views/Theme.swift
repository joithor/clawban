import SwiftUI

/// Dynamic palette backed by `ThemeStore.shared` (syncs with T3 Code's active theme or a user-picked preset,
/// defaulting to the classic dark Yardmaster look when T3 isn't detected).
enum Theme {
    @MainActor static var palette: ThemePalette { ThemeStore.shared.palette }
    @MainActor static var isDark: Bool { palette.isDark }
    @MainActor static var revision: Int { ThemeStore.shared.revision }

    @MainActor static var canvas: Color { palette.canvas }
    @MainActor static var toolbar: Color { palette.toolbar }
    @MainActor static var toolbarBorder: Color { palette.toolbarBorder }
    @MainActor static var sidebar: Color { palette.sidebar }
    @MainActor static var sidebarText: Color { palette.sidebarText }
    @MainActor static var sidebarMuted: Color { palette.sidebarMuted }
    @MainActor static var sidebarRowHover: Color { palette.sidebarRowHover }
    @MainActor static var sidebarRowSelected: Color { palette.sidebarRowSelected }
    @MainActor static var sidebarBorder: Color { palette.sidebarBorder }
    @MainActor static var column: Color { palette.column }
    @MainActor static var card: Color { palette.card }
    @MainActor static var cardHover: Color { palette.cardHover }
    @MainActor static var cardBorder: Color { palette.cardBorder }
    @MainActor static var hairline: Color { palette.hairline }
    @MainActor static var hairlineStrong: Color { palette.hairlineStrong }
    @MainActor static var text: Color { palette.text }
    @MainActor static var textDim: Color { palette.textDim }
    @MainActor static var textFaint: Color { palette.textFaint }
    @MainActor static var accent: Color { palette.accent }
    @MainActor static var accentForeground: Color { palette.accentForeground }
    @MainActor static var ink: Color { palette.ink }
    @MainActor static var codeBackground: Color { palette.codeBackground }
    @MainActor static var codeForeground: Color { palette.codeForeground }

    @MainActor static var blue: Color { palette.blue }
    @MainActor static var indigo: Color { palette.indigo }
    @MainActor static var amber: Color { palette.amber }
    @MainActor static var green: Color { palette.green }
    @MainActor static var purple: Color { palette.purple }
    @MainActor static var red: Color { palette.red }
    @MainActor static var cyan: Color { palette.cyan }

    /// Readable foreground color on top of an arbitrary prominent tint.
    @MainActor static func onColor(_ bg: Color) -> Color {
        guard let srgb = NSColor(bg).usingColorSpace(.sRGB) else { return .white }
        let tc = ThemeColor(r: srgb.redComponent, g: srgb.greenComponent, b: srgb.blueComponent, a: srgb.alphaComponent)
        return tc.contrastingForeground().color
    }

    /// Lighter shadows on light canvases so cards stay crisp instead of muddy.
    @MainActor static func shadowOpacity(_ darkOpacity: Double) -> Double {
        isDark ? darkOpacity : darkOpacity * 0.32
    }

    /// The color of an agent at work: the app icon's claw.
    @MainActor static var working: Color { purple }

    /// Settings → Appearance → "Color by status": off by default. On, each column and its cards are tinted in the column's color.
    static let statusColorsKey = "statusColors"
    /// Settings → Appearance → "Animated border while an agent is working": off by default. On, a light circles a working card's border. (Key kept from when this was a glow.)
    static let loudWorkingKey = "loudWorkingCards"

    /// The lines over the app icon's middle block. Paler than `amber`, and only ever on screen for a moment.
    @MainActor static var spark: Color {
        isDark ? Color(.sRGB, red: 1, green: 0.86, blue: 0.5) : Color(.sRGB, red: 0.87, green: 0.62, blue: 0.10)
    }

    /// A column's color. Never amber, orange or red: those mean "you're needed". Work in progress has the claw's color.
    @MainActor static func roleColor(_ role: ColumnRole) -> Color {
        switch role {
        case .triage: cyan
        case .backlog: ink.opacity(0.35)
        case .todo: ink.opacity(0.55)
        case .inProgress: working
        case .review: blue
        case .done: green
        case .canceled: ink.opacity(0.3)
        }
    }

    @MainActor static func accent(for column: BoardColumn) -> Color {
        // Linear boards too: a team's own state colors can be amber or red, which mean "you're needed" here.
        roleColor(column.role)
    }

    static let springy = Animation.spring(response: 0.32, dampingFraction: 0.78)
    static let snappy = Animation.snappy(duration: 0.22)
}

// MARK: Columns

/// The toy block from the app icon, in its column's color.
struct ColumnBlock: View {
    var column: BoardColumn

    var body: some View {
        RoundedRectangle(cornerRadius: 3.5).fill(Theme.accent(for: column).gradient)
            .frame(width: 11, height: 11)
            .accessibilityHidden(true)
    }
}

/// A column's background: a faint wash of its color that fades out below the header.
struct ColumnBackground: View {
    var column: BoardColumn
    @AppStorage(Theme.statusColorsKey) private var statusColors = false

    var body: some View {
        let color = Theme.accent(for: column)
        Theme.column
            .overlay { if statusColors { color.opacity(0.07) } }
            .overlay(alignment: .top) {
                LinearGradient(colors: [color.opacity(statusColors ? 0.24 : 0.13), color.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: statusColors ? 180 : 130)
            }
    }
}

// MARK: Chips

struct Chip: View {
    var text: String
    var tint: Color? = nil
    var mono = false
    var symbol: String? = nil

    var body: some View {
        let base = tint ?? Theme.ink
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).uiFont(size: 9, weight: .semibold) }
            Text(text).uiFont(size: mono ? 10.5 : 11, weight: mono ? .semibold : .medium, design: mono ? .monospaced : nil)
        }
        .lineLimit(1)
        .foregroundStyle(tint ?? Theme.textDim)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(base.opacity(tint == nil ? (Theme.isDark ? 0.04 : 0.05) : (Theme.isDark ? 0.13 : 0.12)),
                    in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4)
            .strokeBorder(base.opacity(tint == nil ? (Theme.isDark ? 0.10 : 0.14) : 0.3), lineWidth: 0.5))
    }
}

/// A Linear user's avatar, or their initials until it loads (or when they have none).
struct AssigneeAvatar: View {
    var assignee: CardAssignee
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let url = assignee.avatarURL.flatMap(URL.init(string:)) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { initials }
                }
            } else {
                initials
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var initials: some View {
        let letters = assignee.name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return ZStack {
            Circle().fill(Theme.indigo.opacity(0.22))
            Text(letters.uppercased()).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(Theme.indigo)
        }
    }
}

/// Who a Linear card is assigned to, or "Unassigned".
struct AssigneeChip: View {
    var assignee: CardAssignee?

    var body: some View {
        HStack(spacing: 5) {
            if let assignee {
                AssigneeAvatar(assignee: assignee, size: 15)
                Text(assignee.isYou ? "\(assignee.name) (you)" : assignee.name)
            } else {
                Image(systemName: "person.crop.circle.dashed").font(.system(size: 12))
                Text("Unassigned")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .foregroundStyle(assignee == nil ? Theme.textFaint : Theme.textDim)
        .padding(.leading, assignee == nil ? 6 : 3).padding(.trailing, 6).padding(.vertical, 2)
        .background(Theme.ink.opacity(Theme.isDark ? 0.04 : 0.05), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.ink.opacity(Theme.isDark ? 0.10 : 0.14), lineWidth: 0.5))
        .help(assignee.map { "Assigned to \($0.name) in Linear" } ?? "No one is assigned in Linear")
    }
}

// MARK: Buttons

struct CardButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var prominent = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let prominentFg: Color = {
            if let tint { return Theme.onColor(tint) }
            return Theme.accentForeground
        }()
        configuration.label
            .uiFont(size: 11.5, weight: .semibold)
            .foregroundStyle(prominent ? prominentFg : (tint ?? Theme.text))
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(background(configuration.isPressed), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(prominent ? .clear : (tint ?? Theme.ink).opacity(hovering ? 0.35 : 0.16), lineWidth: 0.75))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(Theme.snappy, value: configuration.isPressed)
            .animation(Theme.snappy, value: hovering)
            .onHover { hovering = $0 }
    }

    private func background(_ pressed: Bool) -> Color {
        if prominent { return (tint ?? Theme.accent).opacity(pressed ? 0.75 : (hovering ? 1 : 0.88)) }
        return (tint ?? Theme.ink).opacity(pressed ? 0.16 : (hovering ? 0.10 : 0.05))
    }
}

// MARK: Effects

// The animated effects (Shimmer, Spinner, PulseDot, LoadingBar) live in
// LayerEffects.swift: they run as Core Animation layers, off the main thread.

// MARK: Formatting

enum Elapsed {
    static func short(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    /// Whole minutes, for labels that tick once a minute: "<1m", "12m", "2h 5m".
    static func minutes(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "<1m" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

// MARK: Panels

extension Theme {
    /// The card panel's slide: quick, barely any overshoot.
    static let panel = Animation.spring(response: 0.28, dampingFraction: 0.86)
}

/// A rounded group of rows, the panel's replacement for a grouped Form section.
struct PanelSection<Content: View>: View {
    var title: String? = nil
    var symbol: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                HStack(spacing: 5) {
                    if let symbol { Image(systemName: symbol) }
                    Text(title.uppercased()).tracking(0.6)
                }
                .uiFont(size: 10.5, weight: .semibold)
                .foregroundStyle(Theme.textFaint)
                .padding(.leading, 2)
            }
            VStack(alignment: .leading, spacing: 10) { content }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.column, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
        }
    }
}

/// A label on the left, a control on the right: one line of a PanelSection.
struct PanelRow<Content: View>: View {
    var label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .uiFont(size: 12)
                .foregroundStyle(Theme.textDim)
                .frame(width: 64, alignment: .leading)
            content
            Spacer(minLength: 0)
        }
    }
}

/// Plain text field drawn as a dark inset well, so it reads as editable inside a PanelSection.
struct PanelFieldStyle: ViewModifier {
    var focused = false
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(focused ? Theme.accent.opacity(0.6) : Theme.hairlineStrong, lineWidth: 1))
    }
}

extension View {
    func panelField(focused: Bool = false) -> some View { modifier(PanelFieldStyle(focused: focused)) }
}
