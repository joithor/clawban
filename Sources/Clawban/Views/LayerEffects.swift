import SwiftUI
import AppKit

// Looping animations as Core Animation layers. A CABasicAnimation runs in the render server, so a
// working card costs the app no per-frame work. The old versions were SwiftUI TimelineViews at 30 fps
// (one conic gradient shaded on the CPU per working card), which kept the main thread re-evaluating
// and re-laying out the window all the time, even when nothing was happening.

private func cgColor(_ c: Color, alpha: CGFloat = 1) -> CGColor {
    let base = NSColor(c).cgColor
    return base.copy(alpha: base.alpha * alpha) ?? base
}

private extension CALayer {
    /// Adds the animation unless it is already running (views can lose theirs when they move windows).
    func ensureAnimation(_ key: String, _ make: () -> CAAnimation) {
        if animation(forKey: key) == nil { add(make(), forKey: key) }
    }
}

private func loop(_ keyPath: String, from: Any, to: Any, duration: CFTimeInterval,
                  timing: CAMediaTimingFunctionName = .linear, autoreverses: Bool = false) -> CABasicAnimation {
    let a = CABasicAnimation(keyPath: keyPath)
    a.fromValue = from
    a.toValue = to
    a.duration = duration
    a.repeatCount = .infinity
    a.autoreverses = autoreverses
    a.timingFunction = CAMediaTimingFunction(name: timing)
    return a
}

/// Base for the layer-backed effect views: never takes clicks, lays its layers out without implicit animation.
class EffectView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        relayout()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startAnimations() }
    }

    private func relayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutEffect()
        CATransaction.commit()
    }

    func layoutEffect() {}
    func startAnimations() {}
}

private func roundedPath(_ bounds: CGRect, radius: CGFloat, inset: CGFloat) -> CGPath {
    let r = bounds.insetBy(dx: inset, dy: inset)
    let cr = max(0, min(radius - inset, min(r.width, r.height) / 2))
    return CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
}

// MARK: Spinner

/// Small spinning arc, the "working" indicator.
struct Spinner: NSViewRepresentable {
    var color: Color = Theme.blue
    var size: CGFloat = 10
    var lineWidth: CGFloat = 1.8

    func makeNSView(context: Context) -> SpinnerView { SpinnerView(frame: .zero) }

    func updateNSView(_ view: SpinnerView, context: Context) {
        view.configure(color: cgColor(color), lineWidth: lineWidth)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SpinnerView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class SpinnerView: EffectView {
    private let arc = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        arc.fillColor = nil
        arc.lineCap = .round
        layer?.addSublayer(arc)
        startAnimations()
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: CGColor, lineWidth: CGFloat) {
        arc.strokeColor = color
        arc.lineWidth = lineWidth
    }

    override func layoutEffect() {
        let w = bounds.width, h = bounds.height
        arc.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        arc.position = CGPoint(x: w / 2, y: h / 2)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: w / 2, y: h / 2), radius: min(w, h) / 2,
                    startAngle: 0.12 * 2 * .pi, endAngle: 0.78 * 2 * .pi, clockwise: false)
        arc.path = path
    }

    override func startAnimations() {
        arc.ensureAnimation("spin") { loop("transform.rotation.z", from: 0, to: -2 * Double.pi, duration: 0.9) }
    }
}

// MARK: Running border

/// A comet of light running around the card's border while an agent works on it.
struct RunningBorder: NSViewRepresentable {
    var color: Color
    var cornerRadius: CGFloat = 9

    func makeNSView(context: Context) -> RunningBorderView { RunningBorderView(frame: .zero) }

    func updateNSView(_ view: RunningBorderView, context: Context) {
        view.configure(color: color, radius: cornerRadius)
    }
}

final class RunningBorderView: EffectView {
    private let base = CAShapeLayer()
    private let host = CALayer()
    private let ring = CAShapeLayer()
    private let comet = CAGradientLayer()
    private var radius: CGFloat = 9

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        base.fillColor = nil
        base.lineWidth = 1
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 1.6
        comet.type = .conic
        comet.startPoint = CGPoint(x: 0.5, y: 0.5)
        comet.endPoint = CGPoint(x: 0.5, y: 1)
        comet.locations = [0, 0.62, 0.9, 0.95, 1]
        host.mask = ring
        host.addSublayer(comet)
        layer?.addSublayer(base)
        layer?.addSublayer(host)
        startAnimations()
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: Color, radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let clear = cgColor(color, alpha: 0)
        comet.colors = [clear, clear, cgColor(color), NSColor.white.withAlphaComponent(0.9).cgColor, clear]
        base.strokeColor = cgColor(color, alpha: 0.28)
        if self.radius != radius {
            self.radius = radius
            layoutEffect()
        }
        CATransaction.commit()
    }

    override func layoutEffect() {
        let b = bounds
        base.frame = b
        base.path = roundedPath(CGRect(origin: .zero, size: b.size), radius: radius, inset: 0.5)
        host.frame = b
        ring.frame = host.bounds
        ring.path = roundedPath(CGRect(origin: .zero, size: b.size), radius: radius, inset: 0.8)
        // A square that always covers the card, so the sweep stays a full circle while it turns.
        let d = hypot(b.width, b.height)
        comet.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        comet.position = CGPoint(x: b.width / 2, y: b.height / 2)
    }

    override func startAnimations() {
        comet.ensureAnimation("sweep") { loop("transform.rotation.z", from: 0, to: -2 * Double.pi, duration: 2.4) }
    }
}

// MARK: Breathing glow

/// A soft glow that breathes, for cards waiting on you.
struct BreathingGlow: NSViewRepresentable {
    var color: Color
    var cornerRadius: CGFloat = 9

