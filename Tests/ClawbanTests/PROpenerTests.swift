import XCTest
@testable import Clawban

final class PROpenerTests: XCTestCase {
    let pr = "https://github.com/acme/widgets/pull/42"
    let yes: (URL) -> Bool = { _ in true }
    let no: (URL) -> Bool = { _ in false }

    func testBrowserKeepsGitHubURL() {
        XCTAssertEqual(PROpener.destination(for: pr, target: .browser, hasHandler: yes)?.absoluteString, pr)
    }

    func testDonzoMapping() {
        XCTAssertEqual(PROpener.destination(for: pr, target: .donzoCode, hasHandler: yes)?.absoluteString,
                       "donzo-code://pr/acme/widgets/42")
    }

    func testToleratesTrailingPathQueryFragment() {
        for u in [pr + "/files", pr + "?diff=split", pr + "#issuecomment-1", pr + "/files?x=1#y"] {
            XCTAssertEqual(PROpener.destination(for: u, target: .donzoCode, hasHandler: yes)?.absoluteString,
                           "donzo-code://pr/acme/widgets/42", u)
        }
    }

    func testNonGitHubFallsBack() {
        for u in ["https://gitlab.com/a/b/pull/1", "https://github.com/a/b/issues/1", "https://github.com/a/b/pull/x"] {
            XCTAssertEqual(PROpener.destination(for: u, target: .donzoCode, hasHandler: yes)?.absoluteString, u)
        }
    }

    func testMissingHandlerFallsBack() {
        XCTAssertEqual(PROpener.destination(for: pr, target: .donzoCode, hasHandler: no)?.absoluteString, pr)
    }

    func testCustomTemplate() {
        let t = "myapp://open?o={owner}&r={repo}&n={number}&u={url}"
        let out = PROpener.destination(for: pr, target: .custom, template: t, hasHandler: yes)?.absoluteString
        XCTAssertEqual(out, "myapp://open?o=acme&r=widgets&n=42&u=https%3A%2F%2Fgithub%2Ecom%2Facme%2Fwidgets%2Fpull%2F42")
    }

    func testLinearReviewURL() {
        for u in [pr, pr + "/files?x=1#y"] {
            XCTAssertEqual(PROpener.linearURL(for: u)?.absoluteString, "https://linear.review/acme/widgets/pull/42", u)
        }
        XCTAssertNil(PROpener.linearURL(for: "https://gitlab.com/a/b/pull/1"))
    }

    func testEmptyCustomTemplateFallsBack() {
        XCTAssertEqual(PROpener.destination(for: pr, target: .custom, template: "  ", hasHandler: yes)?.absoluteString, pr)
    }
}
