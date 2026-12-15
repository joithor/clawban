import XCTest
@testable import Clawban

@MainActor
final class MateQueueTests: XCTestCase {
    func testPendingSendIsIdentifiableAndStartsUndelivered() {
        let a = MateChat.PendingSend(text: "a", images: [], afterOrdinal: 3)
        let b = MateChat.PendingSend(text: "a", images: [], afterOrdinal: 3)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertFalse(a.delivered)
    }

    func testFreshChatHasNothingQueued() {
        let chat = MateChat(threadID: "t-\(UUID().uuidString)")
        XCTAssertTrue(chat.queue.isEmpty)
        XCTAssertFalse(chat.isSending)
    }
}
