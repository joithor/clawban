import XCTest
@testable import Clawban

/// GFM table detection in mate chat messages.
final class MarkdownTableTests: XCTestCase {
    private func tables(_ text: String) -> [MarkdownTable] {
        MarkdownBlocks.parse(text).compactMap { if case .table(let t) = $0 { return t }; return nil }
    }

    func testBasicTable() {
        let text = """
        | Host | What it does | Ticket |
        |---|---|---|
        | skippy | Skippy's **webhooks** | PLA-1039 |
        | api | `serve` traffic | [PLA-1](https://linear.app/x) |
        """
        XCTAssertEqual(MarkdownBlocks.parse(text), [.table(MarkdownTable(
            header: ["Host", "What it does", "Ticket"],
            alignments: [.leading, .leading, .leading],
            rows: [["skippy", "Skippy's **webhooks**", "PLA-1039"],
                   ["api", "`serve` traffic", "[PLA-1](https://linear.app/x)"]]))])
    }

    func testAlignmentAndOptionalOuterPipes() {
        let t = tables("a | b | c | d\n:--- | :-: | --: | ---\n1 | 2 | 3 | 4")
        XCTAssertEqual(t.first?.alignments, [.leading, .center, .trailing, .leading])
        XCTAssertEqual(t.first?.header, ["a", "b", "c", "d"])
        XCTAssertEqual(t.first?.rows, [["1", "2", "3", "4"]])
    }

    func testEscapedPipe() {
        let t = tables("| cmd | note |\n|---|---|\n| `a \\| b` | x\\|y |")
        XCTAssertEqual(t.first?.rows, [["`a | b`", "x|y"]])
    }

    func testRaggedRowsArePaddedOrTruncated() {
        let t = tables("| a | b | c |\n|---|---|---|\n| 1 |\n| 1 | 2 | 3 | 4 | 5 |")
        XCTAssertEqual(t.first?.rows, [["1", "", ""], ["1", "2", "3"]])
    }

    func testParagraphWithPipesStaysText() {
        for text in ["Pipe it: `ls | grep x` then | sort.\nNext line here.",
                     "a | b\n---",
                     "| a | b |\n|---|---|---|",       // separator doesn't match the header
                     "```\n| a | b |\n|---|---|\n```"] {
            XCTAssertEqual(MarkdownBlocks.parse(text), [.text(text)], text)
        }
    }

    func testStreamingHeaderStaysTextUntilSeparator() {
        XCTAssertEqual(MarkdownBlocks.parse("Hosts:\n\n| Host | Ticket |"), [.text("Hosts:\n\n| Host | Ticket |")])
        XCTAssertEqual(tables("Hosts:\n\n| Host | Ticket |\n|---|---|").first?.rows, [])
    }

    func testTableBetweenParagraphs() {
        let text = "Here they are:\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nThat's **all**.\nBye"
        XCTAssertEqual(MarkdownBlocks.parse(text), [
            .text("Here they are:"),
            .table(MarkdownTable(header: ["a", "b"], alignments: [.leading, .leading], rows: [["1", "2"]])),
            .text("That's **all**.\nBye"),
        ])
        // A line without a pipe ends the table even without a blank line.
        XCTAssertEqual(MarkdownBlocks.parse("| a |\n|---|\n| 1 |\nAfter").last, .text("After"))
    }

    func testColumnWidths() {
        // Fits: natural widths.
        XCTAssertEqual(MarkdownTable.columnWidths(ideal: [50, 100], available: 300, floor: 64), [50, 100])
        // Narrow columns keep their width; the wide ones share the rest.
        XCTAssertEqual(MarkdownTable.columnWidths(ideal: [60, 400, 500], available: 300, floor: 64), [60, 120, 120])
        // Too many columns: never below the floor.
        XCTAssertEqual(MarkdownTable.columnWidths(ideal: [200, 200, 200], available: 90, floor: 64), [64, 64, 64])
    }
}
