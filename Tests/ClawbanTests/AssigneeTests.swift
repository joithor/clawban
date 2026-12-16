import XCTest
@testable import Clawban

@MainActor
final class AssigneeTests: XCTestCase {
    private func tempStore() -> AppStore {
        AppStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("claw-\(UUID()).json"))
    }

    private func issue(_ id: String, updated: String, assignee: String) -> LinearIssue {
        let json = """
        {"id":"\(id)","identifier":"ENG-\(id)","title":"T","description":null,"priority":0,
         "url":"https://linear.app/acme/issue/ENG-\(id)/x","updatedAt":"\(updated)","dueDate":null,
         "sortOrder":1,"archivedAt":null,"state":{"id":"s-todo"},"project":null,"labels":{"nodes":[]},
         "assignee":\(assignee)}
        """
        return try! JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
    }

    private func board(_ store: AppStore, _ sync: LinearSync) -> Board {
        let b = store.addBoard(Board(name: "Eng", columns: [], linear: LinearLink(teamID: "t", teamKey: "ENG", teamName: "Eng")))
        sync.reconcileColumns(boardID: b.id, states: [LinearState(id: "s-todo", name: "Todo", type: "unstarted", position: 1, color: nil)])
        return store.board(b.id)!
    }

    func testPullStoresAssigneeAndFollowsReassignment() {
        let store = tempStore()
        let sync = LinearSync(store: store)
        let b = board(store, sync)
        let sam = #"{"name":"Sam Lee","isMe":false,"avatarUrl":"https://example.com/sam.png"}"#
        sync.pull(boardID: b.id, issues: [issue("1", updated: "2026-12-01T10:00:00.000Z", assignee: sam)])
        XCTAssertEqual(store.cards(in: b.id)[0].linear?.assignee,
                       CardAssignee(name: "Sam Lee", isYou: false, avatarURL: "https://example.com/sam.png"))

        // Reassigned to the user, and a card with unpushed edits still follows it.
        var card = store.cards(in: b.id)[0]
        card.dirty = true
        store.updateCard(card)
        sync.pull(boardID: b.id, issues: [issue("1", updated: "2026-12-02T10:00:00.000Z", assignee: #"{"name":"Me","isMe":true}"#)])
        XCTAssertEqual(store.cards(in: b.id)[0].linear?.assignee, CardAssignee(name: "Me", isYou: true, avatarURL: nil))

        sync.pull(boardID: b.id, issues: [issue("1", updated: "2026-12-03T10:00:00.000Z", assignee: "null")])
        XCTAssertNil(store.cards(in: b.id)[0].linear?.assignee)
    }

    func testMCPAssigneeParsing() {
        XCTAssertEqual(LinearMCPClient.assignee("Sam Lee", viewer: "Sam Lee")?.isMe, true)
        XCTAssertEqual(LinearMCPClient.assignee("Sam Lee", viewer: "Me")?.isMe, false)
        let obj = LinearMCPClient.assignee(["name": "Pat", "avatarUrl": "https://x/y.png"], viewer: nil)
        XCTAssertEqual(obj?.name, "Pat")
        XCTAssertEqual(obj?.avatarUrl, "https://x/y.png")
        XCTAssertNil(LinearMCPClient.assignee(nil, viewer: "Me"))
    }

    func testMateSeesAssignee() {
        let a = CardAssignee(name: "Sam Lee", isYou: false, avatarURL: nil)
        let info = ToolRouter.linearInfo(CardLinear(issueID: "i", identifier: "ENG-1", url: "u", assignee: a))
        let assignee = info["assignee"] as? [String: Any]
        XCTAssertEqual(assignee?["name"] as? String, "Sam Lee")
        XCTAssertEqual(assignee?["is_you"] as? Bool, false)
        XCTAssertEqual(ToolRouter.linearInfo(CardLinear(issueID: "i", identifier: "ENG-1", url: "u"))["assignee"] as? String, "unassigned")
    }

    func testOldStoreFilesDecode() throws {
        let json = #"{"issueID":"i","identifier":"ENG-1","url":"u"}"#
        XCTAssertNil(try JSONDecoder().decode(CardLinear.self, from: Data(json.utf8)).assignee)
    }
}
