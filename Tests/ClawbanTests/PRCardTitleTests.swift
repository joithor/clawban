import XCTest
@testable import Clawban

/// The card title for a pasted GitHub PR link. Nothing here runs gh.
final class PRCardTitleTests: XCTestCase {
    func testFormatsNumberRepoAndTitle() {
        XCTAssertEqual(PRCardTitle.format(number: 26918, owner: "curlimages", repo: "curl", title: "8.24.0"),
                       "#26918 curlimages/curl 8.24.0")
    }

    func testRecognizesPRLinksOnly() {
        XCTAssertTrue(PRCardTitle.isPRLink("https://github.com/curlimages/curl/pull/26918"))
        XCTAssertTrue(PRCardTitle.isPRLink("  https://github.com/curlimages/curl/pull/26918/files \n"))
        XCTAssertFalse(PRCardTitle.isPRLink("https://github.com/curlimages/curl/issues/26918"))
        XCTAssertFalse(PRCardTitle.isPRLink("https://example.com/curlimages/curl/pull/26918"))
        XCTAssertFalse(PRCardTitle.isPRLink("Fix the login bug"))
    }
}
