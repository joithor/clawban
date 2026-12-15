import XCTest
@testable import Clawban

/// Which PRs the shared Review button and sidebar To Review rows offer, and its label and hover text.
final class PRReviewButtonTests: XCTestCase {
    private func ref(_ n: Int, _ state: String? = "open") -> PullRequestRef {
        PullRequestRef(number: n, url: "https://github.com/demo/trailhead/pull/\(n)", state: state)
    }

    private func details(_ n: Int, state: String = "open", draft: Bool = false, review: PRReview = .reviewRequired,
                         checks: PRChecks = .passing) -> PRDetails {
        PRDetails(url: ref(n).url, number: n, title: "PR \(n)", state: state, isDraft: draft, review: review, checks: checks)
    }

    func testOnlyOpenAndDraftPRsAreReviewable() {
        let prs: [(PullRequestRef, PRDetails?)] = [
            (ref(1), nil),
            (ref(2, "merged"), nil),
            (ref(3, "closed"), nil),
            (ref(4, nil), nil),
            (ref(5), details(5, draft: true)),
        ]
        XCTAssertEqual(PRLogic.reviewable(prs).map(\.number), [1, 5], "merged, closed and unreported PRs are left out")
    }

    func testGitHubStateWinsOverT3() {
        let prs: [(PullRequestRef, PRDetails?)] = [
            (ref(1), details(1, state: "merged")),
            (ref(2, nil), details(2)),
        ]
        XCTAssertEqual(PRLogic.reviewable(prs).map(\.number), [2])
    }

    func testMostUrgentFirst() {
        let prs: [(PullRequestRef, PRDetails?)] = [
            (ref(1), details(1, draft: true)),
            (ref(2), details(2, review: .approved)),
            (ref(3), details(3, checks: .failing)),
            (ref(4), details(4)),
        ]
        XCTAssertEqual(PRLogic.reviewable(prs).map(\.number), [3, 4, 2, 1], "failing, needs review, open, draft")
    }

    func testNoPRsNothingToReview() {
        XCTAssertTrue(PRLogic.reviewable([]).isEmpty)
        XCTAssertTrue(PRLogic.reviewable([(ref(1, "merged"), nil)]).isEmpty)
    }

    func testLabelAndHelp() {
        XCTAssertEqual(PRLogic.reviewLabel(1), "Review")
        XCTAssertEqual(PRLogic.reviewLabel(3), "Review 3")
        XCTAssertEqual(PRLogic.reviewHelp([ref(12)], target: .browser), "Review PR #12 in the browser")
        XCTAssertEqual(PRLogic.reviewHelp([ref(12345)], target: .donzoCode), "Review PR #12345 in Donzo Code")
        XCTAssertEqual(PRLogic.reviewHelp([ref(1), ref(2)], target: .browser), "Choose which of 2 open PRs to review")
    }
}
