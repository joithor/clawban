import AppKit
import Foundation
import SwiftUI

/// A theme-independent RGBA color in sRGB (0…1), with CSS parsing (`#hex`, `oklch()`, `rgb()`, `hsl()`),
/// perceptual blending and contrast helpers. Pure value type so palette resolution stays fully testable.
struct ThemeColor: Equatable, Hashable, Sendable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = min(max(r, 0), 1)
        self.g = min(max(g, 0), 1)
        self.b = min(max(b, 0), 1)
        self.a = min(max(a, 0), 1)
    }

    static let white = ThemeColor(r: 1, g: 1, b: 1)
    static let black = ThemeColor(r: 0, g: 0, b: 0)

    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }

    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

    func withAlpha(_ alpha: Double) -> ThemeColor {
        ThemeColor(r: r, g: g, b: b, a: alpha)
    }

    /// Linear interpolation in sRGB toward `other` by `t` (0 = self, 1 = other).
    func blended(with other: ThemeColor, by t: Double) -> ThemeColor {
        let clamped = min(max(t, 0), 1)
        return ThemeColor(
            r: r + (other.r - r) * clamped,
            g: g + (other.g - g) * clamped,
            b: b + (other.b - b) * clamped,
            a: a + (other.a - a) * clamped
        )
    }

    /// Euclidean RGB distance (0…√3), used to guarantee adjacent surfaces stay visually distinct.
    func distance(to other: ThemeColor) -> Double {
        let dr = r - other.r, dg = g - other.g, db = b - other.b
        return sqrt(dr * dr + dg * dg + db * db)
    }

    /// WCAG 2.1 relative luminance (0 = black, 1 = white).
    var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    func contrastRatio(against other: ThemeColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Nudges this color toward `target` until it reaches at least `minRatio` contrast against `background`.
    func ensuringContrast(against background: ThemeColor, minRatio: Double, toward target: ThemeColor) -> ThemeColor {
        if contrastRatio(against: background) >= minRatio { return self }
        var lo = 0.0, hi = 1.0
        for _ in 0..<14 {
            let mid = (lo + hi) / 2
            if blended(with: target, by: mid).contrastRatio(against: background) >= minRatio {
                hi = mid
            } else {
                lo = mid
            }
        }
        return blended(with: target, by: hi)
    }

    /// Readable foreground (crisp white or dark ink) for text placed directly on top of this color.
    func contrastingForeground() -> ThemeColor {
        let dark = ThemeColor(r: 0.08, g: 0.08, b: 0.10)
        return ThemeColor.white.contrastRatio(against: self) >= dark.contrastRatio(against: self) ? .white : dark
    }

    /// `#RRGGBB` when opaque, `rgba(r,g,b,a)` when translucent.
    var cssString: String {
        let ri = Int(round(r * 255))
        let gi = Int(round(g * 255))
        let bi = Int(round(b * 255))
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", ri, gi, bi)
        }
        return String(format: "rgba(%d,%d,%d,%.3g)", ri, gi, bi, a)
    }

    // MARK: CSS Parsing

    /// Parses `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, `oklch(...)`, `rgb(...)`, `rgba(...)`, `hsl(...)`, `hsla(...)`.
    static func parse(_ raw: String?) -> ThemeColor? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("#") { return parseHex(String(lower.dropFirst())) }
        if lower.hasPrefix("oklch("), lower.hasSuffix(")") {
            return parseOKLCH(String(lower.dropFirst(6).dropLast()))
        }
        if lower.hasPrefix("rgba("), lower.hasSuffix(")") {
            return parseRGB(String(lower.dropFirst(5).dropLast()))
        }
        if lower.hasPrefix("rgb("), lower.hasSuffix(")") {
            return parseRGB(String(lower.dropFirst(4).dropLast()))
        }
        if lower.hasPrefix("hsla("), lower.hasSuffix(")") {
            return parseHSL(String(lower.dropFirst(5).dropLast()))
        }
        if lower.hasPrefix("hsl("), lower.hasSuffix(")") {
            return parseHSL(String(lower.dropFirst(4).dropLast()))
        }
        return nil
    }

    private static func parseHex(_ hex: String) -> ThemeColor? {
        func nibble(_ c: Character) -> Double? {
            UInt8(String(c), radix: 16).map { Double($0 * 17) / 255 }
        }
        let chars = Array(hex)
        switch chars.count {
        case 3:
            guard let r = nibble(chars[0]), let g = nibble(chars[1]), let b = nibble(chars[2]) else { return nil }
            return ThemeColor(r: r, g: g, b: b)
        case 4:
            guard let r = nibble(chars[0]), let g = nibble(chars[1]), let b = nibble(chars[2]), let a = nibble(chars[3]) else { return nil }
            return ThemeColor(r: r, g: g, b: b, a: a)
        case 6:
            guard let v = UInt32(hex, radix: 16) else { return nil }
            return ThemeColor(r: Double((v >> 16) & 0xFF) / 255,
                              g: Double((v >> 8) & 0xFF) / 255,
                              b: Double(v & 0xFF) / 255)
        case 8:
            guard let v = UInt32(hex, radix: 16) else { return nil }
            return ThemeColor(r: Double((v >> 24) & 0xFF) / 255,
                              g: Double((v >> 16) & 0xFF) / 255,
                              b: Double((v >> 8) & 0xFF) / 255,
                              a: Double(v & 0xFF) / 255)
        default:
            return nil
        }
    }

    /// Parses CSS `oklch(L C H [/ A])` (with `L` in `0…1` or `0%…100%`, `H` in deg/rad/turn) into sRGB.
    private static func parseOKLCH(_ body: String) -> ThemeColor? {
        let (channels, alpha) = splitCSSChannels(body)
        guard channels.count == 3,
              let l = parseFraction(channels[0]),
              let c = parseNumber(channels[1], percentScale: 0.4),
              let hDeg = parseAngleDegrees(channels[2]) else { return nil }
        let hRad = hDeg * .pi / 180
        let aComp = c * cos(hRad)
        let bComp = c * sin(hRad)

        let l_ = l + 0.3963377774 * aComp + 0.2158037573 * bComp
        let m_ = l - 0.1055613458 * aComp - 0.0638541728 * bComp
        let s_ = l - 0.0894841775 * aComp - 1.2914855480 * bComp

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let rLin = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let gLin = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let bLin = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        func toSRGB(_ x: Double) -> Double {
            let clamped = min(max(x, 0), 1)
            return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
        }
        return ThemeColor(r: toSRGB(rLin), g: toSRGB(gLin), b: toSRGB(bLin), a: alpha ?? 1)
    }

    private static func parseRGB(_ body: String) -> ThemeColor? {
        let (channels, alpha) = splitCSSChannels(body)
        guard channels.count == 3,
              let r = parseByteOrPercent(channels[0]),
              let g = parseByteOrPercent(channels[1]),
              let b = parseByteOrPercent(channels[2]) else { return nil }
        return ThemeColor(r: r, g: g, b: b, a: alpha ?? 1)
    }

    private static func parseHSL(_ body: String) -> ThemeColor? {
        let (channels, alpha) = splitCSSChannels(body)
        guard channels.count == 3,
              let hRaw = parseAngleDegrees(channels[0]),
              let s = parseFraction(channels[1]),
              let l = parseFraction(channels[2]) else { return nil }
        let h = ((hRaw.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        let (r1, g1, b1): (Double, Double, Double) = switch h {
        case 0..<60: (c, x, 0)
        case 60..<120: (x, c, 0)
        case 120..<180: (0, c, x)
        case 180..<240: (0, x, c)
        case 240..<300: (x, 0, c)
        default: (c, 0, x)
        }
        return ThemeColor(r: r1 + m, g: g1 + m, b: b1 + m, a: alpha ?? 1)
    }

    private static func splitCSSChannels(_ body: String) -> ([String], Double?) {
        let slashParts = body.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let alphaFromSlash = slashParts.count == 2 ? parseFraction(slashParts[1]) : nil
        let rawTokens = slashParts[0]
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if rawTokens.count == 4, alphaFromSlash == nil {
            return (Array(rawTokens.prefix(3)), parseFraction(rawTokens[3]))
        }
        return (rawTokens, alphaFromSlash)
    }

    private static func parseFraction(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            return Double(token.dropLast()).map { $0 / 100 }
        }
        return Double(token)
    }

    private static func parseNumber(_ token: String, percentScale: Double) -> Double? {
        if token.hasSuffix("%") {
            return Double(token.dropLast()).map { ($0 / 100) * percentScale }
        }
        return Double(token)
    }

    private static func parseByteOrPercent(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            return Double(token.dropLast()).map { $0 / 100 }
        }
        return Double(token).map { $0 / 255 }
    }

    private static func parseAngleDegrees(_ token: String) -> Double? {
        if token == "none" { return 0 }
        if token.hasSuffix("deg") { return Double(token.dropLast(3)) }
        if token.hasSuffix("rad") { return Double(token.dropLast(3)).map { $0 * 180 / .pi } }
        if token.hasSuffix("turn") { return Double(token.dropLast(4)).map { $0 * 360 } }
        if token.hasSuffix("grad") { return Double(token.dropLast(4)).map { $0 * 0.9 } }
        return Double(token)
    }
}

