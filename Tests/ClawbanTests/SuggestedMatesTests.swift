import XCTest
@testable import Clawban

@MainActor
final class SuggestedMatesTests: XCTestCase {
    private var defaults: UserDefaults!
    private let client = LinearClient(apiKey: "test-key-not-real")
    private let suite = "SuggestedMatesTests"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func project(_ id: String, teams: [(String, String)] = [("t1", "ENG")]) -> LinearMyProject {
        LinearMyProject(id: id, name: "Project \(id)", url: "https://linear.app/x/project/\(id)",
                        teams: .init(nodes: teams.map { LinearTeam(id: $0.0, key: $0.1, name: $0.1) }))
    }

    private func t3(_ id: String) -> T3Link {
        T3Link(projectID: id, projectTitle: id, workspaceRoot: "/tmp/\(id)", baseBranch: "develop")
    }

    func testDecodesTheProjectsQuery() throws {
        let json = """
        {"projects":{"nodes":[{"id":"p1","name":"Billing","url":"https://linear.app/x/project/billing",
          "teams":{"nodes":[{"id":"t1","key":"ENG","name":"Engineering"}]}}],
          "pageInfo":{"hasNextPage":false,"endCursor":null}}}
        """
        struct R: Decodable { struct C: Decodable { var nodes: [LinearMyProject] }; var projects: C }
        let p = try JSONDecoder().decode(R.self, from: Data(json.utf8)).projects.nodes
        XCTAssertEqual(p.map(\.name), ["Billing"])
        XCTAssertEqual(p.first?.teams.nodes.first?.key, "ENG")
    }

    func testSuggestsProjectsWithoutABoardThatWerentDismissed() async {
        let s = SuggestedMates(defaults: defaults)
        s.fetch = { _ in [self.project("a"), self.project("b"), self.project("c"), self.project("d", teams: [])] }
        await s.refresh(client: client)
        s.dismiss("c")
        XCTAssertEqual(s.visible(linkedProjectIDs: ["b"]).map(\.id), ["a"])
        // Dismissals are remembered.
        XCTAssertEqual(SuggestedMates(defaults: defaults).dismissed, ["c"])
        s.restoreDismissed()
        XCTAssertEqual(s.visible(linkedProjectIDs: []).map(\.id), ["a", "b", "c"])
    }

    func testNoKeyClearsSuggestionsAndAFailureKeepsTheLastOnes() async {
        let s = SuggestedMates(defaults: defaults)
        s.fetch = { _ in [self.project("a")] }
        await s.refresh(client: client)
        s.fetch = { _ in throw LinearError(message: "offline") }
        await s.refresh(client: client)
        XCTAssertEqual(s.projects.map(\.id), ["a"])
        XCTAssertEqual(s.lastError, "offline")
        await s.refresh(client: nil)
        XCTAssertTrue(s.projects.isEmpty)
    }

    func testPrefillTakesTheT3ProjectOfTheNewestBoardOnTheProjectsTeam() {
        var old = Board(name: "Old", columns: [], t3: t3("old"))
        old.linear = LinearLink(teamID: "t2", teamKey: "OPS", teamName: "Ops")
        old.sortOrder = 1
        var newer = Board(name: "Newer", columns: [], t3: t3("newer"))
        newer.linear = LinearLink(teamID: "t2", teamKey: "OPS", teamName: "Ops")
        newer.sortOrder = 2
        var otherTeam = Board(name: "Other", columns: [], t3: t3("other"))
        otherTeam.linear = LinearLink(teamID: "t9", teamKey: "X", teamName: "X")
        otherTeam.sortOrder = 3

        let p = SuggestedMates.prefill(for: project("a", teams: [("t1", "ENG"), ("t2", "OPS")]),
                                         boards: [old, newer, otherTeam])
        XCTAssertEqual(p.teamID, "t2", "The team that already has a board with a T3 project")
        XCTAssertEqual(p.t3?.projectID, "newer")
        XCTAssertEqual(p.projectID, "a")
        XCTAssertEqual(p.name, "Project a")
        XCTAssertTrue(p.startMate)

        let none = SuggestedMates.prefill(for: project("b", teams: [("t1", "ENG")]), boards: [otherTeam])
        XCTAssertEqual(none.teamID, "t1")
        XCTAssertNil(none.t3, "No board on the team: the user picks the T3 project")
    }
}
