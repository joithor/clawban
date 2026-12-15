import XCTest
@testable import Clawban

/// Block-level markdown in mate chat messages.
final class MarkdownRichTests: XCTestCase {
    func testPlainTextIsOneParagraph() {
        XCTAssertEqual(RichMarkdown.parse("Hello there, **all** good."), [.paragraph("Hello there, **all** good.")])
        XCTAssertEqual(RichMarkdown.parse("line one\nline two"), [.paragraph("line one\nline two")])
        XCTAssertEqual(RichMarkdown.parse(""), [])
    }

    func testParagraphsSplitOnBlankLines() {
        XCTAssertEqual(RichMarkdown.parse("a\n\n\nb"), [.paragraph("a"), .paragraph("b")])
    }

    func testHeadings() {
        XCTAssertEqual(RichMarkdown.parse("# One\n## Two ##\n### Three\n#### Four\nbody\n#hashtag"), [
            .heading(level: 1, text: "One"),
            .heading(level: 2, text: "Two"),
            .heading(level: 3, text: "Three"),
            .heading(level: 4, text: "Four"),
            .paragraph("body\n#hashtag"),
        ])
    }

    func testNestedBullets() {
        let text = """
        - top
          - child
            - grandchild
          * child two
        + back to top
        """
        XCTAssertEqual(RichMarkdown.parse(text), [.list([
            RichListItem(level: 0, marker: .bullet, text: "top"),
            RichListItem(level: 1, marker: .bullet, text: "child"),
            RichListItem(level: 2, marker: .bullet, text: "grandchild"),
            RichListItem(level: 1, marker: .bullet, text: "child two"),
            RichListItem(level: 0, marker: .bullet, text: "back to top"),
        ])])
    }

    func testTabIndentNests() {
        XCTAssertEqual(RichMarkdown.parse("- a\n\t- b"), [.list([
            RichListItem(level: 0, marker: .bullet, text: "a"),
            RichListItem(level: 1, marker: .bullet, text: "b"),
        ])])
    }

    func testNumberedList() {
        XCTAssertEqual(RichMarkdown.parse("1. one\n2) two\n10. ten"), [.list([
            RichListItem(level: 0, marker: .number(1), text: "one"),
            RichListItem(level: 0, marker: .number(2), text: "two"),
            RichListItem(level: 0, marker: .number(10), text: "ten"),
        ])])
    }

    func testContinuationLinesFoldIntoItem() {
        let text = """
        - first item
        wraps here
        - second
          indented more

          after a blank, indented

        not indented ends the list
        """
        XCTAssertEqual(RichMarkdown.parse(text), [
            .list([
                RichListItem(level: 0, marker: .bullet, text: "first item\nwraps here"),
                RichListItem(level: 0, marker: .bullet, text: "second\nindented more\n\nafter a blank, indented"),
            ]),
            .paragraph("not indented ends the list"),
        ])
    }

    func testBlankLineBetweenItemsKeepsOneList() {
        XCTAssertEqual(RichMarkdown.parse("- a\n\n- b"), [.list([
            RichListItem(level: 0, marker: .bullet, text: "a"),
            RichListItem(level: 0, marker: .bullet, text: "b"),
        ])])
    }

    func testFencedCode() {
        let text = """
        Run this:
        ```swift
        let x = 1
          if x > 0 { print("- not a list") }

        # not a heading
        ```
        done
        """
        XCTAssertEqual(RichMarkdown.parse(text), [
            .paragraph("Run this:"),
            .code(language: "swift", code: "let x = 1\n  if x > 0 { print(\"- not a list\") }\n\n# not a heading"),
            .paragraph("done"),
        ])
    }

    func testUnclosedFenceIsStillCode() {
        XCTAssertEqual(RichMarkdown.parse("Here:\n```\nmake test\n| a | b |"),
                       [.paragraph("Here:"), .code(language: nil, code: "make test\n| a | b |")])
        XCTAssertEqual(RichMarkdown.parse("```"), [.code(language: nil, code: "")])
    }

    func testQuote() {
        XCTAssertEqual(RichMarkdown.parse("> quoted **text**\n>second line\nafter"),
                       [.quote("quoted **text**\nsecond line"), .paragraph("after")])
    }

    func testRules() {
        XCTAssertEqual(RichMarkdown.parse("above\n\n---\nbelow\n***\n* * *"),
                       [.paragraph("above"), .rule, .paragraph("below"), .rule, .rule])
    }

    func testBoldLineIsNotAList() {
        XCTAssertEqual(RichMarkdown.parse("**Bold:**\n*it*"), [.paragraph("**Bold:**\n*it*")])
    }

    func testRealisticMessage() {
        let text = """
        The proposal is in the agent's thread.

        **Two things need attention now:**
        - The lab is up and idle. Do you want it torn down?
        - The findings expire on 2026-12-21.

        The proposed cycle
        1. Read a findings register.
        2. Run on the VM, one area at a time:
           - re-check every open finding;
           - review code changed since the last run;
        3. Results: one file.
        """
        XCTAssertEqual(RichMarkdown.parse(text), [
            .paragraph("The proposal is in the agent's thread."),
            .paragraph("**Two things need attention now:**"),
            .list([
                RichListItem(level: 0, marker: .bullet, text: "The lab is up and idle. Do you want it torn down?"),
                RichListItem(level: 0, marker: .bullet, text: "The findings expire on 2026-12-21."),
            ]),
            .paragraph("The proposed cycle"),
            .list([
                RichListItem(level: 0, marker: .number(1), text: "Read a findings register."),
                RichListItem(level: 0, marker: .number(2), text: "Run on the VM, one area at a time:"),
                RichListItem(level: 1, marker: .bullet, text: "re-check every open finding;"),
                RichListItem(level: 1, marker: .bullet, text: "review code changed since the last run;"),
                RichListItem(level: 0, marker: .number(3), text: "Results: one file."),
            ]),
        ])
    }

    func testStreamingPrefixesNeverCrash() {
        let text = "# T\n- a\n  1) b\n```py\nx = 1\n```\n> q\n---\n**x**"
        for n in 0...text.count {
            _ = RichMarkdown.parse(String(text.prefix(n)))
        }
    }
}
