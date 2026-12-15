import XCTest
@testable import Clawban

final class MateDebugTests: XCTestCase {
    func testReportShowsInboxStateAndNeverDigested() {
        var board = Board(name: "Infra", columns: [])
        board.mate = MateLink(threadID: "m-1")
        board.inbox = [InboxItem(kind: .action, summary: "Apply it", detail: "x")]
        let now = Date()
        let text = MateDebug.report(board: board, chatItems: [], context: .init(
            now: now, t3Reachable: true, canMessage: true, lastDigestCheck: nil, lastDigestAttempt: nil,
            mateRun: .init(active: false, endedAt: now.addingTimeInterval(-600)), minionRun: nil))
        XCTAssertTrue(text.contains("\"Infra\""))
        XCTAssertTrue(text.contains("NOT digested to mate"))
        XCTAssertTrue(text.contains("mate quiet now: yes"))
        XCTAssertTrue(text.contains("m-1"))
    }

    func testClipFlattensAndCuts() {
        XCTAssertEqual(MateDebug.clip("a\nb", 10), "a ⏎ b")
        XCTAssertEqual(MateDebug.clip(String(repeating: "x", count: 30), 5), "xxxxx…")
    }
}