// MARK: Theme Appearance & Palette

enum ThemeAppearance: String, CaseIterable, Codable, Sendable {
    case light
    case dark

    var colorScheme: ColorScheme { self == .dark ? .dark : .light }
    var label: String { self == .dark ? "Dark" : "Light" }
}

enum AppearanceMode: String, CaseIterable, Codable, Sendable {
    case system
    case dark
    case light

    var label: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    func resolve(systemDark: Bool) -> ThemeAppearance {
        switch self {
        case .system: systemDark ? .dark : .light
        case .dark: .dark
        case .light: .light
        }
    }
}

/// Complete resolved color palette for every Clawban surface, border, text level and semantic state.
struct ThemePalette: Equatable, Sendable {
    var id: String
    var name: String
    var appearance: ThemeAppearance

    var canvasColor: ThemeColor
    var toolbarColor: ThemeColor
    var toolbarBorderColor: ThemeColor
    var sidebarColor: ThemeColor
    var sidebarTextColor: ThemeColor
    var sidebarMutedColor: ThemeColor
    var sidebarRowHoverColor: ThemeColor
    var sidebarRowSelectedColor: ThemeColor
    var sidebarBorderColor: ThemeColor
    var columnColor: ThemeColor
    var cardColor: ThemeColor
    var cardHoverColor: ThemeColor
    var cardBorderColor: ThemeColor
    var hairlineColor: ThemeColor
    var hairlineStrongColor: ThemeColor
    var textColor: ThemeColor
    var textDimColor: ThemeColor
    var textFaintColor: ThemeColor
    var accentColor: ThemeColor
    var accentForegroundColor: ThemeColor
    var codeBackgroundColor: ThemeColor
    var codeForegroundColor: ThemeColor

    var blueColor: ThemeColor
    var indigoColor: ThemeColor
    var amberColor: ThemeColor
    var greenColor: ThemeColor
    var purpleColor: ThemeColor
    var redColor: ThemeColor
    var cyanColor: ThemeColor

    var isDark: Bool { appearance == .dark }
    var colorScheme: ColorScheme { appearance.colorScheme }

    var canvas: Color { canvasColor.color }
    var toolbar: Color { toolbarColor.color }
    var toolbarBorder: Color { toolbarBorderColor.color }
    var sidebar: Color { sidebarColor.color }
    var sidebarText: Color { sidebarTextColor.color }
    var sidebarMuted: Color { sidebarMutedColor.color }
    var sidebarRowHover: Color { sidebarRowHoverColor.color }
    var sidebarRowSelected: Color { sidebarRowSelectedColor.color }
    var sidebarBorder: Color { sidebarBorderColor.color }
    var column: Color { columnColor.color }
    var card: Color { cardColor.color }
    var cardHover: Color { cardHoverColor.color }
    var cardBorder: Color { cardBorderColor.color }
    var hairline: Color { hairlineColor.color }
    var hairlineStrong: Color { hairlineStrongColor.color }
    var text: Color { textColor.color }
    var textDim: Color { textDimColor.color }
    var textFaint: Color { textFaintColor.color }
    var accent: Color { accentColor.color }
    var accentForeground: Color { accentForegroundColor.color }
    var codeBackground: Color { codeBackgroundColor.color }
    var codeForeground: Color { codeForegroundColor.color }
    /// Base neutral ink for translucent hover washes and skeleton fills (white on dark, black on light).
    var ink: Color { isDark ? .white : .black }

