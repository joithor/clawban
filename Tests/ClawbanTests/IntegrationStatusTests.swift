import XCTest
@testable import Clawban

final class IntegrationStatusTests: XCTestCase {
    private func t3(_ reachable: Bool?, _ control: T3Server.Connection?, installed: Bool = true) -> IntegrationStatus {
        .t3(installed: installed, reachable: reachable, control: control)
    }

    func testT3IsOnlyConnectedWhenItCanChangeThreads() {
        XCTAssertEqual(t3(true, .connected).level, .ok)
        // Reachable through the CLI but no token: settling fails, so this must not be green.
        XCTAssertEqual(t3(true, .notConnected).level, .needsSetup)
        XCTAssertEqual(t3(true, .notConnected).action, .connectT3)
        XCTAssertEqual(t3(true, .rejected("expired")).level, .failing)
        XCTAssertEqual(t3(true, .rejected("expired")).action, .connectT3)
        XCTAssertEqual(t3(true, .serverDown).level, .failing)
        XCTAssertEqual(t3(false, .connected).level, .failing)
        XCTAssertEqual(t3(true, nil).level, .busy)
        XCTAssertEqual(t3(nil, nil, installed: false).action, .setUp)
    }

    func testLinear() {
        func linear(_ configured: Bool, needed: Bool = false, error: String? = nil) -> IntegrationStatus {
            .linear(configured: configured, needed: needed, syncing: false, error: error, syncedAt: nil)
        }
        XCTAssertEqual(linear(false).level, .off)
        XCTAssertEqual(linear(false, needed: true).level, .needsSetup)
        XCTAssertEqual(linear(true).level, .ok)
        XCTAssertEqual(linear(true, error: "HTTP 500").detail, "HTTP 500")
        XCTAssertEqual(linear(true, error: "HTTP 500").level, .failing)
    }

    func testSummary() {
        let off = IntegrationStatus.grafana(.off)
        let ok = t3(true, .connected)
        let setup = t3(true, .notConnected)
        let failing = IntegrationStatus.grafana(.failed("no"))
        XCTAssertEqual(IntegrationStatus.summary([ok, off]).text, "1 integration connected")
        XCTAssertEqual(IntegrationStatus.summary([ok, off]).level, .ok)
        XCTAssertEqual(IntegrationStatus.summary([off]).text, "Set up integrations")
        XCTAssertEqual(IntegrationStatus.summary([setup, off]).text, "T3 Code needs setup")
        XCTAssertEqual(IntegrationStatus.summary([ok, failing]).text, "Grafana has a problem")
        XCTAssertEqual(IntegrationStatus.summary([setup, failing]).text, "2 integrations need attention")
        XCTAssertEqual(IntegrationStatus.summary([setup, failing]).level, .failing)
    }
}
