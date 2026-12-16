import SwiftUI

/// The block in a column's header. In a Done column it pops and throws the app icon's three little lines each time a
/// card comes to rest there. Its own view, so an arrival re-renders only this and not the column.
/// Nothing arrives with Reduce Motion on (see `CardFlights.cardsMoved`), so it stays still then.
struct HeaderBlock: View {
    var column: BoardColumn
    var flights: CardFlights

    var body: some View {
        if column.role == .done {
            ColumnBlock(column: column)
                .keyframeAnimator(initialValue: 0.0, trigger: flights.arrivals[column.id, default: 0]) { block, time in
                    block.scaleEffect(DoneSpark.scale(at: time)).overlay { SparkLines(time: time) }
                } keyframes: { _ in
                    MoveKeyframe(0)
                    LinearKeyframe(DoneSpark.duration, duration: DoneSpark.duration)
                }
        } else {
            ColumnBlock(column: column)
        }
    }
}

/// How the spark looks at a time after the card came to rest; no state. It's at rest at both ends.
enum DoneSpark {
    static let duration = 0.7

    struct Line: Equatable {
        var length: CGFloat
        /// From the block's center.
        var distance: CGFloat
        var opacity: Double
    }

    /// Up, a little under, and back to 1.
    static func scale(at t: Double) -> Double {
        guard t > 0, t < duration else { return 1 }
        return 1 + 0.95 * exp(-7 * t) * sin(15 * t) * (1 - t / duration)
    }

    /// The middle line (1) goes first, the outer two (0, 2) just after it.
    static func line(_ index: Int, at t: Double) -> Line? {
        let p = (t - (index == 1 ? 0.06 : 0.09)) / 0.5
        guard p > 0, p < 1 else { return nil }
        return Line(length: 5 * sin(.pi * p), distance: 9 + 6.5 * (1 - pow(1 - p, 3)), opacity: 1 - pow(p, 4))
    }
}

private struct SparkLines: View {
    var time: Double

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                if let line = DoneSpark.line(i, at: time) {
                    Capsule().fill(Theme.spark)
                        .frame(width: 2, height: line.length)
                        .offset(y: -line.distance)
                        .rotationEffect(.degrees(Double(i - 1) * 38))
                        .opacity(line.opacity)
                }
            }
        }
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
