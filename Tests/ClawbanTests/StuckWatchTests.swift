import XCTest
@testable import Clawban

final class StuckWatchTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testAllowedChecksNeverStick() {
        var w = StuckWatch()
        XCTAssertFalse(w.isStuck(canCheck: true, now: t0))
        XCTAssertFalse(w.isStuck(canCheck: true, now: t0.addingTimeInterval(10_000)))
    }

    func testBlockedPastTheLimitIsStuckOnceThenRestarts() {
        var w = StuckWatch()
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0))
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0.addingTimeInterval(StuckWatch.limit - 1)))
        XCTAssertTrue(w.isStuck(canCheck: false, now: t0.addingTimeInterval(StuckWatch.limit)))
        // The clock restarted: not stuck again right away.
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0.addingTimeInterval(StuckWatch.limit + 60)))
    }

    func testAShortBlockThatEndsResets() {
        var w = StuckWatch()
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0))
        XCTAssertFalse(w.isStuck(canCheck: true, now: t0.addingTimeInterval(300)))
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0.addingTimeInterval(400)))
        XCTAssertFalse(w.isStuck(canCheck: false, now: t0.addingTimeInterval(400 + StuckWatch.limit - 1)))
    }
}
