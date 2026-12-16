import XCTest
@testable import Clawban

final class ClawTests: XCTestCase {
    private func points(_ path: CGPath) -> [CGPoint] {
        var out: [CGPoint] = []
        path.applyWithBlock { out.append($0.pointee.points[0]) }
        return out
    }

    /// Opening spreads the tips, closing never crosses them, and both poses stay inside the mark's box.
    func testArmsOpenOutwardAndStayInTheBox() {
        let closed = points(ClawGeometry.arms(open: 0)), open = points(ClawGeometry.arms(open: 1))
        XCTAssertEqual(closed.count, 6)
        XCTAssertEqual(open.count, closed.count)  // Core Animation only blends paths with the same points.
        func gap(_ p: [CGPoint]) -> CGFloat { p[5].x - p[2].x }
        XCTAssertGreaterThan(gap(closed), 0)
        XCTAssertGreaterThan(gap(open), gap(closed) + 4)
        let box = CGRect(x: 0, y: 0, width: ClawGeometry.box, height: ClawGeometry.box)
            .insetBy(dx: ClawGeometry.lineWidth / 2, dy: ClawGeometry.lineWidth / 2)
        for p in closed + open { XCTAssertTrue(box.contains(p), "\(p)") }
    }

    /// Moves the pointer at a steady speed (pt/s) and returns where the lean ends up.
    private func lean(_ swing: inout CardSwing, speed: CGFloat, from start: TimeInterval = 0) -> Double {
        var tilt = 0.0
        for i in 0..<30 {
            let t = start + Double(i) / 60
            tilt = swing.moved(to: speed * t, at: t)
        }
        return tilt
    }

    func testCardTrailsBehindThePointer() {
        var right = CardSwing(), left = CardSwing(), slow = CardSwing(), fast = CardSwing()
        let r = lean(&right, speed: 600)
        XCTAssertGreaterThan(r, 3)  // Clockwise: the bottom stays behind on the left.
        XCTAssertEqual(lean(&left, speed: -600), -r, accuracy: 0.001)
        XCTAssertLessThan(lean(&slow, speed: 100), r)
        XCTAssertEqual(lean(&fast, speed: 9000), CardSwing.maxTilt)
    }

    func testAPauseForgetsTheOldSpeed() {
        var swing = CardSwing()
        _ = lean(&swing, speed: 900)
        let x = 900 * 29.0 / 60
        XCTAssertEqual(swing.moved(to: x, at: 2), 0, accuracy: 0.001)
    }

    /// The card gives way right under the closed fingers, and only there.
    func testDentsSitUnderTheFingers() {
        let finger = CarryingClaw.fingerOffset
        XCTAssertEqual(DentedCardShape.dent(at: finger, grip: 1), DentedCardShape.depth, accuracy: 0.1)
        XCTAssertEqual(DentedCardShape.dent(at: -finger, grip: 1), DentedCardShape.depth, accuracy: 0.1)
        XCTAssertLessThan(DentedCardShape.dent(at: 0, grip: 1), DentedCardShape.depth / 3)

        let rect = CGRect(x: 0, y: 0, width: 276, height: 70)
        let held = DentedCardShape(grip: 1).path(in: rect), free = DentedCardShape(grip: 0).path(in: rect)
        let pressed = CGPoint(x: rect.midX + finger, y: 4)
        XCTAssertFalse(held.contains(pressed))
        XCTAssertTrue(free.contains(pressed))
        XCTAssertTrue(held.contains(CGPoint(x: 60, y: 2)))
        XCTAssertEqual(held.boundingRect.width, rect.width, accuracy: 0.5)
    }
}