    var blue: Color { blueColor.color }
    var indigo: Color { indigoColor.color }
    var amber: Color { amberColor.color }
    var green: Color { greenColor.color }
    var purple: Color { purpleColor.color }
    var red: Color { redColor.color }
    var cyan: Color { cyanColor.color }

    /// The original Clawban dark palette (Yardmaster-inspired): black canvas, slightly lifted columns, hairline borders.
    static let classic = ThemePalette(
        id: "clawban-classic",
        name: "Clawban Classic",
        appearance: .dark,
        canvasColor: ThemeColor(r: 0.031, g: 0.031, blue: 0.039),
        toolbarColor: ThemeColor(r: 0.031, g: 0.031, blue: 0.039),
        toolbarBorderColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.07),
        sidebarColor: ThemeColor(r: 0.043, g: 0.043, blue: 0.051),
        sidebarTextColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.92),
        sidebarMutedColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.52),
        sidebarRowHoverColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.06),
        sidebarRowSelectedColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.11),
        sidebarBorderColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.08),
        columnColor: ThemeColor(r: 0.059, g: 0.059, blue: 0.071),
        cardColor: ThemeColor(r: 0.090, g: 0.090, blue: 0.106),
        cardHoverColor: ThemeColor(r: 0.114, g: 0.114, blue: 0.133),
        cardBorderColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.09),
        hairlineColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.07),
        hairlineStrongColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.14),
        textColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.92),
        textDimColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.55),
        textFaintColor: ThemeColor(r: 1, g: 1, b: 1, a: 0.32),
        accentColor: ThemeColor(r: 0.36, g: 0.52, blue: 1.0),
        accentForegroundColor: .white,
        codeBackgroundColor: ThemeColor(r: 0, g: 0, b: 0, a: 0.35),
        codeForegroundColor: ThemeColor(r: 0.86, g: 0.80, blue: 0.98),
        blueColor: ThemeColor(r: 0.36, g: 0.52, blue: 1.0),
        indigoColor: ThemeColor(r: 0.42, g: 0.45, blue: 0.95),
        amberColor: ThemeColor(r: 0.98, g: 0.72, blue: 0.22),
        greenColor: ThemeColor(r: 0.30, g: 0.80, blue: 0.52),
        purpleColor: ThemeColor(r: 0.70, g: 0.48, blue: 0.98),
        redColor: ThemeColor(r: 0.96, g: 0.38, blue: 0.38),
        cyanColor: ThemeColor(r: 0.25, g: 0.78, blue: 0.88)
    )

    /// Builds a balanced Clawban palette from a T3 Code theme's color role map (`canvas`, `toolbar`, `sidebar`,
    /// `sidebarRowSelected`, `muted`, `secondary`, `surfaceRaised`, `accentSurface`, `border`, `input`, `text`,
    /// `textMuted`, `accent`, …). Handles both full 60-token T3 themes and minimal custom themes.
    static func fromT3Colors(id: String, name: String, appearance: ThemeAppearance, colors: [String: String]) -> ThemePalette {
        func c(_ key: String) -> ThemeColor? { ThemeColor.parse(colors[key]) }
        let isDark = appearance == .dark

        let canvas = c("canvas") ?? c("surface") ?? (isDark ? ThemeColor(r: 0.04, g: 0.04, blue: 0.05) : ThemeColor(r: 0.98, g: 0.98, blue: 0.99))
        let toolbar = c("toolbar") ?? c("chrome") ?? canvas
        let sidebar = c("sidebar") ?? (isDark ? canvas.blended(with: .white, by: 0.04) : canvas.blended(with: .black, by: 0.04))

        let column: ThemeColor
        let card: ThemeColor
        let cardHover: ThemeColor
        let cardBorder: ThemeColor
        let hairline: ThemeColor
        let hairlineStrong: ThemeColor

        if isDark {
            // Keep columns deep and calm (only subtly lifted from canvas), so cards clearly pop on top.
            let mutedTarget = c("muted") ?? c("surface") ?? canvas.blended(with: .white, by: 0.05)
            let blendedCol = canvas.blended(with: mutedTarget, by: 0.32)
            column = blendedCol.distance(to: canvas) < 0.022 ? canvas.blended(with: .white, by: 0.032) : blendedCol

            let cardTarget = c("secondary") ?? c("surfaceRaised") ?? column.blended(with: .white, by: 0.08)
            if cardTarget.distance(to: column) < 0.06 {
                card = column.blended(with: .white, by: 0.075)
            } else {
                card = cardTarget
            }

            let hoverTarget = c("accentSurface") ?? c("surfaceOverlay") ?? card.blended(with: .white, by: 0.06)
            cardHover = hoverTarget.distance(to: card) < 0.035 ? card.blended(with: .white, by: 0.055) : hoverTarget

            if let border = c("border") {
                hairline = border.distance(to: column) < 0.06
                    ? ThemeColor(r: 1, g: 1, b: 1, a: 0.08)
                    : border.withAlpha(0.38)
                cardBorder = border.distance(to: card) < 0.06
                    ? ThemeColor(r: 1, g: 1, b: 1, a: 0.13)
                    : border.withAlpha(0.62)
                let strongBase = c("input") ?? border
                hairlineStrong = strongBase.distance(to: card) < 0.09
                    ? ThemeColor(r: 1, g: 1, b: 1, a: 0.20)
                    : strongBase.withAlpha(0.88)
            } else {
                hairline = ThemeColor(r: 1, g: 1, b: 1, a: 0.07)
                cardBorder = ThemeColor(r: 1, g: 1, b: 1, a: 0.12)
                hairlineStrong = ThemeColor(r: 1, g: 1, b: 1, a: 0.18)
            }
        } else {
            let rawCol = c("muted") ?? c("secondary") ?? canvas.blended(with: .black, by: 0.04)
            column = rawCol.relativeLuminance > 0.94 ? rawCol.blended(with: c("border") ?? .black, by: 0.25) : rawCol
            card = ThemeColor.white.blended(with: canvas, by: 0.10)
            let hoverTarget = c("accentSurface") ?? column
            cardHover = card.blended(with: hoverTarget, by: 0.42)

            let baseBorder = c("border") ?? ThemeColor(r: 0, g: 0, b: 0, a: 0.10)
            hairline = baseBorder.withAlpha(0.75)
            cardBorder = baseBorder
            hairlineStrong = c("input") ?? baseBorder.blended(with: .black, by: 0.14)
        }

        let rawText = c("text") ?? (isDark ? ThemeColor(r: 0.96, g: 0.96, blue: 0.98) : ThemeColor(r: 0.15, g: 0.15, blue: 0.17))
        let text = rawText.ensuringContrast(against: card, minRatio: 7.0, toward: isDark ? .white : .black)

        let rawDim = c("textMuted") ?? text.blended(with: card, by: 0.38)
        let textDim = rawDim.ensuringContrast(against: card, minRatio: 4.5, toward: text)
        let textFaint = textDim.blended(with: card, by: isDark ? 0.34 : 0.30)

        let accent = c("accent") ?? c("focus") ?? (isDark ? ThemeColor(r: 0.20, g: 0.42, blue: 0.95) : ThemeColor(r: 0.11, g: 0.31, blue: 0.85))
        let rawAccentFg = c("accentForeground") ?? accent.contrastingForeground()
        let accentForeground = rawAccentFg.contrastRatio(against: accent) >= 3.5 ? rawAccentFg : accent.contrastingForeground()

        // Sidebar tokens from T3 (used for custom themed sidebar rows, eliminating macOS system-blue selection).
        let rawSidebarSelected = c("sidebarRowSelected") ?? c("accentSurface") ?? (isDark ? sidebar.blended(with: accent, by: 0.22) : sidebar.blended(with: accent, by: 0.16))
        let sidebarRowSelected = rawSidebarSelected.distance(to: sidebar) < 0.04
            ? sidebar.blended(with: accent, by: isDark ? 0.24 : 0.18)
            : rawSidebarSelected
        let rawSidebarHover = c("sidebarRowHover") ?? sidebar.blended(with: sidebarRowSelected, by: 0.55)
        let sidebarRowHover = rawSidebarHover.distance(to: sidebar) < 0.025
            ? sidebar.blended(with: isDark ? .white : .black, by: 0.055)
            : rawSidebarHover
        let rawSidebarText = c("sidebarForeground") ?? text
        let sidebarText = rawSidebarText.ensuringContrast(against: sidebarRowSelected, minRatio: 5.5, toward: isDark ? .white : .black)
        let rawSidebarMuted = c("sidebarMutedForeground") ?? textDim
        let sidebarMuted = rawSidebarMuted.ensuringContrast(against: sidebar, minRatio: 4.0, toward: sidebarText)
        let sidebarBorder = (c("sidebarBorder") ?? c("border") ?? hairline).withAlpha(isDark ? 0.35 : 0.70)
        let toolbarBorder = (c("toolbarBorder") ?? c("border") ?? hairline).withAlpha(isDark ? 0.38 : 0.75)

        let rawCodeBg = c("codeBackground") ?? (isDark ? canvas.blended(with: .black, by: 0.20) : column)
        let codeBackground = rawCodeBg.distance(to: card) < 0.025
            ? (isDark ? canvas.blended(with: .black, by: 0.22) : column.blended(with: .black, by: 0.03))
            : rawCodeBg
        let codeForeground = (c("codeForeground") ?? accent.ensuringContrast(against: codeBackground, minRatio: 5.5, toward: text))

        // Semantic state colors: preserve T3's error/warning where provided, keep crisp contrast in both modes.
        let red = (c("error") ?? (isDark ? ThemeColor(r: 0.96, g: 0.38, blue: 0.38) : ThemeColor(r: 0.82, g: 0.16, blue: 0.20)))
            .ensuringContrast(against: card, minRatio: 3.5, toward: isDark ? .white : .black)
        let amber = (c("warning") ?? (isDark ? ThemeColor(r: 0.98, g: 0.72, blue: 0.22) : ThemeColor(r: 0.76, g: 0.45, blue: 0.02)))
            .ensuringContrast(against: card, minRatio: 3.5, toward: isDark ? .white : ThemeColor(r: 0.45, g: 0.24, blue: 0))
        let blue = isDark ? ThemeColor(r: 0.36, g: 0.56, blue: 1.0) : ThemeColor(r: 0.14, g: 0.38, blue: 0.86)
        let indigo = isDark ? ThemeColor(r: 0.48, g: 0.50, blue: 0.98) : ThemeColor(r: 0.32, g: 0.34, blue: 0.82)
        let green = isDark ? ThemeColor(r: 0.30, g: 0.80, blue: 0.52) : ThemeColor(r: 0.10, g: 0.54, blue: 0.33)
        // Also a text color, on cards an agent is working on, which have a wash of it: hence the extra contrast.
        let purple = (isDark ? ThemeColor(r: 0.70, g: 0.48, blue: 0.98) : ThemeColor(r: 0.48, g: 0.27, blue: 0.82))
            .ensuringContrast(against: card, minRatio: 5.5, toward: isDark ? .white : .black)
        let cyan = isDark ? ThemeColor(r: 0.25, g: 0.78, blue: 0.88) : ThemeColor(r: 0.06, g: 0.50, blue: 0.62)

        return ThemePalette(
            id: id,
            name: name,
            appearance: appearance,
            canvasColor: canvas,
            toolbarColor: toolbar,
            toolbarBorderColor: toolbarBorder,
            sidebarColor: sidebar,
            sidebarTextColor: sidebarText,
            sidebarMutedColor: sidebarMuted,
            sidebarRowHoverColor: sidebarRowHover,
            sidebarRowSelectedColor: sidebarRowSelected,
            sidebarBorderColor: sidebarBorder,
            columnColor: column,
            cardColor: card,
            cardHoverColor: cardHover,
            cardBorderColor: cardBorder,
            hairlineColor: hairline,
            hairlineStrongColor: hairlineStrong,
            textColor: text,
            textDimColor: textDim,
            textFaintColor: textFaint,
            accentColor: accent,
            accentForegroundColor: accentForeground,
            codeBackgroundColor: codeBackground,
            codeForegroundColor: codeForeground,
            blueColor: blue,
            indigoColor: indigo,
            amberColor: amber,
            greenColor: green,
            purpleColor: purple,
            redColor: red,
            cyanColor: cyan
        )
    }
}

