import XCTest
@testable import Clawban

final class MasterDebugTests: XCTestCase {
    func testReportShowsInboxStateAndNeverDigested() {
        var board = Board(name: "Infra", columns: [])
        board.master = MasterLink(threadID: "m-1")
        board.inbox = [InboxItem(kind: .action, summary: "Apply it", detail: "x")]
        let now = Date()
        let text = MasterDebug.report(board: board, chatItems: [], context: .init(
            now: now, t3Reachable: true, canMessage: true, lastDigestCheck: nil, lastDigestAttempt: nil,
            masterRun: .init(active: false, endedAt: now.addingTimeInterval(-600)), minionRun: nil))
        XCTAssertTrue(text.contains("\"Infra\""))
        XCTAssertTrue(text.contains("NOT digested to master"))
        XCTAssertTrue(text.contains("master quiet now: yes"))
        XCTAssertTrue(text.contains("m-1"))
    }

    func testClipFlattensAndCuts() {
        XCTAssertEqual(MasterDebug.clip("a\nb", 10), "a ⏎ b")
        XCTAssertEqual(MasterDebug.clip(String(repeating: "x", count: 30), 5), "xxxxx…")
    }
}
