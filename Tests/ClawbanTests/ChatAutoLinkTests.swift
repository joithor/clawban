import XCTest
@testable import Clawban

/// Card and PR mentions in chat messages become clawban:// links.
final class ChatAutoLinkTests: XCTestCase {
    private static func card(_ identifier: String?, prs: [(Int, String)] = []) -> Card {
        var c = Card(boardID: UUID(), columnID: UUID(), title: "Card")
        if let identifier {
            c.linear = CardLinear(issueID: "i-\(identifier)", identifier: identifier, url: "https://linear.app/x/issue/\(identifier)")
        }
        if !prs.isEmpty {
            var agent = CardAgent(threadID: "t")
            agent.pullRequests = prs.map { PullRequestRef(number: $0.0, url: $0.1, state: "open") }
            c.agent = agent
        }
        return c
    }

    private let a = ChatAutoLinkTests.card("PLA-1868", prs: [(26209, "https://github.com/vitalizecare/web-app/pull/26209")])
    private let b = ChatAutoLinkTests.card("PLA-1900", prs: [(5312, "https://github.com/vitalizecare/internal-apps/pull/5312"),
                                           (5393, "https://github.com/vitalizecare/web-app/pull/5393")])
    private let c = ChatAutoLinkTests.card(nil, prs: [(5312, "https://github.com/vitalizecare/web-app/pull/5312"),
                                    (12, "https://github.com/vitalizecare/web-app/pull/12")])

    private var index: ChatLinkIndex { ChatLinkIndex(cards: [a, b, c]) }

    private func url(_ card: Card) -> String { DeepLink.card(card.id).string }

    func testLinearIdIsLinked() {
        XCTAssertEqual(ChatAutoLink.link("Working on PLA-1868 now.", index: index),
                       "Working on [PLA-1868](\(url(a))) now.")
        XCTAssertEqual(ChatAutoLink.link("see pla-1900.", index: index), "see [pla-1900](\(url(b))).")
    }

    func testUnknownIdIsUntouched() {
        let s = "PLA-9999 and ABC-12 are unknown"
        XCTAssertEqual(ChatAutoLink.link(s, index: index), s)
    }

    func testPlainNumberLinksToThePROnlyWhenUnique() {
        XCTAssertEqual(ChatAutoLink.link("PR #26209 is up", index: index), "PR [#26209](https://github.com/vitalizecare/web-app/pull/26209) is up")
        XCTAssertEqual(ChatAutoLink.link("#5393 merged", index: index), "[#5393](https://github.com/vitalizecare/web-app/pull/5393) merged")
        // 5312 is on two cards
        XCTAssertEqual(ChatAutoLink.link("#5312 is ambiguous", index: index), "#5312 is ambiguous")
    }

    func testShortNumbersAreUntouched() {
        XCTAssertEqual(ChatAutoLink.link("item #12 and #1", index: index), "item #12 and #1")
    }

    func testRepoQualifiedNumbersLinkTheRightPR() {
        XCTAssertEqual(ChatAutoLink.link("internal-apps#5312", index: index), "[internal-apps#5312](https://github.com/vitalizecare/internal-apps/pull/5312)")
        XCTAssertEqual(ChatAutoLink.link("web-app#5312", index: index), "[web-app#5312](https://github.com/vitalizecare/web-app/pull/5312)")
        XCTAssertEqual(ChatAutoLink.link("vitalizecare/internal-apps#5312.", index: index),
                       "[vitalizecare/internal-apps#5312](https://github.com/vitalizecare/internal-apps/pull/5312).")
        XCTAssertEqual(ChatAutoLink.link("other-repo#5312", index: index), "other-repo#5312")
    }

    func testFencedCodeIsUntouched() {
        let s = "before PLA-1868\n```\nPLA-1868 #26209\n```\n~~~sh\nPLA-1900\n~~~\nafter #26209\n"
        XCTAssertEqual(ChatAutoLink.link(s, index: index),
                       "before [PLA-1868](\(url(a)))\n```\nPLA-1868 #26209\n```\n~~~sh\nPLA-1900\n~~~\nafter [#26209](https://github.com/vitalizecare/web-app/pull/26209)\n")
    }

    func testInlineCodeLinksAndURLsAreUntouched() {
        for s in ["run `PLA-1868` and `fix #26209`",
                  "[PLA-1868](https://linear.app/x/issue/PLA-1868)",
                  "[the PR #26209](https://example.com)",
                  "https://github.com/vitalizecare/web-app/pull/26209",
                  "<https://github.com/vitalizecare/web-app/pull/26209#issuecomment-123456>",
                  "https://linear.app/x/issue/PLA-1868/some-title",
                  "[PLA-1868](clawban://card/\(UUID().uuidString))"] {
            XCTAssertEqual(ChatAutoLink.link(s, index: index), s, s)
        }
    }

    func testNoMatchesLeavesTextIdentical() {
        let s = "Nothing here — just words, a dash-ed thing and a # sign.\n\n- list\n"
        XCTAssertEqual(ChatAutoLink.link(s, index: index), s)
        XCTAssertEqual(ChatAutoLink.link("PLA-1868", index: ChatLinkIndex()), "PLA-1868")
    }

    func testBoldIsLinkedInside() {
        XCTAssertEqual(ChatAutoLink.link("**PLA-1868:** done", index: index), "**[PLA-1868](\(url(a))):** done")
    }

    func testBranchNamesAndEntitiesAreUntouched() {
        let s = "branch feature/PLA-1868-fix and &#26209; and PLA-1868-fix"
        XCTAssertEqual(ChatAutoLink.link(s, index: index), s)
    }

    func testSeveralMentionsInTablesAndLists() {
        let s = "| Card | PR |\n|---|---|\n| PLA-1900 | #5393 |\n- PLA-1868 (#26209)"
        XCTAssertEqual(ChatAutoLink.link(s, index: index),
                       "| Card | PR |\n|---|---|\n| [PLA-1900](\(url(b))) | [#5393](https://github.com/vitalizecare/web-app/pull/5393) |\n- [PLA-1868](\(url(a))) ([#26209](https://github.com/vitalizecare/web-app/pull/26209))")
    }

    func testClawbanLinksParseBackToTheCard() {
        let linked = ChatAutoLink.link("PLA-1868", index: index)
        let link = try? XCTUnwrap(linked.split(separator: "(").last?.dropLast())
        XCTAssertEqual(DeepLink(url: URL(string: String(link ?? ""))!), .card(a.id))
    }
}

final class ChatAutoLinkDeepLinkTests: XCTestCase {
    func testBareDeepLinksBecomeNamedLinks() {
        let id = UUID()
        let text = "I left it in your inbox (clawban://board/\(id.uuidString)/inbox). Also clawban://card/\(id.uuidString)."
        let out = ChatAutoLink.link(text, index: ChatLinkIndex())
        XCTAssertTrue(out.contains("([Open inbox](clawban://board/\(id.uuidString)/inbox))"), out)
        XCTAssertTrue(out.contains("[Open card](clawban://card/\(id.uuidString))."), out)
    }

    func testExistingMarkdownLinkIsLeftAlone() {
        let text = "[Open in Clawban](clawban://board/\(UUID().uuidString)/inbox)"
        XCTAssertEqual(ChatAutoLink.link(text, index: ChatLinkIndex()), text)
    }
}
