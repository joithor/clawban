import XCTest
@testable import Clawban

final class PanelWidthTests: XCTestCase {
    private let size = PanelWidth(key: "testPanelWidth", min: 300, max: 900, ideal: 380, maxFraction: 0.6)

    func testClampsToMinAndMax() {
        XCTAssertEqual(size.clamp(100), 300)
        XCTAssertEqual(size.clamp(500), 500)
        XCTAssertEqual(size.clamp(2000), 900)
    }

    func testUnmeasuredRoomDoesNotCap() {
        XCTAssertEqual(size.upperBound(available: 0), 900)
        XCTAssertEqual(size.clamp(800, available: 0), 800)
    }

    func testSavedWidthShrinksToFitSmallerWindow() {
        // 60% of 1000 is 600.
        XCTAssertEqual(size.clamp(800, available: 1000), 600)
        XCTAssertEqual(size.clamp(500, available: 1000), 500)
    }

    func testTinyRoomNeverGoesBelowMin() {
        XCTAssertEqual(size.upperBound(available: 200), 300)
        XCTAssertEqual(size.clamp(800, available: 200), 300)
    }

    func testNonFiniteFallsBackToIdeal() {
        XCTAssertEqual(size.clamp(.nan), 380)
        XCTAssertEqual(size.clamp(.infinity), 380)
    }

    func testDraggingLeadingEdgeLeftWidens() {
        XCTAssertEqual(size.dragged(from: 400, translation: -100, available: 2000), 500)
        XCTAssertEqual(size.dragged(from: 400, translation: 50, available: 2000), 350)
        XCTAssertEqual(size.dragged(from: 400, translation: 300, available: 2000), 300)
        XCTAssertEqual(size.dragged(from: 400, translation: -900, available: 1000), 600)
    }

    func testSaveAndRestore() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PanelWidthTests"))
        defaults.removePersistentDomain(forName: "PanelWidthTests")
        defer { defaults.removePersistentDomain(forName: "PanelWidthTests") }

        XCTAssertEqual(size.saved(in: defaults), 380, "nothing saved yet: ideal")
        size.save(512.4, in: defaults)
        XCTAssertEqual(size.saved(in: defaults), 512)
        size.save(5000, in: defaults)
        XCTAssertEqual(size.saved(in: defaults), 900)
        defaults.set(10.0, forKey: size.key)
        XCTAssertEqual(size.saved(in: defaults), 300, "an out-of-range value is clamped on read")
    }

    func testPanelKindsUseDistinctKeys() {
        let keys = [PanelWidth.card.key, PanelWidth.mate.key, PanelWidth.sidebar.key]
        XCTAssertEqual(Set(keys).count, 3)
        XCTAssertEqual(PanelWidth.card.key, "cardPanelWidth", "keeps widths users already saved")
    }
}
