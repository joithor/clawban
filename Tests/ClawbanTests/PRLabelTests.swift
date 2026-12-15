import XCTest
@testable import Clawban

/// Board PR labels: parsing the settings field, choosing which PRs to label, reading gh's errors, and old stores.
/// Nothing here runs gh.
@MainActor
final class PRLabelTests: XCTestCase {
    private func pr(_ n: Int, _ state: String? = "open") -> PullRequestRef {
        PullRequestRef(number: n, url: "https://github.com/demo/trailhead/pull/\(n)", state: state)
    }

    private func card(_ prs: [PullRequestRef], labelled: [String]? = nil) -> Card {
        var c = Card(boardID: UUID(), columnID: UUID(), title: "Card")
        var agent = CardAgent(threadID: "t")
        agent.pullRequests = prs
        c.agent = agent
        c.labelledPRs = labelled
        return c
    }

    // MARK: Parsing

    func testParseTrimsDedupesAndDropsEmpty() {
        XCTAssertEqual(PRLabelLogic.parse(" security-audit, ai-generated ,,  , Security-Audit,ai-generated "),
                       ["security-audit", "ai-generated"])
        XCTAssertEqual(PRLabelLogic.parse(""), [])
        XCTAssertEqual(PRLabelLogic.parse(" , ,"), [])
        XCTAssertEqual(PRLabelLogic.parse("help wanted"), ["help wanted"], "spaces inside a label are kept")
        XCTAssertEqual(PRLabelLogic.normalize(["a, b", "c", " a "]), ["a", "b", "c"])
        XCTAssertEqual(PRLabelLogic.format(["a", "b"]), "a, b")
    }

    // MARK: Board Settings

    func testLabelsSectionShowsWhenAgentsCanOpenPRs() {
        let plain = Card(boardID: UUID(), columnID: UUID(), title: "Chore")
        var ownProject = plain
        ownProject.t3 = T3Link(projectID: "p", projectTitle: "P", workspaceRoot: "/r/p")
        let withAgent = card([])

        XCTAssertTrue(PRLabelLogic.showsSettings(boardUsesT3: true, labels: [], cards: []))
        XCTAssertFalse(PRLabelLogic.showsSettings(boardUsesT3: false, labels: [], cards: []))
        XCTAssertFalse(PRLabelLogic.showsSettings(boardUsesT3: false, labels: [], cards: [plain]))
        // A board without a T3 project whose cards are New T3 Sessions.
        XCTAssertTrue(PRLabelLogic.showsSettings(boardUsesT3: false, labels: [], cards: [plain, ownProject]))
        XCTAssertTrue(PRLabelLogic.showsSettings(boardUsesT3: false, labels: [], cards: [withAgent]))
        XCTAssertTrue(PRLabelLogic.showsSettings(boardUsesT3: false, labels: ["ai-generated"], cards: []),
                      "labels already set can still be changed")
    }

    // MARK: Which PRs

    func testOnlyNewOpenUnlabelledPRsWhenTheBoardHasLabels() {
        let labels = ["ai-generated"]
        let c = card([pr(1), pr(2, "merged"), pr(3, "closed"), pr(4), pr(5)], labelled: [pr(4).url])

        // New on this refresh: 1, 2, 3 and 4. 2 and 3 aren't open, 4 was labelled already, 5 isn't new.
        let new: Set<String> = [pr(1).url, pr(2).url, pr(3).url, pr(4).url]
        XCTAssertEqual(PRLabelLogic.prsToLabel(card: c, boardLabels: labels, candidates: new).map(\.number), [1])
        // Without candidates (Label existing PRs), every open unlabelled PR.
        XCTAssertEqual(PRLabelLogic.prsToLabel(card: c, boardLabels: labels).map(\.number), [1, 5])
        // A board without labels labels nothing.
        XCTAssertEqual(PRLabelLogic.prsToLabel(card: c, boardLabels: [], candidates: new), [])
        // A card without an agent has nothing to label.
        XCTAssertEqual(PRLabelLogic.prsToLabel(card: Card(boardID: UUID(), columnID: UUID(), title: "x"), boardLabels: labels), [])
    }

    func testGHStateWinsAndDraftsCount() {
        let c = card([pr(1), pr(2), pr(3, nil)])
        let details: [String: PRDetails] = [
            pr(1).url: PRDetails(url: pr(1).url, number: 1, title: "", state: "merged", isDraft: false, review: .none, checks: .none),
            pr(2).url: PRDetails(url: pr(2).url, number: 2, title: "", state: "open", isDraft: true, review: .none, checks: .none),
        ]
        let picked = PRLabelLogic.prsToLabel(card: c, boardLabels: ["x"], details: { details[$0] })
        XCTAssertEqual(picked.map(\.number), [2], "merged per gh is skipped, a draft is labelled, an unknown state is skipped")
    }

    // MARK: gh errors

