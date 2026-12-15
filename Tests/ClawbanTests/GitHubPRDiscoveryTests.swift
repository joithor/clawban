import Foundation
import XCTest
@testable import Clawban

/// Verifies `TP-8`: crafted remote URL rejection via `PRQuery.safeName`, GraphQL variables (`-f b0=...`) with zero
/// string interpolation of branch names, open/draft/merged/closed/multi-PR parsing, shared `pausedUntil` backoff,
/// and `AgentMonitor.prDetailsChanged` state sync moving a Rex card to Done.
@MainActor
final class GitHubPRDiscoveryTests: XCTestCase {
    func testRemoteParsingRejectsCraftedURLs() {
        XCTAssertEqual(GitHubPRDiscovery.parseGitHubRemote("https://github.com/sidpremkumar/clawban.git"),
                       .init(owner: "sidpremkumar", name: "clawban"))
        XCTAssertEqual(GitHubPRDiscovery.parseGitHubRemote("git@github.com:vitalizecare/web-app.git"),
                       .init(owner: "vitalizecare", name: "web-app"))
        XCTAssertEqual(GitHubPRDiscovery.parseGitHubRemote("ssh://git@github.com:22/vitalizecare/web-app.git"),
                       .init(owner: "vitalizecare", name: "web-app"))

        // Crafted names failing PRQuery.safeName must be rejected.
        XCTAssertNil(GitHubPRDiscovery.parseGitHubRemote("https://github.com/evil/repo\"){mutation}.git"))
        XCTAssertNil(GitHubPRDiscovery.parseGitHubRemote("ssh://evil.com/github.com:owner/repo.git"))
        XCTAssertNil(GitHubPRDiscovery.parseGitHubRemote("git@github.com:bad owner/repo.git"))
        XCTAssertNil(GitHubPRDiscovery.parseGitHubRemote("https://gitlab.com/owner/repo.git"))
        XCTAssertNil(GitHubPRDiscovery.parseGitHubRemote("https://github.com/owner/repo/extra"))
    }

    func testBuildQueryUsesGraphQLVariablesWithZeroBranchInterpolation() throws {
        let slug = GitHubPRDiscovery.RepoSlug(owner: "sidpremkumar", name: "clawban")
        let built = try XCTUnwrap(GitHubPRDiscovery.buildQuery(
            repo: slug,
            branches: ["clawban/feat-1", "clawban/feat-2", "../evil-ignored", "clawban/feat-1"]
        ))

        XCTAssertEqual(built.aliases.count, 2, "Invalid and duplicate branches must be filtered")
        XCTAssertFalse(built.query.contains("clawban/feat-1"), "Branch names must NEVER be interpolated into GraphQL query")
        XCTAssertFalse(built.query.contains("clawban/feat-2"), "Branch names must NEVER be interpolated into GraphQL query")
        XCTAssertTrue(built.query.contains("$b0:String!"))
        XCTAssertTrue(built.query.contains("$b1:String!"))
        XCTAssertTrue(built.query.contains("headRefName:$b0"))
        XCTAssertTrue(built.query.contains("headRefName:$b1"))
        XCTAssertTrue(built.arguments.contains("b0=clawban/feat-1"))
        XCTAssertTrue(built.arguments.contains("b1=clawban/feat-2"))
    }