private extension ThemeColor {
    init(r: Double, g: Double, blue b: Double, a: Double = 1) {
        self.init(r: r, g: g, b: b, a: a)
    }
}

// MARK: T3 Theme Definitions

/// A theme definition (built-in T3 preset or custom/environment T3 theme) with optional light & dark variants.
struct T3ThemeDefinition: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var defaultAppearance: ThemeAppearance
    var lightColors: [String: String]?
    var darkColors: [String: String]?
    var isCustom: Bool = false

    func supports(_ appearance: ThemeAppearance) -> Bool {
        colors(for: appearance) != nil
    }

    func colors(for appearance: ThemeAppearance) -> [String: String]? {
        appearance == .dark ? darkColors : lightColors
    }

    func resolvedAppearance(preferred: ThemeAppearance) -> ThemeAppearance {
        if supports(preferred) { return preferred }
        return defaultAppearance
    }

    func palette(for appearance: ThemeAppearance) -> ThemePalette {
        let resolved = resolvedAppearance(preferred: appearance)
        let map = colors(for: resolved) ?? colors(for: defaultAppearance) ?? [:]
        return ThemePalette.fromT3Colors(id: id, name: name, appearance: resolved, colors: map)
    }

    /// Parses one custom theme JSON object (from `~/.t3/userdata/themes/<id>.json` or `t3code:themes:v1`).
    static func parseCustom(id: String, json: [String: Any]) -> T3ThemeDefinition? {
        let name = (json["name"] as? String ?? json["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false) ? name! : id
        let baseApp = ThemeAppearance(rawValue: (json["appearance"] as? String ?? "").lowercased()) ?? .dark
        let baseColors = stringMap(json["colors"])

        var light: [String: String]? = baseApp == .light && !baseColors.isEmpty ? baseColors : nil
        var dark: [String: String]? = baseApp == .dark && !baseColors.isEmpty ? baseColors : nil

        if let variants = json["variants"] as? [String: Any] {
            if let vLight = variants["light"] as? [String: Any] {
                let m = stringMap(vLight["colors"] ?? vLight)
                if !m.isEmpty { light = m }
            }
            if let vDark = variants["dark"] as? [String: Any] {
                let m = stringMap(vDark["colors"] ?? vDark)
                if !m.isEmpty { dark = m }
            }
        }
        guard light != nil || dark != nil else { return nil }
        return T3ThemeDefinition(id: id, name: displayName, defaultAppearance: baseApp,
                                 lightColors: light, darkColors: dark, isCustom: true)
    }

    private static func stringMap(_ any: Any?) -> [String: String] {
        guard let dict = any as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in dict {
            if let s = v as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out[k] = s
            }
        }
        return out
    }
}

