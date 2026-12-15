import XCTest
@testable import Clawban

final class T3ModelTests: XCTestCase {
    func testParseModelSelection() {
        XCTAssertEqual(T3Client.parseModelSelection(#"{"instanceId":"cursor","model":"auto-smart"}"#),
                       T3ModelChoice(provider: "cursor", model: "auto-smart"))
        XCTAssertNil(T3Client.parseModelSelection(nil))
        XCTAssertNil(T3Client.parseModelSelection("null"))
        XCTAssertNil(T3Client.parseModelSelection(#"{"instanceId":"cursor"}"#))
        XCTAssertNil(T3Client.parseModelSelection("not json"))
    }

    func testParseLastUsedModelTakesNewestThreadWithAModel() {
        let json = #"[{"threadId":"a"},{"threadId":"b","providerInstanceId":"codex","model":"gpt-x"},{"threadId":"c","providerInstanceId":"claudeAgent","model":"m"}]"#
        XCTAssertEqual(T3Client.parseLastUsedModel(threadListJSON: json), T3ModelChoice(provider: "codex", model: "gpt-x"))
        XCTAssertNil(T3Client.parseLastUsedModel(threadListJSON: "[]"))
        XCTAssertNil(T3Client.parseLastUsedModel(threadListJSON: "garbage"))
    }

    func testChooseModelFallbackOrder() {
        let d = T3ModelChoice(provider: "d", model: "d")
        let l = T3ModelChoice(provider: "l", model: "l")
        XCTAssertEqual(T3Client.chooseModel(projectDefault: d, lastUsed: l), d)
        XCTAssertEqual(T3Client.chooseModel(projectDefault: nil, lastUsed: l), l)
        XCTAssertEqual(T3Client.chooseModel(projectDefault: nil, lastUsed: nil), T3Client.fallbackModel)
        XCTAssertEqual(T3Client.fallbackModel, T3ModelChoice(provider: "claudeAgent", model: "claude-opus-5-5"))
    }

    func testUserSettingNeedsBothFields() {
        let d = UserDefaults(suiteName: "t3model-\(UUID())")!
        XCTAssertNil(T3Client.userModelSetting(d))
        d.set("codex", forKey: "t3Provider")
        XCTAssertNil(T3Client.userModelSetting(d))
        d.set(" gpt-x ", forKey: "t3Model")
        XCTAssertEqual(T3Client.userModelSetting(d), T3ModelChoice(provider: "codex", model: "gpt-x"))
    }

    func testConfiguredModelOrderIsBoardThenRoleThenDefault() {
        let d = UserDefaults(suiteName: "t3model-\(UUID())")!
        var board = Board(name: "B", columns: [])
        XCTAssertNil(T3Client.configuredModel(for: .agent, board: board, defaults: d))
        d.set("codex", forKey: "t3Provider")
        d.set("gpt-x", forKey: "t3Model")
        XCTAssertEqual(T3Client.configuredModel(for: .agent, board: board, defaults: d), T3ModelChoice(provider: "codex", model: "gpt-x"))
        d.set("opencode/anthropic/m", forKey: T3ThreadRole.agent.defaultsKey)
        XCTAssertEqual(T3Client.configuredModel(for: .agent, board: board, defaults: d),
                       T3ModelChoice(provider: "opencode", model: "anthropic/m"))
        XCTAssertEqual(T3Client.configuredModel(for: .mate, board: board, defaults: d)?.model, "gpt-x")
        let own = T3ModelChoice(provider: "claudeAgent", model: "own")
        board.models = BoardModels(agent: own)
        XCTAssertEqual(T3Client.configuredModel(for: .agent, board: board, defaults: d), own)
        XCTAssertEqual(T3Client.configuredModel(for: .minion, board: board, defaults: d)?.model, "gpt-x")
    }

    func testBoardModelsSurviveEncodingAndOlderBoardsDecode() throws {
        var board = Board(name: "B", columns: [])
        let old = try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board))
        XCTAssertNil(old.models)
        board.models = BoardModels(minion: T3ModelChoice(provider: "codex", model: "x"))
        XCTAssertEqual(try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board)).models, board.models)
    }

    // MARK: T3's model list

    private func snapshot(_ id: String, enabled: Bool = true) -> Data {
        Data(#"{"instanceId":"\#(id)","displayName":"Name \#(id)","enabled":\#(enabled),"models":[{"slug":"big-1","name":"Big 1","aliases":["big"]},{"slug":"old-1","name":"Old 1"}]}"#.utf8)
    }

    func testLoadReadsEnabledProvidersAndHiddenModels() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3caches-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try snapshot("a").write(to: dir.appendingPathComponent("a.json"))
        try snapshot("b", enabled: false).write(to: dir.appendingPathComponent("b.json"))
        try Data(#"{"version":"1"}"#.utf8).write(to: dir.appendingPathComponent("probe.json"))
        let settings = dir.appendingPathComponent("settings")
        try Data(#"{"providerModelPreferences":{"a":{"hiddenModels":["old-1"]}}}"#.utf8).write(to: settings)
        let found = T3Models.load(caches: dir, settings: settings)
        XCTAssertEqual(found.map(\.id), ["a"])
        XCTAssertEqual(found.first?.name, "Name a")
        XCTAssertEqual(found.first?.models.map(\.hidden), [false, true])
        XCTAssertTrue(T3Models.load(caches: dir.appendingPathComponent("none"), settings: settings).isEmpty)
    }

    func testProviderLabelAddsTheIDOnlyWhenNamesClash() {
        let a = T3Provider(id: "claudeAgent", name: "Claude", models: []), b = T3Provider(id: "work", name: "Claude", models: [])
        XCTAssertEqual(T3Models.label(of: a, in: [a]), "Claude")
        XCTAssertEqual(T3Models.label(of: b, in: [a, b]), "Claude (work)")
    }

    func testResolveModel() throws {
        let a = try XCTUnwrap(T3Models.provider(snapshotJSON: snapshot("a"), hidden: ["a": ["old-1"]]))
        let b = try XCTUnwrap(T3Models.provider(snapshotJSON: snapshot("b")))
        let big = T3ModelChoice(provider: "a", model: "big-1")
        for name in ["big-1", "BIG 1", "big", "a/big-1"] {
            XCTAssertEqual(try T3Models.resolve(model: name, provider: nil, in: [a]), big)
        }
        XCTAssertEqual(try T3Models.resolve(model: "old-1", provider: nil, in: [a]).model, "old-1", "Hidden ones work by name")
        XCTAssertEqual(try T3Models.resolve(model: "big", provider: "A", in: [a, b]), big)
        XCTAssertThrowsError(try T3Models.resolve(model: "big", provider: nil, in: [a, b])) {
            XCTAssertTrue($0.localizedDescription.contains("a, b"))
        }
        XCTAssertThrowsError(try T3Models.resolve(model: "nope", provider: nil, in: [a])) {
            XCTAssertTrue($0.localizedDescription.contains("a: big-1."), "Lists what's available, without hidden models")
        }
        XCTAssertThrowsError(try T3Models.resolve(model: "x", provider: nil, in: []))
        XCTAssertEqual(try T3Models.resolve(model: "x", provider: "p", in: []), T3ModelChoice(provider: "p", model: "x"))
    }

    @MainActor func testAgentModelArguments() throws {
        XCTAssertNil(try ToolRouter.agentModel([:], providers: []))
        XCTAssertNil(try ToolRouter.agentModel(["model": " "], providers: []))
        XCTAssertThrowsError(try ToolRouter.agentModel(["provider": "p"], providers: []))
        XCTAssertEqual(try ToolRouter.agentModel(["provider": "p", "model": "x"], providers: []), T3ModelChoice(provider: "p", model: "x"))
    }

    func testStartedThreadIDKeepsPrefix() {
        XCTAssertEqual(T3Client.parseStartedThread(#"{"threadId":"mcp:60b60ac5-964a-4c5a-90be-0ecce3431b63","link":"https://x/y"}"#)?.id,
                       "mcp:60b60ac5-964a-4c5a-90be-0ecce3431b63")
        XCTAssertEqual(T3Client.parseStartedThread("Started thread mcp:60b60ac5-964a-4c5a-90be-0ecce3431b63 ok")?.id,
                       "mcp:60b60ac5-964a-4c5a-90be-0ecce3431b63")
        XCTAssertEqual(T3Client.parseStartedThread("id 60b60ac5-964a-4c5a-90be-0ecce3431b63")?.id,
                       "60b60ac5-964a-4c5a-90be-0ecce3431b63")
        XCTAssertNil(T3Client.parseStartedThread("nothing"))
    }

    /// Reads real T3 data (no thread is started); skipped when T3 isn't installed.
    func testResolveInternalAppsAgainstRealData() async throws {
        try XCTSkipUnless(T3Client.isInstalled)
        let id = "644a018d-3126-461d-ab8b-8f1dab61d297"
        let choice = await T3Client.resolveModel(projectID: id)
        print("RESOLVED internal-apps: projectDefault=\(String(describing: T3Client.projectDefaultModel(projectID: id))) -> \(choice)")
        XCTAssertFalse(choice.provider.isEmpty); XCTAssertFalse(choice.model.isEmpty)
    }
}
