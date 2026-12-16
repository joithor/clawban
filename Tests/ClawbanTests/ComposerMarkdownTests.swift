import XCTest
import AppKit
@testable import Clawban

final class ComposerMarkdownTests: XCTestCase {
    private func apply(_ e: ComposerMarkdown.Edit, to s: String) -> (String, Int) {
        (((s as NSString).replacingCharacters(in: e.range, with: e.replacement)), e.cursor)
    }

    func testFenceOpensABlockWithItsClosingFence() {
        let s = "```"
        let e = ComposerMarkdown.smartNewline(in: s, cursor: 3)
        XCTAssertNotNil(e)
        let (out, cur) = apply(e!, to: s)
        XCTAssertEqual(out, "```\n\n```")
        XCTAssertEqual(cur, 4)   // on the empty middle line
    }

    func testFenceWithLanguageAndTextBefore() {
        let s = "look:\n```swift"
        let e = ComposerMarkdown.smartNewline(in: s, cursor: (s as NSString).length)!
        let (out, cur) = apply(e, to: s)
        XCTAssertEqual(out, "look:\n```swift\n\n```")
        XCTAssertEqual(cur, (s as NSString).length + 1)
    }

    func testClosingFenceIsNotReopened() {
        let s = "```\ncode\n```"
        XCTAssertNil(ComposerMarkdown.smartNewline(in: s, cursor: (s as NSString).length))
    }

    func testNothingSpecialInsideACodeBlockEvenOnAListLine() {
        let s = "```\n- not a list"
        XCTAssertNil(ComposerMarkdown.smartNewline(in: s, cursor: (s as NSString).length))
    }

    func testBulletContinuesAndEmptyBulletEnds() {
        let s = "- one"
        let (out, cur) = apply(ComposerMarkdown.smartNewline(in: s, cursor: 5)!, to: s)
        XCTAssertEqual(out, "- one\n- ")
        XCTAssertEqual(cur, 8)
        let e = ComposerMarkdown.smartNewline(in: "- one\n- ", cursor: 8)!
        XCTAssertEqual(apply(e, to: "- one\n- ").0, "- one\n")
    }

    func testNumberedListCounts() {
        let s = "1. a\n2. b"
        let (out, _) = apply(ComposerMarkdown.smartNewline(in: s, cursor: (s as NSString).length)!, to: s)
        XCTAssertEqual(out, "1. a\n2. b\n3. ")
    }

    func testPlainLineHasNoSmartNewline() {
        XCTAssertNil(ComposerMarkdown.smartNewline(in: "hello", cursor: 5))
    }

    func testStylingKeepsTheTextAndAttachments() {
        let md = "- a `x`\n```\nlet y\n```\n[PLA-1 T](clawban://card/11111111-2222-3333-4444-555555555555)"
        let font = NSFont.systemFont(ofSize: 12)
        let attributed = NSMutableAttributedString(attributedString: ComposerPills.attributed(from: md, font: font, color: .white))
        let storage = NSTextStorage(attributedString: attributed)
        let before = storage.string
        ComposerMarkdown.style(storage, font: font, color: .white, accent: .systemBlue)
        XCTAssertEqual(storage.string, before)
        XCTAssertEqual(ComposerPills.markdown(from: storage), md)   // the pill survived styling
        let codeFont = storage.attribute(.font, at: (before as NSString).range(of: "let").location, effectiveRange: nil) as? NSFont
        XCTAssertTrue(codeFont?.fontDescriptor.symbolicTraits.contains(.monoSpace) ?? false)
    }

    func testCodeBlocksAreOneBoxNotStripedLines() {
        let md = "before\n```swift\nlet y = 1\n\nlet z = 2\n```\nafter `x`\n```\nopen"
        let font = NSFont.systemFont(ofSize: 12)
        let storage = NSTextStorage(string: md)
        ComposerMarkdown.style(storage, font: font, color: .white, accent: .systemBlue)
        let ns = md as NSString
        let blocks = ComposerMarkdown.codeBlockRanges(in: storage).map { ns.substring(with: $0) }
        XCTAssertEqual(blocks, ["```swift\nlet y = 1\n\nlet z = 2\n```", "```\nopen"],
                       "one run per block, blank lines and both fences included; an unclosed block runs to the end")
        // No per-line highlight inside a block, and its text is inset into the box.
        let inBlock = ns.range(of: "let z").location
        XCTAssertNil(storage.attribute(.backgroundColor, at: inBlock, effectiveRange: nil))
        let style = storage.attribute(.paragraphStyle, at: inBlock, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.headIndent, ComposerMarkdown.codeBlockInset)
        // Inline code keeps its own highlight; text outside blocks has no inset.
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: ns.range(of: "`x`").location, effectiveRange: nil))
        XCTAssertNil(storage.attribute(ComposerMarkdown.codeBlockKey, at: ns.range(of: "after").location, effectiveRange: nil))
        XCTAssertEqual((storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.headIndent ?? 0, 0)
    }

    func testRestyleKeepsBodyTextBaseColourWhenDraftStartsWithMarker() {
        let base = NSColor.white, accent = NSColor.systemBlue
        let storage = NSTextStorage(string: "1. hello\n2. ")
        ComposerMarkdown.style(storage, font: .systemFont(ofSize: 12), color: base, accent: accent)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, accent)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor, base)
    }
}
