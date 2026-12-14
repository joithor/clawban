import XCTest
@testable import Clawban

final class UIZoomTests: XCTestCase {
    func testStepsAndLimits() {
        XCTAssertEqual(UIZoom.zoomedIn(1.0), 1.1, accuracy: 0.0001)
        XCTAssertEqual(UIZoom.zoomedOut(1.0), 0.9, accuracy: 0.0001)
        XCTAssertEqual(UIZoom.zoomedIn(1.8), 1.8)
        XCTAssertEqual(UIZoom.zoomedOut(0.7), 0.7)
        XCTAssertEqual(UIZoom.clamped(5), 1.8)
        XCTAssertEqual(UIZoom.clamped(0), 0.7)
        XCTAssertEqual(UIZoom.clamped(.nan), 1)
    }

    func testRepeatedStepsDontDrift() {
        var z = 1.0
        for _ in 0..<7 { z = UIZoom.zoomedIn(z) }
        XCTAssertEqual(z, 1.7, accuracy: 0.0001)
        for _ in 0..<7 { z = UIZoom.zoomedOut(z) }
        XCTAssertEqual(z, 1.0, accuracy: 0.0001)
    }
}