/// Built-in T3 Code theme catalog, matching T3 Code's exact color tokens (light and dark variants).
enum T3BuiltInThemes {
    static let defaultID = "t3-default"
    static let classicID = "clawban-classic"

    /// Maps legacy T3 theme ids (e.g. `t3-iris`, `t3-chat-dark`) and default aliases (`system`, `light`, `dark`, `t3-code`, `""`)
    /// onto canonical built-in theme ids.
    static func normalizeID(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "", "system", "light", "dark", "t3-code", defaultID: return defaultID
        case "t3-chat-dark": return "t3-chat"
        case "t3-grove": return "grove"
        case "t3-ocean": return "ocean"
        case "t3-ember": return "ember"
        case "t3-iris": return "iris"
        default: return trimmed
        }
    }

    /// All built-in T3 Code themes in display order.
    static let all: [T3ThemeDefinition] = [
        t3Default,
        iris,
        t3Chat,
        grove,
        ocean,
        ember,
    ]

    static func find(_ id: String) -> T3ThemeDefinition? {
        let norm = normalizeID(id)
        return all.first { $0.id == norm }
    }

    static let t3Default = T3ThemeDefinition(
        id: defaultID,
        name: "T3 Default",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "#fcfcfc",
            "toolbar": "#fcfcfc",
            "toolbarBorder": "#e4e4e7",
            "sidebar": "#fafafa",
            "sidebarForeground": "#27272a",
            "sidebarMutedForeground": "#71717b",
            "sidebarRowHover": "#f4f4f5",
            "sidebarRowSelected": "#e8e8ec",
            "sidebarBorder": "#e4e4e7",
            "surface": "#ffffff",
            "surfaceRaised": "#fcfcfc",
            "surfaceOverlay": "#ffffff",
            "muted": "#f4f4f5",
            "secondary": "#fafafa",
            "accentSurface": "#f4f4f5",
            "border": "#e4e4e7",
            "input": "#d4d4d8",
            "text": "#27272a",
            "textMuted": "#71717b",
            "accent": "#1b4ed8",
            "accentForeground": "#ffffff",
            "focus": "#1b4ed8",
            "error": "#fb2c36",
            "warning": "#fe9a00",
            "codeBackground": "#f4f4f5",
            "codeForeground": "#27272a",
        ],
        darkColors: [
            "canvas": "#0a0a0a",
            "toolbar": "#0a0a0a",
            "toolbarBorder": "#191919",
            "sidebar": "#000000",
            "sidebarForeground": "#f1f3f7",
            "sidebarMutedForeground": "#a3a3a3",
            "sidebarRowHover": "#131313",
            "sidebarRowSelected": "#1a1b1f",
            "sidebarBorder": "#191919",
            "surface": "#111111",
            "surfaceRaised": "#161618",
            "surfaceOverlay": "#1c1c1f",
            "muted": "#111111",
            "secondary": "#161618",
            "accentSurface": "#1d1d20",
            "border": "#191919",
            "input": "#242428",
            "text": "#f5f5f5",
            "textMuted": "#818181",
            "accent": "#346bf1",
            "accentForeground": "#ffffff",
            "focus": "#346bf1",
            "error": "#fb414a",
            "warning": "#fe9a00",
            "codeBackground": "#111111",
            "codeForeground": "#f5f5f5",
        ]
    )

    static let iris = T3ThemeDefinition(
        id: "iris",
        name: "Iris",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "oklch(0.976531 0.003855 303.226)",
            "toolbar": "oklch(0.976531 0.003855 303.226)",
            "toolbarBorder": "oklch(0.914882 0.022965 299.986)",
            "sidebar": "oklch(0.941387 0.014687 300.474)",
            "sidebarForeground": "oklch(0.222003 0.03479 328.979)",
            "sidebarMutedForeground": "oklch(0.518417 0.023683 320.681)",
            "sidebarRowHover": "oklch(0.892522 0.030022 299.704)",
            "sidebarRowSelected": "oklch(0.843236 0.045818 299.198)",
            "sidebarBorder": "oklch(0.864805 0.015938 305.371)",
            "surface": "oklch(0.976531 0.003855 303.226)",
            "surfaceRaised": "oklch(0.953326 0.004536 307.676)",
            "surfaceOverlay": "oklch(0.936665 0.005041 310.132)",
            "muted": "oklch(0.950194 0.011956 300.733)",
            "secondary": "oklch(0.941387 0.014687 300.474)",
            "accentSurface": "oklch(0.914882 0.022965 299.986)",
            "border": "oklch(0.869608 0.018226 303.859)",
            "input": "oklch(0.834773 0.023405 303.676)",
            "text": "oklch(0.222003 0.03479 328.979)",
            "textMuted": "oklch(0.543042 0.018894 325.652)",
            "accent": "oklch(0.525348 0.15373 294.176)",
            "accentForeground": "oklch(0.990339 0.008411 325.64)",
            "focus": "oklch(0.525348 0.15373 294.176)",
            "error": "oklch(0.637823 0.237287 25.436)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.95997 0.004338 306.542)",
            "codeForeground": "oklch(0.222003 0.03479 328.979)",
        ],
        darkColors: [
            "canvas": "oklch(0.225975 0.031062 293.741)",
            "toolbar": "oklch(0.225975 0.031062 293.741)",
            "toolbarBorder": "oklch(0.395417 0.085554 294.182)",
            "sidebar": "oklch(0.266743 0.044689 294.138)",
            "sidebarForeground": "oklch(0.990339 0.008411 325.64)",
            "sidebarMutedForeground": "oklch(0.668773 0.021522 302.949)",
            "sidebarRowHover": "oklch(0.320808 0.062152 294.23)",
            "sidebarRowSelected": "oklch(0.372806 0.078525 294.203)",
            "sidebarBorder": "oklch(0.545895 0.027522 299.871)",
            "surface": "oklch(0.225975 0.031062 293.741)",
            "surfaceRaised": "oklch(0.335291 0.026008 296.394)",
            "surfaceOverlay": "oklch(0.386739 0.024023 297.509)",
            "muted": "oklch(0.291515 0.05276 294.209)",
            "secondary": "oklch(0.325405 0.063614 294.23)",
            "accentSurface": "oklch(0.372436 0.07841 294.204)",
            "border": "oklch(0.40874 0.058536 295.893)",
            "input": "oklch(0.46756 0.065775 296.265)",
            "text": "oklch(0.990339 0.008411 325.64)",
            "textMuted": "oklch(0.640465 0.016197 304.171)",
            "accent": "oklch(0.671712 0.169136 293.929)",
            "accentForeground": "oklch(0.222003 0.03479 328.979)",
            "focus": "oklch(0.671712 0.169136 293.929)",
            "error": "oklch(0.655108 0.221148 23.473)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.281873 0.028308 295.193)",
            "codeForeground": "oklch(0.990339 0.008411 325.64)",
        ]
    )

    static let t3Chat = T3ThemeDefinition(
        id: "t3-chat",
        name: "T3 Chat",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "oklch(0.982446 0.010114 325.653)",
            "toolbar": "oklch(0.982446 0.010114 325.653)",
            "toolbarBorder": "oklch(0.922883 0.021163 328.257)",
            "sidebar": "oklch(0.927848 0.032275 325.847)",
            "sidebarForeground": "oklch(0.325698 0.116116 325.037)",
            "sidebarMutedForeground": "oklch(0.494754 0.190937 354.544)",
            "sidebarRowHover": "oklch(0.89 0.045 326)",
            "sidebarRowSelected": "oklch(0.85 0.065 328)",
            "sidebarBorder": "oklch(0.86 0.05 328)",
            "surface": "oklch(0.971835 0.012884 321.894)",
            "surfaceRaised": "oklch(0.988235 0.005049 325.615)",
            "surfaceOverlay": "oklch(1 0 0)",
            "muted": "oklch(0.945 0.025 325.653)",
            "secondary": "oklch(0.927848 0.032275 325.847)",
            "accentSurface": "oklch(0.941587 0.024794 325.276)",
            "border": "oklch(0.922883 0.021163 328.257)",
            "input": "oklch(0.848269 0.056603 331.491)",
            "text": "oklch(0.325698 0.116116 325.037)",
            "textMuted": "oklch(0.494754 0.190937 354.544)",
            "accent": "oklch(0.592023 0.220229 359.776)",
            "accentForeground": "oklch(1 0 0)",
            "focus": "oklch(0.592023 0.220229 359.776)",
            "error": "oklch(0.630517 0.249897 10.678)",
            "warning": "oklch(0.768595 0.164682 70.08)",
            "codeBackground": "oklch(0.955755 0.019162 315.495)",
            "codeForeground": "oklch(0.325698 0.116116 325.037)",
        ],
        darkColors: [
            "canvas": "oklch(0.229954 0.01913 308.151)",
            "toolbar": "oklch(0.229954 0.01913 308.151)",
            "toolbarBorder": "oklch(0.31 0.03 313)",
            "sidebar": "oklch(0.184688 0.01993 324.478)",
            "sidebarForeground": "oklch(0.980333 0.005618 308.431)",
            "sidebarMutedForeground": "oklch(0.80 0.025 330)",
            "sidebarRowHover": "oklch(0.26 0.03 315)",
            "sidebarRowSelected": "oklch(0.33 0.05 320)",
            "sidebarBorder": "oklch(0.31 0.03 315)",
            "surface": "oklch(0.26468 0.020969 313.385)",
            "surfaceRaised": "oklch(0.278462 0.023232 311.682)",
            "surfaceOverlay": "oklch(0.153864 0.01564 333.249)",
            "muted": "oklch(0.26468 0.020969 313.385)",
            "secondary": "oklch(0.312798 0.029894 313.204)",
            "accentSurface": "oklch(0.362171 0.048435 307.981)",
            "border": "oklch(0.265107 0.015111 302.987)",
            "input": "oklch(0.267346 0.02956 340.765)",
            "text": "oklch(0.980333 0.005618 308.431)",
            "textMuted": "oklch(0.871299 0.029608 339.77)",
            "accent": "oklch(0.592023 0.220229 359.776)",
            "accentForeground": "oklch(0.98 0.01 339.77)",
            "focus": "oklch(0.592023 0.220229 359.776)",
            "error": "oklch(0.655108 0.221148 23.473)",
            "warning": "oklch(0.768595 0.164682 70.08)",
            "codeBackground": "oklch(0.229954 0.01913 308.151)",
            "codeForeground": "oklch(0.980333 0.005618 308.431)",
        ]
    )

    static let grove = T3ThemeDefinition(
        id: "grove",
        name: "Grove",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "oklch(0.971849 0.006739 156.925)",
            "toolbar": "oklch(0.971849 0.006739 156.925)",
            "toolbarBorder": "oklch(0.901483 0.025792 162.893)",
            "sidebar": "oklch(0.931731 0.017633 161.269)",
            "sidebarForeground": "oklch(0.222003 0.03479 328.979)",
            "sidebarMutedForeground": "oklch(0.51 0.018 162)",
            "sidebarRowHover": "oklch(0.89 0.028 162)",
            "sidebarRowSelected": "oklch(0.84 0.04 161)",
            "sidebarBorder": "oklch(0.861731 0.01564 166.088)",
            "surface": "oklch(0.971849 0.006739 156.925)",
            "surfaceRaised": "oklch(0.947748 0.004628 159.403)",
            "surfaceOverlay": "oklch(0.930656 0.003382 159.754)",
            "muted": "oklch(0.941796 0.014933 160.531)",
            "secondary": "oklch(0.931731 0.017633 161.269)",
            "accentSurface": "oklch(0.901483 0.025792 162.893)",
            "border": "oklch(0.861731 0.01564 166.088)",
            "input": "oklch(0.826658 0.019937 165.415)",
            "text": "oklch(0.222003 0.03479 328.979)",
            "textMuted": "oklch(0.538748 0.01614 328.575)",
            "accent": "oklch(0.525629 0.114911 157.878)",
            "accentForeground": "oklch(0.990339 0.008411 325.64)",
            "focus": "oklch(0.525629 0.114911 157.878)",
            "error": "oklch(0.637823 0.237287 25.436)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.954791 0.005232 158.654)",
            "codeForeground": "oklch(0.222003 0.03479 328.979)",
        ],
        darkColors: [
            "canvas": "oklch(0.260865 0.02152 162.75)",
            "toolbar": "oklch(0.260865 0.02152 162.75)",
            "toolbarBorder": "oklch(0.464636 0.066083 158.72)",
            "sidebar": "oklch(0.309925 0.032827 160.944)",
            "sidebarForeground": "oklch(0.990339 0.008411 325.64)",
            "sidebarMutedForeground": "oklch(0.711387 0.007643 175.89)",
            "sidebarRowHover": "oklch(0.374959 0.047124 159.686)",
            "sidebarRowSelected": "oklch(0.437466 0.060406 158.958)",
            "sidebarBorder": "oklch(0.569253 0.015933 167.062)",
            "surface": "oklch(0.260865 0.02152 162.75)",
            "surfaceRaised": "oklch(0.363192 0.016572 165.32)",
            "surfaceOverlay": "oklch(0.411828 0.014378 166.627)",
            "muted": "oklch(0.339728 0.039456 160.274)",
            "secondary": "oklch(0.380487 0.048313 159.608)",
            "accentSurface": "oklch(0.437021 0.060312 158.962)",
            "border": "oklch(0.457475 0.044046 160.971)",
            "input": "oklch(0.519849 0.049896 160.863)",
            "text": "oklch(0.990339 0.008411 325.64)",
            "textMuted": "oklch(0.666747 0.004239 187.292)",
            "accent": "oklch(0.796228 0.133058 157.319)",
            "accentForeground": "oklch(0.222003 0.03479 328.979)",
            "focus": "oklch(0.796228 0.133058 157.319)",
            "error": "oklch(0.655108 0.221148 23.473)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.312979 0.018942 164.082)",
            "codeForeground": "oklch(0.990339 0.008411 325.64)",
        ]
    )

    static let ocean = T3ThemeDefinition(
        id: "ocean",
        name: "Ocean",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "oklch(0.974199 0.002856 241.597)",
            "toolbar": "oklch(0.974199 0.002856 241.597)",
            "toolbarBorder": "oklch(0.91295 0.018827 241.836)",
            "sidebar": "oklch(0.939254 0.01193 241.729)",
            "sidebarForeground": "oklch(0.222003 0.03479 328.979)",
            "sidebarMutedForeground": "oklch(0.52 0.02 250)",
            "sidebarRowHover": "oklch(0.89 0.025 242)",
            "sidebarRowSelected": "oklch(0.84 0.038 242)",
            "sidebarBorder": "oklch(0.867646 0.013482 252.362)",
            "surface": "oklch(0.974199 0.002856 241.597)",
            "surfaceRaised": "oklch(0.951058 0.002962 258.339)",
            "surfaceOverlay": "oklch(0.934442 0.003181 269.1)",
            "muted": "oklch(0.948004 0.009649 241.695)",
            "secondary": "oklch(0.939254 0.01193 241.729)",
            "accentSurface": "oklch(0.91295 0.018827 241.836)",
            "border": "oklch(0.867646 0.013482 252.362)",
            "input": "oklch(0.832939 0.017389 252.598)",
            "text": "oklch(0.222003 0.03479 328.979)",
            "textMuted": "oklch(0.541555 0.017468 323.531)",
            "accent": "oklch(0.536684 0.120219 247.01)",
            "accentForeground": "oklch(0.990339 0.008411 325.64)",
            "focus": "oklch(0.536684 0.120219 247.01)",
            "error": "oklch(0.637823 0.237287 25.436)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.957701 0.002863 253.688)",
            "codeForeground": "oklch(0.222003 0.03479 328.979)",
        ],
        darkColors: [
            "canvas": "oklch(0.244324 0.025279 248.13)",
            "toolbar": "oklch(0.244324 0.025279 248.13)",
            "toolbarBorder": "oklch(0.438411 0.048436 248.463)",
            "sidebar": "oklch(0.292338 0.036922 246.512)",
            "sidebarForeground": "oklch(0.990339 0.008411 325.64)",
            "sidebarMutedForeground": "oklch(0.68 0.015 265)",
            "sidebarRowHover": "oklch(0.35 0.05 245)",
            "sidebarRowSelected": "oklch(0.411457 0.06378 245.059)",
            "sidebarBorder": "oklch(0.52 0.025 252)",
            "surface": "oklch(0.244324 0.025279 248.13)",
            "surfaceRaised": "oklch(0.351283 0.020967 253.719)",
            "surfaceOverlay": "oklch(0.401763 0.018864 257.338)",
            "muted": "oklch(0.320497 0.04347 245.973)",
            "secondary": "oklch(0.358774 0.05218 245.479)",
            "accentSurface": "oklch(0.411457 0.06378 245.059)",
            "border": "oklch(0.438411 0.048436 248.463)",
            "input": "oklch(0.499567 0.054566 248.728)",
            "text": "oklch(0.990339 0.008411 325.64)",
            "textMuted": "oklch(0.651202 0.013853 277.694)",
            "accent": "oklch(0.761591 0.11564 242.712)",
            "accentForeground": "oklch(0.222003 0.03479 328.979)",
            "focus": "oklch(0.761591 0.11564 242.712)",
            "error": "oklch(0.655108 0.221148 23.473)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.298643 0.022989 250.903)",
            "codeForeground": "oklch(0.990339 0.008411 325.64)",
        ]
    )

    static let ember = T3ThemeDefinition(
        id: "ember",
        name: "Ember",
        defaultAppearance: .dark,
        lightColors: [
            "canvas": "oklch(0.976548 0.004651 56.345)",
            "toolbar": "oklch(0.976548 0.004651 56.345)",
            "toolbarBorder": "oklch(0.916455 0.019184 46.161)",
            "sidebar": "oklch(0.942254 0.012798 48.033)",
            "sidebarForeground": "oklch(0.222003 0.03479 328.979)",
            "sidebarMutedForeground": "oklch(0.53 0.016 40)",
            "sidebarRowHover": "oklch(0.89 0.025 46)",
            "sidebarRowSelected": "oklch(0.84 0.04 45)",
            "sidebarBorder": "oklch(0.873828 0.014933 43.39)",
            "surface": "oklch(0.976548 0.004651 56.345)",
            "surfaceRaised": "oklch(0.954082 0.003386 38.807)",
            "surfaceOverlay": "oklch(0.937828 0.002976 17.277)",
            "muted": "oklch(0.950836 0.010718 49.048)",
            "secondary": "oklch(0.942254 0.012798 48.033)",
            "accentSurface": "oklch(0.916455 0.019184 46.161)",
            "border": "oklch(0.873828 0.014933 43.39)",
            "input": "oklch(0.840749 0.019168 43.806)",
            "text": "oklch(0.222003 0.03479 328.979)",
            "textMuted": "oklch(0.546949 0.016066 332.927)",
            "accent": "oklch(0.531157 0.126894 42.196)",
            "accentForeground": "oklch(0.990339 0.008411 325.64)",
            "focus": "oklch(0.531157 0.126894 42.196)",
            "error": "oklch(0.637823 0.237287 25.436)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.960516 0.003707 43.314)",
            "codeForeground": "oklch(0.222003 0.03479 328.979)",
        ],
        darkColors: [
            "canvas": "oklch(0.254791 0.018181 36.124)",
            "toolbar": "oklch(0.254791 0.018181 36.124)",
            "toolbarBorder": "oklch(0.449439 0.044575 43.479)",
            "sidebar": "oklch(0.302927 0.029855 43.249)",
            "sidebarForeground": "oklch(0.990339 0.008411 325.64)",
            "sidebarMutedForeground": "oklch(0.70 0.012 35)",
            "sidebarRowHover": "oklch(0.36 0.045 45)",
            "sidebarRowSelected": "oklch(0.428286 0.060812 48.554)",
            "sidebarBorder": "oklch(0.52 0.025 44)",
            "surface": "oklch(0.254791 0.018181 36.124)",
            "surfaceRaised": "oklch(0.354032 0.01564 26.809)",
            "surfaceOverlay": "oklch(0.402193 0.014658 19.653)",
            "muted": "oklch(0.332629 0.03728 45.28)",
            "secondary": "oklch(0.372892 0.047281 47.003)",
            "accentSurface": "oklch(0.428286 0.060812 48.554)",
            "border": "oklch(0.449439 0.044575 43.479)",
            "input": "oklch(0.511257 0.050794 44.361)",
            "text": "oklch(0.990339 0.008411 325.64)",
            "textMuted": "oklch(0.658482 0.009964 358.316)",
            "accent": "oklch(0.75248 0.11906 50.252)",
            "accentForeground": "oklch(0.222003 0.03479 328.979)",
            "focus": "oklch(0.75248 0.11906 50.252)",
            "error": "oklch(0.655108 0.221148 23.473)",
            "warning": "oklch(0.772406 0.172798 65.367)",
            "codeBackground": "oklch(0.305298 0.016969 31.335)",
            "codeForeground": "oklch(0.990339 0.008411 325.64)",
        ]
    )
}
