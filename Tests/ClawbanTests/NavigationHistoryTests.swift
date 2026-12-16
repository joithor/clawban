import XCTest
@testable import Clawban

final class NavigationHistoryTests: XCTestCase {
    private let a = NavLocation(boardID: UUID(), cardID: nil)
    private let b = NavLocation(boardID: UUID(), cardID: nil)
    private let c = NavLocation(boardID: UUID(), cardID: nil)
    private let any: (NavLocation) -> NavLocation? = { $0 }

    func testBackAndForwardWalkTheVisitedPlaces() {
        var s = NavStack()
        s.visit(a); s.visit(b); s.visit(c)
        XCTAssertEqual(s.back(resolve: any), b)
        XCTAssertEqual(s.back(resolve: any), a)
        XCTAssertNil(s.back(resolve: any))
        XCTAssertEqual(s.forward(resolve: any), b)
        XCTAssertEqual(s.forward(resolve: any), c)
        XCTAssertNil(s.forward(resolve: any))
    }

    func testVisitingTheCurrentPlaceAddsNothing() {
        var s = NavStack()
        s.visit(a); s.visit(a)
        XCTAssertFalse(s.canGoBack)
        // What a back lands on is recorded again by the view; that must not truncate the forward list.
        s.visit(b); s.visit(c)
        _ = s.back(resolve: any)
        s.visit(b)
        XCTAssertTrue(s.canGoForward)
    }

    func testVisitingAfterBackDropsForwardList() {
        var s = NavStack()
        s.visit(a); s.visit(b)
        _ = s.back(resolve: any)
        s.visit(c)
        XCTAssertFalse(s.canGoForward)
        XCTAssertEqual(s.back(resolve: any), a)
    }

    func testBackSkipsGonePlaces() {
        var s = NavStack()
        s.visit(a); s.visit(b); s.visit(c)
        XCTAssertEqual(s.back(resolve: { $0 == b ? nil : $0 }), a)
        XCTAssertEqual(s.forward(resolve: any), b)  // resolve is asked afresh each time
    }

    func testBackStaysPutWhenEverythingBehindIsGone() {
        var s = NavStack()
        s.visit(a); s.visit(b)
        XCTAssertNil(s.back(resolve: { _ in nil }))
        XCTAssertEqual(s.current, b)
    }

    func testBackSkipsPlacesThatResolveToWhereYouAre() {
        var s = NavStack()
        let withCard = NavLocation(boardID: b.boardID, cardID: UUID())
        s.visit(a); s.visit(withCard); s.visit(b)
        // The card is gone, so the card place is the same as the board alone, where we are.
        let dropCard: (NavLocation) -> NavLocation? = { NavLocation(boardID: $0.boardID, cardID: nil) }
        XCTAssertEqual(s.back(resolve: dropCard), a)
    }

    func testKeepsOnlyTheMostRecentPlaces() {
        var s = NavStack()
        for _ in 0..<(NavStack.limit + 20) { s.visit(NavLocation(boardID: UUID(), cardID: nil)) }
        XCTAssertEqual(s.entries.count, NavStack.limit)
        XCTAssertFalse(s.canGoForward)
    }
}
