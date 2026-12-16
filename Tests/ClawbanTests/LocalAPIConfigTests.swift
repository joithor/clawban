import XCTest
@testable import Clawban

/// Which copy of Clawban owns `mcp.json`, and with it every mate's and minion's tools.
final class LocalAPIConfigTests: XCTestCase {
    private let prod = LocalAPIServer.productionBundleID
    private let alive: (Int) -> Bool = { _ in true }
    private let dead: (Int) -> Bool = { _ in false }

    func testTheShippedAppAlwaysTakesTheFile() {
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: prod, ownPID: 1, existing: (2, prod), isAlive: alive))
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: prod, ownPID: 1, existing: (2, "com.sidpremkumar.clawban.demotest"), isAlive: alive))
    }

    func testAnotherBuildDoesNotTakeTheFileFromARunningShippedApp() {
        XCTAssertFalse(LocalAPIServer.mayWriteConfig(bundleID: "com.sidpremkumar.clawban.demotest", ownPID: 1,
                                                     existing: (2, prod), isAlive: alive))
        // An older shipped app didn't write its bundle id.
        XCTAssertFalse(LocalAPIServer.mayWriteConfig(bundleID: "com.sidpremkumar.clawban.demotest", ownPID: 1,
                                                     existing: (2, nil), isAlive: alive))
    }

    func testAnotherBuildTakesTheFileWhenNothingRunningHoldsIt() {
        let other = "com.sidpremkumar.clawban.demotest"
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: other, ownPID: 1, existing: nil, isAlive: alive))
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: other, ownPID: 1, existing: (2, prod), isAlive: dead))
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: other, ownPID: 1, existing: (1, prod), isAlive: alive))
        XCTAssertTrue(LocalAPIServer.mayWriteConfig(bundleID: other, ownPID: 1, existing: (2, "com.example.other"), isAlive: alive))
    }
}

/// A new mate or minion starts quietly: its first words are never a question for the user.
@MainActor
final class MateStartupPromptTests: XCTestCase {
    func testStartupNeverAsksTheUser() {
        let board = Board(name: "Due Wed, Dec 16", symbol: "calendar", columns: [])
        for role in [MateSession.Role.mate, .mateWithMinion] {
            let p = MateSession.prompt(for: board, role: role)
            XCTAssertTrue(p.contains("Don't open with a question") || p.contains("don't open with a question"), "\(role)")
            XCTAssertTrue(p.contains("Never ask the user whether to create, replace or switch to another board"), "\(role)")
            XCTAssertFalse(p.contains("ask what they want to focus on"), "\(role)")
        }
    }
}
