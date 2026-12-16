import XCTest
@testable import Clawban

/// What a card and the bar over the board say in words, now that they say it once and without colors.
final class QuietCardTests: XCTestCase {
    private var board = Board(name: "B", symbol: "leaf", columns: Board.projectColumns())

    private func card(_ role: ColumnRole = .inProgress, agent: CardAgent?) -> Card {
        Card(boardID: board.id, columnID: board.column(for: role)!.id, title: "T", agent: agent)
    }

    private func agent(_ status: AgentStatus, pending: Int = 0) -> CardAgent {
        CardAgent(threadID: "t", link: nil, status: status, pendingRequestCount: pending, branch: nil,
                  pullRequests: [], startedAt: .now, updatedAt: .now)
    }

    func testNeedsYouMatchesTheBoardsOwnRule() {
        let cards = [card(agent: nil), card(agent: agent(.running)), card(agent: agent(.waiting, pending: 1)),
                     card(agent: agent(.failed)), card(agent: agent(.completed)), card(.done, agent: agent(.failed))]
        for c in cards { XCTAssertEqual(NeedsYou.of(c, on: board) != nil, board.needsUser(c)) }
    }

    func testNeedsYouSaysWhatTheAgentAsked() {
        var a = agent(.waiting, pending: 1)
        a.waitingKind = .secret
        a.waitingRequest = "MAPBOX_TOKEN"
        XCTAssertEqual(NeedsYou.of(card(agent: a), on: board), NeedsYou(headline: "Needs a secret from you", detail: "MAPBOX_TOKEN"))
        // Without a reason from T3 the card says "Agent failed" once, not twice.
        XCTAssertEqual(NeedsYou.of(card(agent: agent(.failed)), on: board), NeedsYou(headline: "Agent failed", detail: nil, failed: true))
    }

    func testDetailsLine() {
        var c = card(agent: nil)
        XCTAssertEqual(CardDetails.text(c), "")
        c.priority = .high
        c.labels = ["feature", "large", "third"]
        XCTAssertEqual(CardDetails.text(c), "High · feature · large")
    }

    /// Amber and red mean "you're needed", so no column wears them, not even one Linear colors that way.
    @MainActor
    func testColumnColorsLeaveAmberAndRedAlone() {
        for role in ColumnRole.allCases {
            var column = BoardColumn(name: "C", role: role, colorHex: "#F2994A")
            column.linearStateID = "state"
            XCTAssertEqual(Theme.accent(for: column), Theme.roleColor(role))
            XCTAssertFalse([Theme.amber, Theme.red, .orange].contains(Theme.roleColor(role)), "\(role)")
        }
        XCTAssertEqual(Theme.roleColor(.inProgress), Theme.working)
    }

    func testPRLineNamesWhatMatters() {
        func pr(_ n: Int, _ s: String) -> PullRequestRef { PullRequestRef(number: n, url: "https://github.com/a/b/pull/\(n)", state: s) }
        func d(_ n: Int, review: PRReview = .reviewRequired, checks: PRChecks = .passing) -> PRDetails {
            PRDetails(url: "https://github.com/a/b/pull/\(n)", number: n, title: "t", state: "open", isDraft: false, review: review,
                      checks: checks, additions: 1, deletions: 1, headRefName: "h", mergedAt: nil)
        }
        XCTAssertEqual(PRLogic.cardLine([(pr(1, "open"), nil)]), "PR #1 open")
        XCTAssertEqual(PRLogic.cardLine([(pr(1, "open"), d(1, review: .approved))]), "PR #1 open, approved")
        XCTAssertEqual(PRLogic.cardLine([(pr(1, "open"), d(1, checks: .failing)), (pr(2, "open"), d(2))]), "2 PRs open, 1 failing")
        XCTAssertEqual(PRLogic.cardLine([(pr(1, "open"), nil), (pr(2, "merged"), nil)]), "1 PR open, 1 merged")
        XCTAssertEqual(PRLogic.cardLine([(pr(1, "merged"), nil)]), "Merged · PR #1")
    }
}
