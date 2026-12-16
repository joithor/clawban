import SwiftUI
import AppKit

// The claw from the app icon, as one flat mark. It means "something has hold of this card": the user, while they drag
// it, or an agent, while it works. Keep it to that; it isn't decoration.

/// The claw's lines in a 24 × 24 box, y down. `open` is 0 for closed on something, 1 for wide open.
enum ClawGeometry {
    static let box: CGFloat = 24
    /// How thick the arms are drawn, in box units.
    static let lineWidth: CGFloat = 2.6

    static func transform(in rect: CGRect) -> CGAffineTransform {
        let s = min(rect.width, rect.height) / box
        return CGAffineTransform(translationX: rect.midX - box / 2 * s, y: rect.midY - box / 2 * s).scaledBy(x: s, y: s)
    }

    /// The cable's end and the head the arms hang from; filled.
    static func head() -> CGPath {
        let p = CGMutablePath()
        p.addRect(CGRect(x: 10.9, y: 0, width: 2.2, height: 4))
        p.addRoundedRect(in: CGRect(x: 7.5, y: 3, width: 9, height: 6.4), cornerWidth: 2.6, cornerHeight: 2.6)
        return p
    }

    /// How far each tip is from the middle, in box units.
    static func tipOffset(open: CGFloat) -> CGFloat { arms(open: open).currentPoint.x - box / 2 }

    /// Both arms, shoulder to elbow to tip; stroked. Each turns around its shoulder.
    static func arms(open: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for side: CGFloat in [-1, 1] {
            let shoulder = CGPoint(x: 12 + side * 3, y: 9)
            let angle = -side * open * 0.42
            func turned(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let dx = side * x, dy = y
                return CGPoint(x: shoulder.x + dx * cos(angle) - dy * sin(angle),
                               y: shoulder.y + dx * sin(angle) + dy * cos(angle))
            }
            p.move(to: shoulder)
            p.addLine(to: turned(4.2, 4.6))
            p.addLine(to: turned(0.6, 12))
        }
        return p
    }
}

private struct ClawHead: Shape {
    func path(in rect: CGRect) -> Path { Path(ClawGeometry.head()).applying(ClawGeometry.transform(in: rect)) }
}

private struct ClawArms: Shape {
    var open: CGFloat
    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }
    func path(in rect: CGRect) -> Path { Path(ClawGeometry.arms(open: open)).applying(ClawGeometry.transform(in: rect)) }
}

// MARK: Carrying a card

extension EnvironmentValues {
    /// How hard the claw grips the card this view is in: 0 let go, 1 held. Nil for a card no claw carries.
    @Entry var clawGrip: CGFloat?
}

/// Hangs a card from the claw: it closes on the card's top edge as it lifts, denting it, and opens as it lands.
struct CarriedByClaw: ViewModifier {
    /// The card is springing into its place: let go.
    var releasing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var closed = false

    func body(content: Content) -> some View {
        let held = !releasing && (closed || reduceMotion)
        content
            .environment(\.clawGrip, held ? 1 : 0)
            .overlay(alignment: .top) { CarryingClaw(open: held ? CarryingClaw.holding : 1).opacity(releasing ? 0 : 1) }
            .onAppear { withAnimation(.spring(response: 0.28, dampingFraction: 0.62)) { closed = true } }
    }
}

/// The big claw with its cable, placed so the tips reach over the top edge of the card it overlays.
struct CarryingClaw: View {
    var open: CGFloat
    /// Hangs from a `HoistCable`: its own cable doesn't fade out.
    var hoisted = false

    static let size: CGFloat = 46
    /// How far the box reaches over the card's edge; the tips end about 6 pt above its bottom.
    static let grip: CGFloat = 14
    fileprivate static let cable: CGFloat = 34
    fileprivate static let cableWidth = size / ClawGeometry.box * 2.2

    /// The top of the cable, in the card's unit space: what the card swings from.
    static func pivot(cardHeight: CGFloat) -> UnitPoint {
        UnitPoint(x: 0.5, y: (grip - size - cable) / max(cardHeight, 1))
    }

    /// How open the claw stays around a card: the card keeps the fingers from closing.
    static let holding: CGFloat = 0.35
    /// Where the fingers press, left and right of the card's middle.
    static let fingerOffset: CGFloat = ClawGeometry.tipOffset(open: holding) * size / ClawGeometry.box

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [Theme.accent.opacity(hoisted ? 1 : 0), Theme.accent], startPoint: .top, endPoint: .bottom)
                .frame(width: Self.cableWidth, height: Self.cable)
            ZStack {
                ClawArms(open: open)
                    .stroke(style: StrokeStyle(lineWidth: ClawGeometry.lineWidth * Self.size / ClawGeometry.box,
                                               lineCap: .round, lineJoin: .round))
                ClawHead()
            }
            .foregroundStyle(Theme.accent)
            .frame(width: Self.size, height: Self.size)
        }
        .compositingGroup()
        .shadow(color: .black.opacity(Theme.shadowOpacity(0.3)), radius: 2, y: 1)
        .offset(y: Self.grip - Self.size - Self.cable)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The long cable above a claw the app works itself: from where the claw swings up past the top of the board.
