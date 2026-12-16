import AppKit
import XCTest
@testable import Clawban

@MainActor
final class MateChatComposerTests: XCTestCase {
    private let board = UUID()
    private func card(_ title: String, ident: String? = nil, prs: [PullRequestRef] = [], branch: String? = nil,
                      on b: UUID? = nil) -> Card {
        var c = Card(boardID: b ?? board, columnID: UUID(), title: title,
                     linear: ident.map { CardLinear(issueID: "i-\($0)", identifier: $0, url: "https://linear.app/x") })
        if !prs.isEmpty || branch != nil { c.agent = CardAgent(threadID: "t-\(title)", branch: branch, pullRequests: prs) }
        return c
    }

    func testTokenFindsTheAtWordBeforeTheCursor() {
        XCTAssertEqual(CardMentions.token(in: "look at @PLA-1", cursor: 14)?.query, "PLA-1")
        XCTAssertEqual(CardMentions.token(in: "look at @PLA-1", cursor: 14)?.range, NSRange(location: 8, length: 6))
        XCTAssertEqual(CardMentions.token(in: "@fix the exp", cursor: 12)?.query, "fix the exp", "Titles have spaces")
        XCTAssertNil(CardMentions.token(in: "mail me@example.com", cursor: 19), "An email isn't a mention")
        XCTAssertNil(CardMentions.token(in: "hi @x\nnext line", cursor: 15), "Not across a line break")
        XCTAssertEqual(CardMentions.token(in: "@", cursor: 1)?.query, "")
    }

    func testSearchByIdentifierTitlePRAndBranch() {
        let pr = PullRequestRef(number: 25120, url: "https://github.com/o/r/pull/25120", state: "open")
        let a = card("Fix the export", ident: "PLA-12", prs: [pr], branch: "sid/export-fix")
        let b = card("Planner rewrite", ident: "PLA-99")
        let other = card("Fix login", on: UUID())
        let all = [b, other, a]
        let search = { (q: String) in CardMentions.search(all, query: q, boardID: self.board, details: { _ in nil }).map(\.card.id) }
        XCTAssertEqual(search("pla-12"), [a.id])
        XCTAssertEqual(Set(search("PLA")), [a.id, b.id], "Same board, by identifier")
        XCTAssertEqual(search("fix"), [a.id, other.id], "This board first")
        XCTAssertEqual(search("export fix"), [a.id], "Words in any order")
        XCTAssertEqual(search("#25120"), [a.id])
        XCTAssertEqual(search("25120"), [a.id])
        XCTAssertEqual(search("pull/25120"), [a.id])
        XCTAssertEqual(search("export-fix"), [a.id], "Branch")
        XCTAssertEqual(Set(search("")), [a.id, b.id])
        XCTAssertEqual(search("nothing like it"), [])
    }

    func testEmptyQueryOrdersByColumnAndCarriesTheStatus() {
        let cols = [BoardColumn(name: "Triage", role: .backlog), BoardColumn(name: "To Do", role: .todo),
                    BoardColumn(name: "Done", role: .done)]
        func inCol(_ i: Int, _ t: String) -> Card { var c = card(t); c.columnID = cols[i].id; return c }
        let done = inCol(2, "Shipped"), triage = inCol(0, "Fresh"), todo = inCol(1, "Next")
        let lookup = { (c: Card) in cols.firstIndex { $0.id == c.columnID }.map { ($0, cols[$0]) } }
        let r = CardMentions.search([done, todo, triage], query: "", boardID: board, details: { _ in nil }, column: lookup)
        XCTAssertEqual(r.map(\.card.id), [triage.id, todo.id, done.id])
        XCTAssertEqual(r.map { $0.column?.name }, ["Triage", "To Do", "Done"])
    }

    func testSearchMatchesThePRsTitleFromGitHub() {
        let pr = PullRequestRef(number: 7, url: "u7", state: "open")
        let a = card("Cleanup", prs: [pr])
        let d = PRDetails(url: "u7", number: 7, title: "Speed up the importer", state: "open", isDraft: false,
                          review: .none, checks: .passing)
        let hit = CardMentions.search([a], query: "importer", boardID: board, details: { $0 == "u7" ? d : nil })
        XCTAssertEqual(hit.first?.card.id, a.id)
        XCTAssertEqual(hit.first?.detail, "PR #7 Speed up the importer")
    }

