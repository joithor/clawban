import XCTest
@testable import Clawban

final class ProjectFolderAndQueueTests: XCTestCase {
    private func link(folder: Bool?) -> T3Link {
        var l = T3Link(projectID: "p", projectTitle: "P", workspaceRoot: "/tmp/p")
        l.projectFolder = folder
        return l
    }

    func testWorktreeChoice() {
        let repo: (String) -> Bool = { _ in true }, notRepo: (String) -> Bool = { _ in false }
        XCTAssertTrue(AgentMonitor.usesWorktree(requested: nil, link: link(folder: nil), isRepo: repo))
        XCTAssertFalse(AgentMonitor.usesWorktree(requested: nil, link: link(folder: true), isRepo: repo))
        XCTAssertTrue(AgentMonitor.usesWorktree(requested: true, link: link(folder: true), isRepo: repo))
        XCTAssertFalse(AgentMonitor.usesWorktree(requested: false, link: link(folder: nil), isRepo: repo))
        // Not a git repo: never a worktree, whatever was asked.
        XCTAssertFalse(AgentMonitor.usesWorktree(requested: true, link: link(folder: nil), isRepo: notRepo))
    }

    func testOldStoreLinksStillUseWorktrees() throws {
        let json = #"{"projectID":"p","projectTitle":"P","workspaceRoot":"/x","baseBranch":"main","autoMoveCards":true}"#
        let l = try JSONDecoder().decode(T3Link.self, from: Data(json.utf8))
        XCTAssertNil(l.projectFolder)
        XCTAssertTrue(l.usesWorktrees)
    }

    func testCancelCommandShape() {
        let c = T3Server.cancelQueuedCommand(threadID: "t1", runID: "r1", commandID: "c1")
        XCTAssertEqual(c["type"] as? String, "queued-run.cancel")
        XCTAssertEqual(c["threadId"] as? String, "t1")
        XCTAssertEqual(c["runId"] as? String, "r1")
        XCTAssertEqual(c["commandId"] as? String, "c1")
    }

    func testMatchByTextThenByPositionFromNewest() {
        let runs = [T3QueuedRuns.Run(runID: "a", text: "from T3"), .init(runID: "b", text: "one"), .init(runID: "c", text: "two")]
        XCTAssertEqual(T3QueuedRuns.match(index: 1, sentTexts: ["one", "two"], runs: runs), "c")
        let noText = runs.map { T3QueuedRuns.Run(runID: $0.runID, text: nil) }
        XCTAssertEqual(T3QueuedRuns.match(index: 0, sentTexts: ["one", "two"], runs: noText), "b")
        XCTAssertEqual(T3QueuedRuns.match(index: 1, sentTexts: ["one", "two"], runs: noText), "c")
        XCTAssertNil(T3QueuedRuns.match(index: 0, sentTexts: ["one"], runs: []))
    }
}