    func testParsesOpenDraftMergedClosedMultiPRAndSharesPausedUntil() async throws {
        let slug = GitHubPRDiscovery.RepoSlug(owner: "sidpremkumar", name: "clawban")
        let built = try XCTUnwrap(GitHubPRDiscovery.buildQuery(repo: slug, branches: ["feat/a", "feat/b"]))
        let fixture = """
        {
          "data": {
            "rateLimit": { "remaining": 50, "resetAt": "2026-12-15T22:00:00Z" },
            "repository": {
              "p0": {
                "nodes": [
                  { "number": 101, "url": "https://github.com/sidpremkumar/clawban/pull/101", "state": "OPEN", "isDraft": true },
                  { "number": 100, "url": "https://github.com/sidpremkumar/clawban/pull/100", "state": "CLOSED", "isDraft": false }
                ]
              },
              "p1": {
                "nodes": [
                  { "number": 102, "url": "https://github.com/sidpremkumar/clawban/pull/102", "state": "MERGED", "isDraft": false }
                ]
              }
            }
          }
        }
        """

        let cache = PullRequestCache(runner: { _, _ in GHOutput(status: 0, stdout: "{}", stderr: "") })
        let now = ISO8601DateFormatter().date(from: "2026-12-15T21:00:00Z")!
        cache.clock = { now }
        cache.activate(urls: { [] })

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.withLock { n += 1 } }
            var count: Int { lock.withLock { n } }
        }
        let calls = Box()

        let discovered = await GitHubPRDiscovery.discover(repo: slug, branches: ["feat/a", "feat/b"], cache: cache) { _, _ in
            calls.bump()
            return GHOutput(status: 0, stdout: fixture, stderr: "")
        }

        let map = try XCTUnwrap(discovered)
        XCTAssertEqual(map["feat/a"]?.count, 2)
        XCTAssertEqual(map["feat/a"]?[0].state, "open")
        XCTAssertEqual(map["feat/a"]?[1].state, "closed")
        XCTAssertEqual(map["feat/b"]?.first?.state, "merged")
        XCTAssertEqual(map["feat/b"]?.first?.number, 102)

        // Low remaining rateLimit (50) must set shared `cache.pausedUntil` and block subsequent calls.
        XCTAssertNotNil(cache.pausedUntil)
        let skipped = await GitHubPRDiscovery.discover(repo: slug, branches: ["feat/a"], cache: cache) { _, _ in
            calls.bump()
            return GHOutput(status: 0, stdout: fixture, stderr: "")
        }
        XCTAssertNil(skipped)
        XCTAssertEqual(calls.count, 1, "Paused cache must skip further gh calls")
        _ = built
    }

    func testPRDetailsChangedSyncsMergedStateOnRexCardAndMovesToDone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-prsync-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = AppStore(fileURL: url)
        var board = Board(name: "Rex", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(repoPath: "/tmp/repo", repoTitle: "repo", autoMoveCards: true)
        let savedBoard = store.addBoard(board)
        let reviewCol = try XCTUnwrap(savedBoard.column(for: .review))
        let doneCol = try XCTUnwrap(savedBoard.column(for: .done))
        let card = try XCTUnwrap(store.addCard(title: "Ship Rex PR", boardID: savedBoard.id, columnID: reviewCol.id))

        let prURL = "https://github.com/sidpremkumar/clawban/pull/55"
        let ref = RexAgentRef(
            agentID: "cb_1234567890abcdef1234567890abcdef",
            sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
            windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0b42",
            cli: .claude,
            worktreeKind: .clove
        )
        let agent = CardAgent(
            threadID: "rex:\(ref.blockID)",
            status: .completed,
            branch: "clawban/ship-rex-pr",
            pullRequests: [PullRequestRef(number: 55, url: prURL, state: "open", repository: "sidpremkumar/clawban")],
            runtime: .rex,
            rex: ref
        )
        store.setAgent(agent, for: card.id)

        let monitor = AgentMonitor(store: store)
        let openDetails = PRDetails(url: prURL, number: 55, title: "Ship Rex PR", state: "open",
                                    isDraft: false, review: .approved, checks: .passing)
        let mergedDetails = PRDetails(url: prURL, number: 55, title: "Ship Rex PR", state: "merged",
                                      isDraft: false, review: .approved, checks: .passing)
        monitor.prDetailsChanged(old: openDetails, new: mergedDetails)

        let updatedCard = try XCTUnwrap(store.card(card.id))
        XCTAssertEqual(updatedCard.agent?.pullRequests.first?.state, "merged")
        XCTAssertEqual(updatedCard.agent?.allPRsDone, true)
        XCTAssertEqual(updatedCard.columnID, doneCol.id, "Merged PRDetails.state sync must auto-move Rex card to Done")
    }
}
