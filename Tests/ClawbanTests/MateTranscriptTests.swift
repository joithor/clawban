import XCTest
@testable import Clawban

/// Parsing of T3 turn-item rows (captured from `orchestration_v2_projection_turn_items`, scrubbed) into the
/// mate chat's transcript.
final class MateTranscriptTests: XCTestCase {
    private func fixtureRows() throws -> [T3TurnItemRow] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/mate_turn_items.json")
        return try JSONDecoder().decode([T3TurnItemRow].self, from: Data(contentsOf: url))
    }

    private func items() throws -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        MateTranscript.merge(try fixtureRows(), into: &items)
        return items
    }

    func testParsesEveryKindInOrdinalOrder() throws {
        let items = try items()
        XCTAssertEqual(items.count, 11)
        XCTAssertEqual(items.map(\.ordinal), items.map(\.ordinal).sorted())
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "ids are stable and unique")
    }

    func testMessagesAndReasoning() throws {
        let items = try items()
        guard case .message(true, let text, let imgs, _)? = items.first(where: {
            if case .message(true, "Move the todo items into the backlog.", _, _) = $0.kind { return true }; return false
        })?.kind else { return XCTFail("user message") }
        XCTAssertEqual(text, "Move the todo items into the backlog.")
        XCTAssertTrue(imgs.isEmpty)

        XCTAssertTrue(items.contains { if case .message(false, let t, _, _) = $0.kind { return t.hasPrefix("Moved **3 cards**") }; return false })
        XCTAssertTrue(items.contains { if case .reasoning(let t) = $0.kind { return t.contains("clawban_get_board") }; return false })
    }

    func testToolSummaries() throws {
        let tools = try items().compactMap { item -> TranscriptTool? in
            if case .tool(let t) = item.kind { return t }; return nil
        }
        let byKind = Dictionary(grouping: tools, by: \.kind)
        XCTAssertEqual(byKind[.command]?.first?.summary, "Ran `xcodebuild -project Clawban.xcodeproj -scheme Clawban build`")
        XCTAssertEqual(byKind[.command]?.first?.output, "** BUILD SUCCEEDED **")
        XCTAssertEqual(byKind[.edit]?.first?.summary, "Edited `Foo.swift`")
        XCTAssertTrue(byKind[.edit]?.first?.output?.contains("+let a = 2") == true)
        XCTAssertEqual(byKind[.mcp]?.first?.summary, "Called clawban_board_status")
        XCTAssertEqual(byKind[.mcp]?.first?.input, #"{"board":"Demo"}"#)
        XCTAssertEqual(byKind[.mcp]?.first?.output, "Demo: 3 cards, 1 agent running.")
        XCTAssertEqual(byKind[.search]?.first?.summary, "Searched `TODO`")
        XCTAssertEqual(byKind[.search]?.first?.output, "./Sources/Foo.swift\n./Sources/Bar.swift")
    }

    func testAnsweredQuestionShowsPickedOptionAndTypedAnswer() {
        let qs: [[String: Any]] = [
            ["id": "q1", "question": "Session 3 may be stuck. What should happen?",
             "options": [["label": "Wait 20 more minutes"], ["label": "Stop session 3"]]],
            ["id": "q2", "question": "Merge when?", "options": [["label": "Now"], ["label": "Later"]]],
            ["id": "q3", "question": "Which envs?", "multiSelect": true,
             "options": [["label": "dev"], ["label": "prod"]]],
        ]
        let answered = MateTranscript.requestText(type: "user_input_request", payload: [
            "questions": qs,
            "questionAnswer": ["answers": ["q1": "can maybe we retry?", "q2": "Later", "q3": ["dev", "staging too"]]],
        ])
        XCTAssertEqual(answered, """
        Session 3 may be stuck. What should happen?
        • Wait 20 more minutes
        • Stop session 3
        ✎ You wrote: can maybe we retry?

        Merge when?
        • Now
        ✓ Later

        Which envs?
        ✓ dev
        • prod
        ✎ You wrote: staging too
        """)
        XCTAssertEqual(RequestRow.doneLabel(.question, text: answered), "Asked · answered")

        let unanswered = MateTranscript.requestText(type: "user_input_request", payload: ["questions": qs])
        XCTAssertFalse(unanswered.contains("✓") || unanswered.contains("✎"))
        XCTAssertEqual(RequestRow.doneLabel(.question, text: unanswered), "Asked")
    }

    func testRequestsErrorsAndImages() throws {
        let items = try items()
        let request = items.first { if case .request = $0.kind { return true }; return false }
        XCTAssertEqual(request?.status, .waiting)
        if case .request(let text, _)? = request?.kind {
            XCTAssertTrue(text.contains("Should I move all cards"))
            XCTAssertTrue(text.contains("• Stale only"))
        }
        XCTAssertTrue(items.contains { if case .notice(let t, true) = $0.kind { return t.hasPrefix("T3 Code could not confirm") }; return false })

        let withImage = items.compactMap { item -> [TranscriptImage]? in
            if case .message(true, _, let imgs, _) = item.kind, !imgs.isEmpty { return imgs }; return nil
        }.first
        XCTAssertEqual(withImage?.count, 1)
        XCTAssertEqual(withImage?.first?.name, "screenshot.png")
        XCTAssertEqual(withImage?.first?.sentAsPath, false)
        XCTAssertTrue(withImage?.first?.url.path.hasSuffix(".t3/userdata/attachments/11111111-2222-3333-4444-555555555555-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.png") == true)

        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "completed", items: items), .waitingForInput)
    }

    func testIncrementalMergeUpdatesInPlace() throws {
        var rows = try fixtureRows()
        var items: [TranscriptItem] = []
        MateTranscript.merge(Array(rows.prefix(3)), into: &items)
        XCTAssertEqual(items.count, 3)

        // A streaming assistant message grows; merge updates the same item instead of appending.
        let streamingPayload = #"{"type":"assistant_message","text":"Hel","streaming":true}"#
        let streaming = T3TurnItemRow(turn_item_id: "stream-1", ordinal: 99_000_001, type: "assistant_message",
                                      status: "running", updated_at: "2026-12-04T19:00:00.000Z", payload_json: streamingPayload)
        XCTAssertTrue(MateTranscript.merge([streaming], into: &items))
        var grown = streaming
        grown.payload_json = #"{"type":"assistant_message","text":"Hello there","streaming":false}"#
        grown.status = "completed"
        XCTAssertTrue(MateTranscript.merge([grown], into: &items))
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items.last?.id, "stream-1")
        XCTAssertEqual(items.last?.streaming, false)
        if case .message(false, let t, _, _)? = items.last?.kind { XCTAssertEqual(t, "Hello there") } else { XCTFail() }

        // Re-merging unchanged rows reports no change.
        XCTAssertFalse(MateTranscript.merge([grown] + Array(rows.prefix(3)), into: &items))

        // Older rows arriving late are inserted by ordinal.
        rows = Array(rows.dropFirst(3))
        MateTranscript.merge(rows, into: &items)
        XCTAssertEqual(items.map(\.ordinal), items.map(\.ordinal).sorted())
    }

    func testCheckpointsAreSkipped() {
        let row = T3TurnItemRow(turn_item_id: "c", ordinal: 1, type: "checkpoint", status: "completed",
                                updated_at: "x", payload_json: #"{"type":"checkpoint"}"#)
        XCTAssertNil(MateTranscript.item(from: row))
    }

    func testImagesSentAsFilePathsRoundTrip() {
        let url = MateTranscript.attachmentsDir.appendingPathComponent("image-1.png")
        let text = MateAttachments.messageText("  What's wrong here? ", images: [ComposerImage(url: url)])
        XCTAssertTrue(text.hasPrefix("What's wrong here?\n\n[Attached image, sent as a file path."))
        let (body, images) = MateTranscript.extractPathImages(text)
        XCTAssertEqual(body, "What's wrong here?")
        XCTAssertEqual(images.map(\.url), [url])
        XCTAssertEqual(images.first?.sentAsPath, true)

        let onlyImage = MateAttachments.messageText("", images: [ComposerImage(url: url)])
        XCTAssertEqual(MateTranscript.extractPathImages(onlyImage).text, "Please look at the attached image.")
        XCTAssertEqual(MateAttachments.messageText("  ", images: []), "")
    }

    func testRunState() {
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: nil, items: []), .idle)
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "running", items: []), .running)
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "preparing", items: []), .running)
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "completed", items: []), .done)
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "interrupted", items: []), .interrupted)
        let err = TranscriptItem(id: "e", ordinal: 1, status: .failed, streaming: false, updatedAt: "",
                                 kind: .notice(text: "boom", isError: true))
        XCTAssertEqual(MateTranscript.runState(latestRunStatus: "failed", items: [err]), .failed("boom"))
    }
}