    func testCommandClickedCardGoesAtTheCursorWithSpaces() {
        let c = card("Export", ident: "PLA-3")
        let ref = CardMentions.reference(for: c)
        // Mid-word neighbours get a space on each side; the cursor lands after the trailing space.
        let mid = CardMentions.insert(c, into: "lookat this", at: 4)
        XCTAssertEqual(mid.text, "look \(ref) at this")
        XCTAssertEqual(mid.cursor, ("look \(ref) " as NSString).length)
        // Next to existing spaces, no doubles.
        XCTAssertEqual(CardMentions.insert(c, into: "see  now", at: 4).text, "see \(ref) now")
        // No cursor yet, or a stale one past the end: appended.
        XCTAssertEqual(CardMentions.insert(c, into: "hi", at: nil).text, "hi \(ref) ")
        XCTAssertEqual(CardMentions.insert(c, into: "hi", at: 99).text, "hi \(ref) ")
        XCTAssertEqual(CardMentions.insert(c, into: "", at: 0).text, "\(ref) ")
    }

    func testInsertWritesACardLinkTheMateCanResolve() {
        let c = card("Fix [the] export", ident: "PLA-12")
        XCTAssertEqual(CardMentions.reference(for: c), "[PLA-12 Fix (the) export](clawban://card/\(c.id.uuidString))")
        let result = CardMentions.insert(c, into: "see @pla and more", replacing: NSRange(location: 4, length: 4))
        XCTAssertTrue(result.text.hasPrefix("see [PLA-12 Fix (the) export](clawban://card/"), result.text)
        XCTAssertTrue(result.text.hasSuffix(") and more"), result.text)
        XCTAssertEqual(result.cursor, ("see " + CardMentions.reference(for: c) + " " as NSString).length)
    }

    func testMatePanelIsOpenPerBoard() {
        let store = AppStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID()).json"))
        let one = store.addBoard(Board(name: "One", columns: Board.personalColumns()))
        let two = store.addBoard(Board(name: "Two", columns: Board.personalColumns()))
        store.selectedBoardID = one.id
        store.matePanelOpen = true
        XCTAssertTrue(store.matePanelOpen)
        store.selectedBoardID = two.id
        XCTAssertFalse(store.matePanelOpen, "Another board's mate stays closed")
        store.selectedBoardID = one.id
        XCTAssertTrue(store.matePanelOpen, "And is still open when you come back")
        store.matePanelOpen = false
        XCTAssertFalse(store.matePanelOpen)
    }

    func testPastedImageDataBecomesAnAttachment() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let pb = NSPasteboard(name: NSPasteboard.Name("clawban-test-\(UUID())"))
            pb.clearContents()
            pb.setData(type == .png ? png : try XCTUnwrap(rep.tiffRepresentation), forType: type)
            XCTAssertTrue(MateAttachments.canRead(pb), "\(type)")
            let saved = MateAttachments.save(from: pb)
            XCTAssertEqual(saved.count, 1, "\(type)")
            saved.forEach(MateAttachments.discard)
        }
    }
}

@MainActor
final class ComposerPillsTests: XCTestCase {
    private let font = NSFont.systemFont(ofSize: 12.5)
    private let id1 = "A09DB16F-8F55-4C9D-88A1-AA9B7951F35A"
    private let id2 = "B09DB16F-8F55-4C9D-88A1-AA9B7951F35B"

    private func attr(_ s: String) -> NSAttributedString { ComposerPills.attributed(from: s, font: font, color: .white) }

    func testRoundTripWithTextAroundAndTwoMentions() {
        let md = "regarding [PLA-1 One](clawban://card/\(id1)) and [PLA-2 Two](clawban://card/\(id2)) please"
        let a = attr(md)
        XCTAssertEqual(a.length, "regarding ".count + 1 + " and ".count + 1 + " please".count)
        XCTAssertEqual(ComposerPills.markdown(from: a), md)
    }

    func testNonCardLinkStaysText() {
        let md = "see [docs](https://example.com) and [x](clawban://board/\(id1))"
        let a = attr(md)
        XCTAssertEqual(a.length, (md as NSString).length)
        XCTAssertEqual(ComposerPills.markdown(from: a), md)
    }

    func testOffsetsMapBetweenViewAndMarkdown() {
        let link = "[PLA-1 One](clawban://card/\(id1))"
        let md = "a \(link) b"
        let a = attr(md)
        XCTAssertEqual(ComposerPills.plainOffset(in: a, at: 3), 2 + (link as NSString).length)
        XCTAssertEqual(ComposerPills.viewOffset(in: a, plain: 2 + (link as NSString).length), 3)
        XCTAssertEqual(ComposerPills.viewOffset(in: a, plain: (md as NSString).length), a.length)
    }
}
