import XCTest
@testable import Clawban

final class WaitingUpdateTests: XCTestCase {
    func testAWaitingUpdateHoldsWhileSomeoneIsUsingTheMac() {
        XCTAssertFalse(WaitingUpdate.shouldInstall(idleFor: 0))
        XCTAssertFalse(WaitingUpdate.shouldInstall(idleFor: WaitingUpdate.idleLimit - 1))
    }

    func testAWaitingUpdateInstallsOnceTheMacIsIdle() {
        XCTAssertTrue(WaitingUpdate.shouldInstall(idleFor: WaitingUpdate.idleLimit))
        XCTAssertTrue(WaitingUpdate.shouldInstall(idleFor: 6 * 60 * 60))
    }

    func testIdleTimeIsReadFromTheSystem() {
        XCTAssertGreaterThanOrEqual(WaitingUpdate.systemIdleSeconds(), 0)
    }
}