    func testMissingLabelFromGHError() {
        XCTAssertEqual(PRLabelLogic.missingLabels(inGHError: "could not add label: 'security-audit' not found\n"), ["security-audit"])
        XCTAssertEqual(PRLabelLogic.missingLabels(inGHError: "could not add label: 'help wanted' not found"), ["help wanted"])
        XCTAssertEqual(PRLabelLogic.missingLabels(inGHError: "labels not found: foo, bar"), ["foo", "bar"])
        XCTAssertNil(PRLabelLogic.missingLabels(inGHError: "GraphQL: Could not resolve to a PullRequest with the number of 9. (repository.pullRequest)"))
        XCTAssertNil(PRLabelLogic.missingLabels(inGHError: "HTTP 404: Not Found (https://api.github.com/graphql)"))
        XCTAssertNil(PRLabelLogic.missingLabels(inGHError: ""))
    }

    func testOutcome() {
        XCTAssertEqual(PRLabelLogic.outcome(status: 0, output: "https://github.com/demo/trailhead/pull/1\n"), .labelled)
        XCTAssertEqual(PRLabelLogic.outcome(status: 1, output: "could not add label: 'ai-generated' not found"),
                       .missingLabels(["ai-generated"]))
        XCTAssertEqual(PRLabelLogic.outcome(status: 1, output: "error connecting to api.github.com\ncheck your internet connection"),
                       .failed("error connecting to api.github.com"))
        XCTAssertEqual(PRLabelLogic.outcome(status: 1, output: ""), .failed("gh exited with status 1"))
        XCTAssertEqual(PRLabelLogic.repository("https://github.com/demo/trailhead/pull/12"), "demo/trailhead")
        XCTAssertTrue(PRLabelLogic.missingMessage(["x"], url: pr(1).url).contains("\"x\" in demo/trailhead"))
    }

    // MARK: Store

    func testOldStoreWithoutLabelFieldsDecodes() throws {
        var board = Board(name: "Old", columns: Board.personalColumns())
        board.prLabels = ["a"]
        board.prLabelError = "e"
        var c = Card(boardID: board.id, columnID: board.columns[0].id, title: "Card")
        c.labelledPRs = ["u"]
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: AppStore.encoder.encode(AppData(boards: [board], cards: [c]))) as? [String: Any])
        var b = try XCTUnwrap((obj["boards"] as? [[String: Any]])?.first)
        var cd = try XCTUnwrap((obj["cards"] as? [[String: Any]])?.first)
        XCTAssertNotNil(b.removeValue(forKey: "prLabels"))
        XCTAssertNotNil(b.removeValue(forKey: "prLabelError"))
        XCTAssertNotNil(cd.removeValue(forKey: "labelledPRs"))
        obj["boards"] = [b]
        obj["cards"] = [cd]
        let old = try AppStore.decoder.decode(AppData.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.boards[0].prLabels)
        XCTAssertNil(old.boards[0].prLabelError)
        XCTAssertEqual(old.boards[0].agentPRLabels, [])
        XCTAssertNil(old.cards[0].labelledPRs)
    }

    func testStoreSettersAndLabelledOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-labels-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let b = store.addBoard(Board(name: "B", columns: Board.personalColumns()))
        let c = try XCTUnwrap(store.addCard(title: "C", boardID: b.id, columnID: b.columns[0].id))

        store.setPRLabelError("missing", for: b.id)
        store.setPRLabels(["a", "b"], for: b.id)
        XCTAssertEqual(store.board(b.id)?.prLabels, ["a", "b"])
        XCTAssertNil(store.board(b.id)?.prLabelError, "changing the labels clears the error")
        store.setPRLabels([], for: b.id)
        XCTAssertNil(store.board(b.id)?.prLabels)

        store.markPRLabelled("u1", cardID: c.id)
        store.markPRLabelled("u1", cardID: c.id)
        XCTAssertEqual(store.card(c.id)?.labelledPRs, ["u1"])
    }

    // MARK: MCP

    func testMCPCreateAndSetPRLabels() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-labels-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AppStore(fileURL: url)
        let r = ToolRouter(store: store, linear: nil, agents: nil)
        r.t3Projects = { [] }
        r.opener = { _ in true }

        let created = await r.call(name: "clawban_create_board",
                                   arguments: ["name": "L", "kind": "personal", "pr_labels": ["ai-generated", " ai-generated", ""]])
        XCTAssertFalse(created.isError, created.text)
        XCTAssertEqual((created.data as? [String: Any])?["pr_labels"] as? [String], ["ai-generated"])
        let id = try XCTUnwrap(((created.data as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:)))

        let set = await r.call(name: "clawban_set_pr_labels", arguments: ["board": "L", "labels": ["security-audit", "ai-generated"]])
        XCTAssertFalse(set.isError, set.text)
        XCTAssertEqual(store.board(id)?.prLabels, ["security-audit", "ai-generated"])
        XCTAssertEqual((set.data as? [String: Any])?["pr_labels"] as? [String], ["security-audit", "ai-generated"])
        XCTAssertTrue(MateSession.prompt(for: try XCTUnwrap(store.board(id))).contains("`security-audit`"))

        let cleared = await r.call(name: "clawban_set_pr_labels", arguments: ["board": "L", "labels": [String]()])
        XCTAssertFalse(cleared.isError, cleared.text)
        XCTAssertNil(store.board(id)?.prLabels)
        XCTAssertNil((cleared.data as? [String: Any])?["pr_labels"])

        let bad = await r.call(name: "clawban_set_pr_labels", arguments: ["board": "L"])
        XCTAssertTrue(bad.isError)
    }
}