    func makeNSView(context: Context) -> GlowView { GlowView(frame: .zero) }

    func updateNSView(_ view: GlowView, context: Context) {
        view.configure(color: color, radius: cornerRadius)
    }
}

final class GlowView: EffectView {
    private let glow = CAShapeLayer()
    private var radius: CGFloat = 9

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        glow.fillColor = nil
        glow.lineWidth = 1.3
        glow.shadowOffset = .zero
        glow.shadowRadius = 9
        glow.shadowOpacity = 0.45
        layer?.addSublayer(glow)
        startAnimations()
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: Color, radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.strokeColor = cgColor(color, alpha: 0.95)
        glow.shadowColor = cgColor(color)
        if self.radius != radius {
            self.radius = radius
            layoutEffect()
        }
        CATransaction.commit()
    }

    override func layoutEffect() {
        glow.frame = bounds
        glow.path = roundedPath(CGRect(origin: .zero, size: bounds.size), radius: radius, inset: 0.65)
    }

    override func startAnimations() {
        glow.ensureAnimation("breathe") {
            loop("opacity", from: 0.45, to: 1.0, duration: 1.3, timing: .easeInEaseOut, autoreverses: true)
        }
    }
}

// MARK: Pulse dot

/// A dot that pulses outward.
struct PulseDot: NSViewRepresentable {
    var color: Color
    var size: CGFloat = 7

    func makeNSView(context: Context) -> PulseDotView { PulseDotView(frame: .zero) }

    func updateNSView(_ view: PulseDotView, context: Context) {
        view.configure(color: color)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulseDotView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class PulseDotView: EffectView {
    private let ring = CALayer()
    private let dot = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.addSublayer(ring)
        layer?.addSublayer(dot)
        startAnimations()
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: Color) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.backgroundColor = cgColor(color, alpha: 0.35)
        dot.backgroundColor = cgColor(color)
        CATransaction.commit()
    }

    override func layoutEffect() {
        let s = min(bounds.width, bounds.height)
        let r = CGRect(x: (bounds.width - s) / 2, y: (bounds.height - s) / 2, width: s, height: s)
        for l in [ring, dot] {
            l.frame = r
            l.cornerRadius = s / 2
        }
    }

    override func startAnimations() {
        ring.ensureAnimation("pulse") {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 2.4
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.8
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 1.2
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            return group
        }
    }
}

// MARK: Sweeping band (shimmer, loading bar)

/// A gradient band that slides across the view, clipped to its bounds.
private struct SweepingBand: NSViewRepresentable {
    var color: Color
    var peakAlpha: CGFloat
    var widthFraction: CGFloat
    var from: CGFloat   // band centre at the start, as a fraction of the width
    var to: CGFloat
    var duration: CFTimeInterval
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> BandView { BandView(frame: .zero) }

    func updateNSView(_ view: BandView, context: Context) {
        view.configure(color: cgColor(color, alpha: peakAlpha), clear: cgColor(color, alpha: 0),
                       widthFraction: widthFraction, from: from, to: to, duration: duration, cornerRadius: cornerRadius)
    }
}

final class BandView: EffectView {
    private let band = CAGradientLayer()
    private var widthFraction: CGFloat = 0.5
    private var from: CGFloat = 0
    private var to: CGFloat = 1
    private var duration: CFTimeInterval = 1.4
    private var laidOutWidth: CGFloat = -1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.masksToBounds = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(band)
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: CGColor, clear: CGColor, widthFraction: CGFloat, from: CGFloat, to: CGFloat,
                   duration: CFTimeInterval, cornerRadius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.colors = [clear, color, clear]
        layer?.cornerRadius = cornerRadius
        if (self.widthFraction, self.from, self.to, self.duration) != (widthFraction, from, to, duration) {
            self.widthFraction = widthFraction
            self.from = from
            self.to = to
            self.duration = duration
            laidOutWidth = -1
            layoutEffect()
        }
        CATransaction.commit()
    }

    override func layoutEffect() {
        let w = bounds.width, h = bounds.height
        band.bounds = CGRect(x: 0, y: 0, width: w * widthFraction, height: h)
        band.position = CGPoint(x: w * from, y: h / 2)
        guard w != laidOutWidth else { return }
        laidOutWidth = w
        band.removeAnimation(forKey: "sweep")
        startAnimations()
    }

    override func startAnimations() {
        let w = bounds.width
        guard w > 0 else { return }
        band.ensureAnimation("sweep") { loop("position.x", from: w * from, to: w * to, duration: duration) }
    }
}

// MARK: Shimmer, loading bar

/// A light band sweeping across, for anything that is loading or starting.
struct Shimmer: ViewModifier {
    var active = true
    var cornerRadius: CGFloat = 9
    func body(content: Content) -> some View {
        content.overlay {
            if active {
                SweepingBand(color: Theme.ink, peakAlpha: 0.09, widthFraction: 0.6, from: -0.3, to: 1.3,
                             duration: 1.4, cornerRadius: cornerRadius)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func shimmer(_ active: Bool = true, cornerRadius: CGFloat = 9) -> some View { modifier(Shimmer(active: active, cornerRadius: cornerRadius)) }
}

/// Indeterminate progress line, for syncing.
struct LoadingBar: View {
    var color: Color = Theme.blue
    var body: some View {
        SweepingBand(color: color, peakAlpha: 1, widthFraction: 0.35, from: -0.175, to: 1.175,
                     duration: 1.2, cornerRadius: 1)
            .frame(height: 2)
            .allowsHitTesting(false)
    }
}
