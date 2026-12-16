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

/// Cards that move without the user are carried by the claw (`CardFlights`).
@MainActor
final class CardFlightTests: XCTestCase {
    private let column = CGRect(x: 320, y: 12, width: 292, height: 600)
    private let size = CGSize(width: 276, height: 80)

    func testLandsOnTheCardsRowWhenItIsInSight() {
        let row = CGRect(x: 328, y: 140, width: 276, height: 90)
        XCTAssertEqual(FlightPlan.landing(card: row, column: column, size: size),
                       .init(origin: row.origin, visible: true))
    }

    func testARowOutOfSightLandsAtTheNearEndOfItsColumn() {
        let top = FlightPlan.Landing(origin: CGPoint(x: 328, y: 56), visible: false)
        XCTAssertEqual(FlightPlan.landing(card: nil, column: column, size: size), top)
        XCTAssertEqual(FlightPlan.landing(card: CGRect(x: 328, y: -300, width: 276, height: 80), column: column, size: size), top)
        let below = FlightPlan.landing(card: CGRect(x: 328, y: 900, width: 276, height: 80), column: column, size: size)
        XCTAssertEqual(below, .init(origin: CGPoint(x: 328, y: 532), visible: false))
        // A collapsed strip: centered on it.
        let strip = CGRect(x: 320, y: 12, width: 42, height: 600)
        XCTAssertEqual(FlightPlan.landing(card: nil, column: strip, size: size)?.origin.x, 341 - 138)
    }

    func testAColumnOffTheBoardHasNoLanding() {
        XCTAssertNil(FlightPlan.landing(card: nil, column: nil, size: size))
    }

    func testArrivalsCountPerColumnAndSkipCardsThatLeftTheBoard() {
        let flights = CardFlights(frames: BoardFrameRegistry())
        let done = UUID(), other = UUID()
        flights.arrived(in: done)
        flights.arrived(in: done)
        flights.arrived(in: other)
        flights.arrived(in: nil)
        XCTAssertEqual(flights.arrivals, [done: 2, other: 1])
    }

    /// The spark leaves nothing behind: before and after it, the block is its normal size and there are no lines.
    func testDoneSparkStartsAndEndsAtRest() {
        for t in [0, DoneSpark.duration] {
            XCTAssertEqual(DoneSpark.scale(at: t), 1)
            for i in 0..<3 { XCTAssertNil(DoneSpark.line(i, at: t)) }
        }
        XCTAssertGreaterThan(DoneSpark.scale(at: 0.08), 1.3)
        XCTAssertNotNil(DoneSpark.line(1, at: 0.25))
        XCTAssertEqual(DoneSpark.line(0, at: 0.25), DoneSpark.line(2, at: 0.25))
    }

    /// Every way a card changes column tells its board, and nothing else does.
    func testStoreReportsColumnChangesHoweverTheyAreWritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-flight-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let board = store.addBoard(Board(name: "Work", columns: Board.projectColumns()))
        let from = try XCTUnwrap(board.column(for: .todo)).id, to = try XCTUnwrap(board.column(for: .inProgress)).id
        let a = try XCTUnwrap(store.addCard(title: "A", boardID: board.id, columnID: from))
        let b = try XCTUnwrap(store.addCard(title: "B", boardID: board.id, columnID: from))
        let order = store.cardIDs(in: board.id, column: from)
        let first = try XCTUnwrap(order.first), second = try XCTUnwrap(order.last)
        XCTAssertEqual(Set(order), [a.id, b.id])

        var moves: [CardRelocation] = []
        store.cardMoveObservers[board.id] = { moves += $0 }
        store.moveCard(first, toRole: .inProgress, by: "auto-move")
        XCTAssertEqual(moves.map(\.new.id), [first])
        XCTAssertEqual(moves.first?.old.columnID, from)
        XCTAssertEqual(moves.first?.new.columnID, to)
        XCTAssertEqual(moves.first?.following, [second])

        // A sync writes the whole store at once.
        store.syncMutate { data in
            for i in data.cards.indices where data.cards[i].id == second { data.cards[i].columnID = to }
        }
        XCTAssertEqual(moves.map(\.new.id), [first, second])

        // Reordering within a column isn't a trip.
        store.moveCard(second, toColumn: to, before: nil)
        XCTAssertEqual(moves.count, 2)
    }
}
