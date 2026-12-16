import XCTest
@testable import Clawban

final class LinearMilestoneClientTests: XCTestCase {
    private let client = LinearClient(apiKey: "fake", session: FakeLinearProtocol.session())

    override func setUp() { super.setUp(); FakeLinearProtocol.reset() }

    private func lastInput() -> [String: Any] {
        FakeLinearProtocol.lock.lock(); defer { FakeLinearProtocol.lock.unlock() }
        return FakeLinearProtocol.calls.last?.variables["input"] as? [String: Any] ?? [:]
    }

    private func update(_ m: LinearMilestoneChange) async throws {
        _ = try await client.updateIssue(id: "i1", stateID: nil, title: "t", description: "d", priority: 0, dueDate: nil, milestone: m)
    }

    func testUpdateSetSendsMilestoneID() async throws {
        try await update(.set("ms-1"))
        XCTAssertEqual(lastInput()["projectMilestoneId"] as? String, "ms-1")
    }

    func testUpdateClearSendsNull() async throws {
        try await update(.clear)
        XCTAssertTrue(lastInput()["projectMilestoneId"] is NSNull)
    }

    func testUpdateKeepOmitsKey() async throws {
        try await update(.keep)
        XCTAssertNil(lastInput()["projectMilestoneId"])
    }

    func testCreateIssueMilestone() async throws {
        _ = try await client.createIssue(teamID: "t", projectID: "p", stateID: nil, title: "x", description: "", priority: 0, dueDate: nil, milestone: .set("ms-2"))
        XCTAssertEqual(lastInput()["projectMilestoneId"] as? String, "ms-2")
        _ = try await client.createIssue(teamID: "t", projectID: "p", stateID: nil, title: "x", description: "", priority: 0, dueDate: nil)
        XCTAssertNil(lastInput()["projectMilestoneId"])
        _ = try await client.createIssue(teamID: "t", projectID: "p", stateID: nil, title: "x", description: "", priority: 0, dueDate: nil, milestone: .clear)
        XCTAssertTrue(lastInput()["projectMilestoneId"] is NSNull)
    }

    func testSetIssueMilestone() async throws {
        try await client.setIssueMilestone(id: "i1", milestoneID: "ms-1")
        XCTAssertEqual(lastInput()["projectMilestoneId"] as? String, "ms-1")
        try await client.setIssueMilestone(id: "i1", milestoneID: nil)
        XCTAssertTrue(lastInput()["projectMilestoneId"] is NSNull)
    }

    func testListMilestonesDecodes() async throws {
        let r = try await client.projectMilestones(projectID: "p")
        XCTAssertEqual(r.url, "https://linear.app/x/project/p")
        XCTAssertEqual(r.milestones.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(r.milestones[0].description, "first")
        XCTAssertNil(r.milestones[1].description)
        XCTAssertNil(r.milestones[1].updatedAt)
    }

    func testCreateAndUpdateMilestone() async throws {
        let c = try await client.createMilestone(projectID: "p", name: "Gamma", description: nil)
        XCTAssertEqual(c.id, "ms-new"); XCTAssertEqual(c.name, "Gamma")
        XCTAssertEqual(lastInput()["projectId"] as? String, "p")
        XCTAssertNil(lastInput()["description"])
        let u = try await client.updateMilestone(id: "ms-1", name: "Alpha 2", description: "x")
        XCTAssertEqual(u.id, "ms-1"); XCTAssertEqual(u.name, "Alpha 2")
        XCTAssertEqual(lastInput()["description"] as? String, "x")
        XCTAssertEqual(FakeLinearProtocol.ops, ["milestoneCreate", "milestoneUpdate"])
    }

    func testIssuesQueryDecodesProjectMilestone() async throws {
        let base: [String: Any] = ["identifier": "ENG-1", "title": "a", "description": NSNull(), "priority": 0, "url": "u",
                                   "updatedAt": "2026-12-05T10:00:00.000Z", "dueDate": NSNull(), "sortOrder": 1, "archivedAt": NSNull(),
                                   "state": ["id": "s"], "project": ["id": "p"], "labels": ["nodes": []], "parent": NSNull()]
        var a = base; a["id"] = "a"; a["projectMilestone"] = ["id": "ms-1"]
        var b = base; b["id"] = "b"; b["projectMilestone"] = NSNull()
        FakeLinearProtocol.reset(issues: [a, b])
        let issues = try await client.issues(teamID: "t", projectID: "p")
        XCTAssertEqual(issues[0].projectMilestone?.id, "ms-1")
        XCTAssertNil(issues[1].projectMilestone)
        XCTAssertNil(issues[0].milestoneUnreported)
    }

    // MARK: MCP parsing

    func testMCPParsesBareListAndObject() {
        let rows: [[String: Any]] = [["id": "m1", "name": "A", "description": "d"], ["id": "m2", "name": "B"]]
        XCTAssertEqual(LinearMCPClient.milestones(rows).map(\.id), ["m1", "m2"])
        XCTAssertEqual(LinearMCPClient.milestones(["milestones": rows]).map(\.name), ["A", "B"])
        XCTAssertEqual(LinearMCPClient.milestones(["milestones": rows])[0].description, "d")
        XCTAssertTrue(LinearMCPClient.milestones("nope").isEmpty)
    }

    func testMCPParsesSingleMilestoneWrapped() {
        XCTAssertEqual(LinearMCPClient.milestone(["id": "m1", "name": "A"])?.name, "A")
        XCTAssertEqual(LinearMCPClient.milestone(["milestone": ["id": "m1", "name": "A"]])?.id, "m1")
        XCTAssertNil(LinearMCPClient.milestone(["foo": 1]))
    }

    func testMCPIssueMilestoneUnreportedWithoutUUID() {
        let uuid = UUID().uuidString, ms = UUID().uuidString
        var r: [String: Any] = ["uuid": uuid, "id": "ENG-1", "title": "t"]
        var i = LinearMCPClient.issue(r, states: [])
        XCTAssertNil(i?.projectMilestone)
        XCTAssertEqual(i?.milestoneUnreported, true)
        r["milestone"] = "Alpha" // a name alone can't be matched
        i = LinearMCPClient.issue(r, states: [])
        XCTAssertNil(i?.projectMilestone); XCTAssertEqual(i?.milestoneUnreported, true)
        r["milestone"] = ["id": ms, "name": "Alpha"]
        i = LinearMCPClient.issue(r, states: [])
        XCTAssertEqual(i?.projectMilestone?.id, ms); XCTAssertNil(i?.milestoneUnreported)
        r["milestone"] = ms
        XCTAssertEqual(LinearMCPClient.issue(r, states: [])?.projectMilestone?.id, ms)
    }

    func testMCPMilestoneArgs() {
        var a: [String: Any] = [:]
        LinearMCPClient.apply(.keep, to: &a); XCTAssertNil(a["milestone"])
        LinearMCPClient.apply(.set("m"), to: &a); XCTAssertEqual(a["milestone"] as? String, "m")
        LinearMCPClient.apply(.clear, to: &a); XCTAssertTrue(a["milestone"] is NSNull)
    }
}