struct HoistCable: View {
    private static let length: CGFloat = 3000

    var body: some View {
        Rectangle().fill(Theme.accent)
            .frame(width: CarryingClaw.cableWidth, height: Self.length)
            // Takes no room, so it never sizes the card it overlays.
            .frame(height: 0, alignment: .bottom)
            .offset(y: CarryingClaw.grip - CarryingClaw.size - CarryingClaw.cable + 1)
    }
}

/// A card's outline with its top edge pushed in under each of the claw's fingers.
struct DentedCardShape: Shape {
    static let depth: CGFloat = 8
    /// How wide each dent spreads (a bell curve's sigma).
    private static let spread: CGFloat = 4.8

    var cornerRadius: CGFloat = 9
    var grip: CGFloat
    var animatableData: CGFloat {
        get { grip }
        set { grip = newValue }
    }

    /// How far the edge is pushed in, `x` from the card's middle.
    static func dent(at x: CGFloat, grip: CGFloat) -> CGFloat {
        func bell(_ d: CGFloat) -> CGFloat { exp(-d * d / (2 * spread * spread)) }
        return depth * max(grip, 0) * (bell(x - CarryingClaw.fingerOffset) + bell(x + CarryingClaw.fingerOffset))
    }

    func path(in rect: CGRect) -> Path {
        let card = RoundedRectangle(cornerRadius: cornerRadius).path(in: rect)
        guard grip > 0.01 else { return card }
        let reach = CarryingClaw.fingerOffset + Self.spread * 4
        var bite = Path()
        bite.move(to: CGPoint(x: rect.midX - reach, y: rect.minY - 2))
        for x in stride(from: -reach, through: reach, by: 0.5) {
            bite.addLine(to: CGPoint(x: rect.midX + x, y: rect.minY + Self.dent(at: x, grip: grip)))
        }
        bite.addLine(to: CGPoint(x: rect.midX + reach, y: rect.minY - 2))
        bite.closeSubpath()
        return card.subtracting(bite)
    }
}

/// The shade on a card where the fingers press it in. Goes behind the card's text.
struct DentShade: View {
    var grip: CGFloat

    var body: some View {
        let shape = DentedCardShape(grip: grip)
        shape.stroke(.black.opacity(Theme.shadowOpacity(0.6) * min(max(grip, 0), 1)), lineWidth: 9).blur(radius: 3)
            .mask(alignment: .top) {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3),
                                       .init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 76, height: 28)
            }
            .clipShape(shape)
    }
}

// MARK: An agent has the card

/// A small claw on a card an agent has. It works (opens and closes) while the agent runs and just holds on while the
/// agent waits for something. Core Animation, like the other looping effects, so it costs the main thread nothing.
struct AgentClaw: NSViewRepresentable {
    var working = true
    var color: Color = Theme.textDim
    var size: CGFloat = 14

    func makeNSView(context: Context) -> AgentClawView { AgentClawView(frame: .zero) }

    func updateNSView(_ view: AgentClawView, context: Context) {
        view.configure(color: NSColor(color).cgColor, working: working)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentClawView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class AgentClawView: EffectView {
    private let head = CAShapeLayer()
    private let arms = CAShapeLayer()
    private var working = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        arms.fillColor = nil
        arms.lineCap = .round
        arms.lineJoin = .round
        layer?.addSublayer(arms)
        layer?.addSublayer(head)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: CGColor, working: Bool) {
        head.fillColor = color
        arms.strokeColor = color
        guard self.working != working else { return }
        self.working = working
        restart()
    }

    private func path(open: CGFloat) -> CGPath? {
        var t = ClawGeometry.transform(in: bounds)
        return ClawGeometry.arms(open: open).copy(using: &t)
    }

    override func layoutEffect() {
        var t = ClawGeometry.transform(in: bounds)
        head.path = ClawGeometry.head().copy(using: &t)
        arms.path = path(open: 0)
        arms.lineWidth = ClawGeometry.lineWidth * min(bounds.width, bounds.height) / ClawGeometry.box
        restart()  // The loop holds paths in the old size.
    }

    private func restart() {
        arms.removeAnimation(forKey: "grab")
        startAnimations()
    }

    override func startAnimations() {
        guard working, bounds.width > 0, arms.animation(forKey: "grab") == nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let a = CABasicAnimation(keyPath: "path")
        a.fromValue = path(open: 0)
        a.toValue = path(open: 1)
        a.duration = 0.75
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        arms.add(a, forKey: "grab")
    }
}
