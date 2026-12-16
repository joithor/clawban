import XCTest
@testable import Clawban

/// A mission stage's proof taken from its PR description (`PRProof`): which section counts, where it ends, what is
/// dropped, and that the PR query reads the body for it. Capture into a mission is in `MissionTests`.
final class PRProofTests: XCTestCase {
    private func proof(_ body: String?) -> String? { PRProof.extract(body: body) }

    // MARK: Which section

    func testEveryHeadingLevelCounts() {
        for n in 1...6 {
            XCTAssertEqual(proof("## Summary\nThe change.\n\n" + String(repeating: "#", count: n) + " Proof\nSaw it work."),
                           "Saw it work.", "level \(n)")
        }
        XCTAssertNil(proof("####### Proof\nSaw it work."), "Seven #s isn't a heading")
        XCTAssertNil(proof("##Proof\nSaw it work."), "No space after the #s isn't a heading")
        XCTAssertNil(proof("    ## Proof\nSaw it work."), "Indented four spaces is code, not a heading")
        XCTAssertEqual(proof("   ## Proof\nSaw it."), "Saw it.", "Up to three spaces of indent is still a heading")
    }

    func testHeadingNamesAreCaseInsensitiveAndBare() {
        XCTAssertEqual(proof("## PROOF\nA"), "A")
        XCTAssertEqual(proof("## proof of work\nA"), "A")
        XCTAssertEqual(proof("### Verification:\nA"), "A")
        XCTAssertEqual(proof("## **Screenshots**\nA"), "A")
        XCTAssertEqual(proof("## Verified ##\nA"), "A", "closing #s are dropped")
        XCTAssertEqual(proof("## `Proof`\nA"), "A")
        XCTAssertNil(proof("## Proofreading\nA"), "Only the whole title counts")
        XCTAssertNil(proof("## Test plan\nRan the tests."))
    }

    func testNoSectionOrNoBody() {
        XCTAssertNil(proof(nil))
        XCTAssertNil(proof(""))
        XCTAssertNil(proof("Just a description.\n\n## Summary\nThe change. Proof: none."))
    }

    func testAnEmptySectionIsNoProof() {
        XCTAssertNil(proof("## Proof\n\n## Notes\nSomething else."))
        XCTAssertNil(proof("## Proof\n   \n"))
        XCTAssertNil(proof("## Proof\n<!-- Steps, what you saw, screenshots -->\n"), "A template's hint alone isn't proof")
        XCTAssertEqual(proof("## Proof\n\n## Verification\nSaw it."), "Saw it.", "An empty Proof gives way to a later one")
    }

    func testFirstSectionWins() {
        XCTAssertEqual(proof("## Proof\nFirst.\n## Verification\nSecond."), "First.")
    }

    // MARK: Where it ends

    func testSectionEndsAtASameOrHigherHeadingAndKeepsLowerOnes() {
        XCTAssertEqual(proof("## Proof\nA\n### Details\nB\n## Notes\nC"), "A\n### Details\nB")
        XCTAssertEqual(proof("### Proof\nA\n# Title\nC"), "A")
        XCTAssertEqual(proof("## Proof\nA\n## Notes\nC"), "A")
        XCTAssertEqual(proof("# Summary\nx\n## Proof\nA\n\n- step\n"), "A\n\n- step", "Runs to the end with no heading after")
    }

    func testAHeadingInsideACodeFenceIsIgnored() {
        XCTAssertEqual(proof("## Summary\n```\n## Proof\nnot this\n```\n## Proof\nreal"), "real",
                       "A Proof heading in a code block isn't the section")
        XCTAssertEqual(proof("## Proof\n```sh\n# run it\nmake run\n```\nSaw it.\n## Notes\nx"),
                       "```sh\n# run it\nmake run\n```\nSaw it.", "A # line in a code block doesn't end the section")
        XCTAssertEqual(proof("## Proof\n~~~\n## Notes\n```\nstill code\n~~~\nSaw it.\n## Notes\nx"),
                       "~~~\n## Notes\n```\nstill code\n~~~\nSaw it.", "Only the same fence closes it")
    }

    // MARK: What is kept

    func testHTMLCommentsAreStripped() {
        XCTAssertEqual(proof("## Proof\n<!-- Describe the steps -->\n1. Opened Trail 4."), "1. Opened Trail 4.")
        XCTAssertEqual(proof("## Proof\n<!--\nmulti\nline\n-->\nSaw it.\n<!-- ## Notes -->\nAnd more."), "Saw it.\n\nAnd more.")
    }

    func testLinksAreKeptAsWritten() {
        let s = "1. Pressed Export.\n![Result](https://github.com/demo/trailhead/assets/x.png)\nVideo: https://example.com/v.mp4"
        XCTAssertEqual(proof("## Proof\n" + s), s)
    }

    func testWindowsLineEndings() {
        XCTAssertEqual(proof("## Summary\r\nx\r\n## Proof\r\nstep 1\r\nstep 2\r\n## Notes\r\ny"), "step 1\nstep 2")
        XCTAssertEqual(proof("## Proof\rold mac\r## Notes\rz"), "old mac")
    }

    func testLongProofIsCapped() throws {
        let p = try XCTUnwrap(proof("## Proof\n" + String(repeating: "a", count: 2000)))
        XCTAssertEqual(p.count, PRProof.limit + 1)
        XCTAssertTrue(p.hasSuffix("…"))
        XCTAssertEqual(p.dropLast(), Substring(String(repeating: "a", count: PRProof.limit)))
        let exact = String(repeating: "b", count: PRProof.limit)
        XCTAssertEqual(proof("## Proof\n" + exact), exact, "At the limit nothing is cut")
    }

    // MARK: The PR query

    func testTheQueryReadsTheBody() {
        XCTAssertTrue(PRQuery.fragment.contains(" body "), PRQuery.fragment)
    }

    func testDetailsTakeTheProofSectionOnly() throws {
        let node: [String: Any] = ["number": 41, "url": "https://github.com/demo/trailhead/pull/41", "title": "GPX writer",
                                   "state": "OPEN", "isDraft": false,
                                   "body": "## Summary\nWrites GPX.\n\n## Proof\n1. Exported Trail 4.\n2. It opened.\n\n## Notes\nnone"]
        let d = try XCTUnwrap(PRQuery.details(node))
        XCTAssertEqual(d.proofText, "1. Exported Trail 4.\n2. It opened.")

        var noBody = node
        noBody["body"] = nil
        XCTAssertNil(try XCTUnwrap(PRQuery.details(noBody)).proofText)
        noBody["body"] = NSNull()
        XCTAssertNil(try XCTUnwrap(PRQuery.details(noBody)).proofText, "GitHub sends null for an empty description")
        noBody["body"] = "## Summary\nNo proof here."
        XCTAssertNil(try XCTUnwrap(PRQuery.details(noBody)).proofText)
    }

    func testDetailsDecodeWithAndWithoutProofText() throws {
        var d = PRDetails(url: "https://github.com/demo/trailhead/pull/41", number: 41, title: "GPX writer", state: "open",
                          isDraft: false, review: .reviewRequired, checks: .passing)
        d.proofText = "Saw it."
        let round = try JSONDecoder().decode(PRDetails.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(round, d)

        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as? [String: Any])
        dict["proofText"] = nil
        let old = try JSONDecoder().decode(PRDetails.self, from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertNil(old.proofText, "Details saved before proofText existed still decode")
        XCTAssertEqual(old.number, 41)
    }
}
