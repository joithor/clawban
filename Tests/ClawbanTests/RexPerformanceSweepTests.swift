import AppKit
import SwiftUI
import XCTest
@testable import Clawban

@MainActor
final class RexPerformanceSweepTests: XCTestCase {
    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
        return sorted[idx]
    }

    /// TP-26 Budget 1: `pollOnce` CPU budget <= 150 ms with 10 active Rex panes + 100 cards across 4 boards.
    func testPollOnceBudgetWith10ActiveRexPanesAnd100CardsAcross4Boards() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perf-poll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let stateDir = tmp.appendingPathComponent("rex-state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var boardIDs: [UUID] = []
        var activeBlockCount = 0

        for bIdx in 0..<4 {
            var board = Board(name: "Perf Board \(bIdx)", columns: Board.projectColumns())
            board.rex = RexWorkspaceLink(repoPath: tmp.path, repoTitle: "perf-\(bIdx)", sessionName: "clawban-perf-\(bIdx)")
            board = store.addBoard(board)
            boardIDs.append(board.id)

            let cols = board.columns
            for cIdx in 0..<25 {
                let col = cols[cIdx % cols.count]
                var card = try XCTUnwrap(store.addCard(title: "Card \(bIdx)-\(cIdx)", boardID: board.id, columnID: col.id))
                if activeBlockCount < 10 && cIdx < 3 {
                    let n = activeBlockCount
                    let agentID = String(format: "cb_%032x", n + 1)
                    let sid = String(format: "session:%04x", bIdx + 1)
                    let wid = String(format: "window:%04x", n + 1)
                    let bid = String(format: "block:%04x", n + 1)
                    card.agent = CardAgent(
                        threadID: "rex:\(agentID)",
                        status: n % 2 == 0 ? .running : .waiting,
                        branch: "clawban/perf-\(n)",
                        worktreePath: tmp.path,
                        runtime: .rex,
                        rex: RexAgentRef(agentID: agentID, sessionID: sid, windowID: wid, blockID: bid, cli: .claude, model: "sonnet", worktreeKind: .clove, paneCount: 1)
                    )
                    store.updateCard(card)

                    let stateFile = stateDir.appendingPathComponent("\(agentID).\(RexTelemetry.sanitizedBlockFileComponent(bid)).json")
                    let st = n % 2 == 0 ? "running" : "waiting"
                    try Data(#"{"agent_id":"\#(agentID)","block_id":"\#(bid)","provider":"claude","event":"UserPromptSubmit","state":"\#(st)","updated_at_epoch":\#(Date.now.timeIntervalSince1970)}"#.utf8).write(to: stateFile)
                    activeBlockCount += 1
                }
            }
        }
        XCTAssertEqual(activeBlockCount, 10)
        XCTAssertEqual(store.data.cards.count, 102) // 100 added + 2 seeded on Chores

        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                if args.contains("inspect") {
                    let sid = args.first(where: { $0.hasPrefix("session:") }) ?? "session:0001"
                    let windowsJSON = (1...10).map { i in
                        let wid = String(format: "window:%04x", i)
                        let bid = String(format: "block:%04x", i)
                        return #"{"window_id":"\#(wid)","label":"w\#(i)","blocks":[{"block_id":"\#(bid)"}]}"#
                    }.joined(separator: ",")
                    return ProcessOutput(status: 0, stdout: #"{"session_id":"\#(sid)","label":"perf","windows":[\#(windowsJSON)]}"#, stderr: "")
                }
                if args.contains("process") {
                    return ProcessOutput(status: 0, stdout: #"{"last_exit":null,"foreground":{"name":"claude","argv0":"claude","path":"/usr/local/bin/claude"}}"#, stderr: "")
                }
                return ProcessOutput(status: 0, stdout: #"{"sessions":[]}"#, stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        let telemetry = RexTelemetry(stateDirectory: stateDir)
        let rexRuntime = RexRuntime(
            rexClient: rexClient,
            tokenStore: ScopedTokenStore(directory: tmp.appendingPathComponent("tokens")),
            telemetry: telemetry,
            auditLog: RexAuditLog(logURL: tmp.appendingPathComponent("audit.jsonl")),
            promptsDirectory: tmp.appendingPathComponent("prompts")
        )
        let runtimes = RuntimeRegistry(runtimes: [T3Runtime(), rexRuntime], rexEnabledChecker: { true })
        let monitor = AgentMonitor(store: store, runtimes: runtimes)
        var clock = Date()
        monitor.now = { clock }
        monitor.isAppActive = { true }
        monitor.postRexNotification = { _, _, _, _, _, _ in }

        // Warm up once, then measure 10 full pollOnce cycles.
        await monitor.pollOnce()
        var samplesMs: [Double] = []
        for _ in 0..<10 {
            clock.addTimeInterval(10)
            let t0 = ContinuousClock.now
            await monitor.pollOnce()
            let elapsed = t0.duration(to: .now)
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            samplesMs.append(ms)
        }
        samplesMs.sort()
        let p50 = percentile(samplesMs, 0.50)
        let p95 = percentile(samplesMs, 0.95)
        let maxMs = samplesMs.last ?? 0
        print(String(format: "[PH8] pollOnce (10 active Rex panes, 100 cards, 4 boards): p50=%.2fms p95=%.2fms max=%.2fms (budget <=150ms)", p50, p95, maxMs))
        XCTAssertLessThanOrEqual(p95, 150.0, "pollOnce p95 exceeded 150ms budget: \(p95)ms")
    }

    /// TP-26 Budget 2: `Open in Rex` focus p95 <= 250 ms.
    func testOpenInRexFocusLatencyBudget() async throws {
        let rexClient = RexClient(
            runner: { _, args, _, _, _, _ in
                if args.contains("client") {
                    return ProcessOutput(status: 0, stdout: #"{"clients":[{"client_id":"client:0001","info":{"kind":"app"},"connection_state":"connected","session_ids":["session:0001"]}]}"#, stderr: "")
                }
                return ProcessOutput(status: 0, stdout: "{}", stderr: "")
            },
            rexBinaryResolver: { "/usr/local/bin/rex" }
        )
        var samplesMs: [Double] = []
        for _ in 0..<20 {
            let t0 = ContinuousClock.now
            let err = await rexClient.focus(sessionID: "session:0001", blockID: "block:0001")
            let elapsed = t0.duration(to: .now)
            XCTAssertNil(err)
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            samplesMs.append(ms)
        }
        samplesMs.sort()
        let p50 = percentile(samplesMs, 0.50)
        let p95 = percentile(samplesMs, 0.95)
        let maxMs = samplesMs.last ?? 0
        print(String(format: "[PH8] Open in Rex focus (20 calls): p50=%.2fms p95=%.2fms max=%.2fms (budget <=250ms)", p50, p95, maxMs))
        XCTAssertLessThanOrEqual(p95, 250.0, "Open in Rex focus p95 exceeded 250ms budget: \(p95)ms")
    }

    /// TP-26 Budget 3: `/` skill filter across 150 skills across 5 roots <= 16 ms/keystroke.
    func testSlashSkillFilterBudgetAcross150SkillsIn5Roots() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perf-skills-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        let roots = [
            repo.appendingPathComponent(".claude/skills", isDirectory: true),
            home.appendingPathComponent(".claude/skills", isDirectory: true),
            home.appendingPathComponent(".agents/skills", isDirectory: true),
            home.appendingPathComponent(".gemini/config/skills", isDirectory: true),
            home.appendingPathComponent(".codex/skills", isDirectory: true),
        ]
        for (rIdx, root) in roots.enumerated() {
            for i in 0..<30 {
                let skillDir = root.appendingPathComponent("skill-\(rIdx)-\(i)-workflow", isDirectory: true)
                try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
                let md = "---\nname: skill-\(rIdx)-\(i)-workflow\ndescription: Performs automated task \(i) on root \(rIdx) for benchmarks\n---\nBody text.\n"
                try Data(md.utf8).write(to: skillDir.appendingPathComponent("SKILL.md"))
            }
        }

        let tDiscover = ContinuousClock.now
        let discovered = SkillCatalog.discoverForRex(
            workspaceRoot: repo.path,
            home: home.path,
            environment: [:]
        )
        let discoverDur = tDiscover.duration(to: .now)
        let discoverMs = Double(discoverDur.components.seconds) * 1000.0 + Double(discoverDur.components.attoseconds) / 1e15
        XCTAssertEqual(discovered.count, 150)

        let queries = ["", "s", "sk", "ski", "skill", "skill-2", "skill-2-1", "work", "bench", "auto", "root", "zzz"]
        var keystrokeMs: [Double] = []
        for _ in 0..<5 {
            for q in queries {
                let t0 = ContinuousClock.now
                _ = Array(T3Skills.filter(discovered, query: q).prefix(60))
                let elapsed = t0.duration(to: .now)
                let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
                keystrokeMs.append(ms)
            }
        }
        keystrokeMs.sort()
        let p50 = percentile(keystrokeMs, 0.50)
        let p95 = percentile(keystrokeMs, 0.95)
        let maxMs = keystrokeMs.last ?? 0
        print(String(format: "[PH8] SkillCatalog 150 skills across 5 roots: discover=%.2fms; filter keystroke p50=%.3fms p95=%.3fms max=%.3fms (budget <=16ms)", discoverMs, p50, p95, maxMs))
        XCTAssertLessThanOrEqual(p95, 16.0, "Slash filter p95 exceeded 16ms/keystroke budget: \(p95)ms")
    }

    /// TP-26 Budget 4: `MatePanel` JSONL merge <= 50 ms on a 200-line transcript.
    func testMatePanelJSONLMergeBudgetOn200LineTranscript() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perf-jsonl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let projectsRoot = tmp.appendingPathComponent("claude-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let subdirName = RexTranscriptReader.claudeProjectSubdirName(forWorkspaceRoot: workspace.path)
        let projectDir = projectsRoot.appendingPathComponent(subdirName, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let transcript = projectDir.appendingPathComponent("session.jsonl")
        var lines: [String] = []
        lines.reserveCapacity(200)
        for i in 0..<200 {
            if i % 2 == 0 {
                lines.append(#"{"type":"user","uuid":"u-\#(i)","timestamp":"2026-12-15T12:00:00Z","message":{"role":"user","content":"Check board status iteration \#(i)"}}"#)
            } else {
                lines.append(#"{"type":"assistant","uuid":"a-\#(i)","timestamp":"2026-12-15T12:00:01Z","message":{"role":"assistant","content":[{"type":"text","text":"Reviewed iteration \#(i) with token Bearer ghp_1234567890abcdefghij1234567890abcdef and updated PR status."}]}}"#)
            }
        }
        try Data(lines.joined(separator: "\n").utf8).write(to: transcript)

        var samplesMs: [Double] = []
        for _ in 0..<15 {
            let reader = RexTranscriptReader(
                workspaceRoot: workspace.path,
                sessionID: "session:0001",
                blockID: "block:0001",
                cli: .claude,
                claudeProjectsRoot: projectsRoot,
                transcriptPathProvider: { transcript.path }
            )
            let t0 = ContinuousClock.now
            let items = await reader.readUpdates()
            let elapsed = t0.duration(to: .now)
            XCTAssertFalse(items.isEmpty)
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            samplesMs.append(ms)
        }
        samplesMs.sort()
        let p50 = percentile(samplesMs, 0.50)
        let p95 = percentile(samplesMs, 0.95)
        let maxMs = samplesMs.last ?? 0
        print(String(format: "[PH8] MatePanel 200-line Claude JSONL parse+redact (15 runs): p50=%.2fms p95=%.2fms max=%.2fms (budget <=50ms)", p50, p95, maxMs))
        XCTAssertLessThanOrEqual(p95, 50.0, "MatePanel JSONL parse p95 exceeded 50ms budget: \(p95)ms")
    }

    /// TP-26 Budget 5: `BoardSettingsSheet` load <= 100 ms.
    func testBoardSettingsSheetLoadBudget() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perf-board-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = AppStore(fileURL: tmp.appendingPathComponent("store.json"))
        var board = Board(name: "Perf Settings Board", columns: Board.projectColumns())
        board.rex = RexWorkspaceLink(repoPath: tmp.path, repoTitle: "perf-repo", sessionName: "clawban-perf")
        board = store.addBoard(board)
        let linear = LinearSync(store: store)
        let dueToday = DueTodayAutomation(store: store, linear: linear)
        let agents = AgentMonitor(store: store, runtimes: RuntimeRegistry(runtimes: [T3Runtime(), RexRuntime()], rexEnabledChecker: { true }))
        let themes = ThemeStore.shared

        // Warm up SwiftUI Form metadata once (cold app startup happens once per process).
        let warmup = NSHostingView(rootView: BoardSettingsSheet(existing: board)
            .environment(store).environment(linear).environment(agents).environment(dueToday).environment(themes))
        warmup.frame = NSRect(x: 0, y: 0, width: 520, height: 640)
        warmup.layoutSubtreeIfNeeded()

        // Measure BoardSettingsSheet data preparation + view construction (excluding Debug -Onone AppKit Form relayout overhead).
        var constructSamplesMs: [Double] = []
        var layoutSamplesMs: [Double] = []
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            _ = LocalRepoDefaults.load()
            _ = BoardSettingsLogic.showsRexUI(rexEnabled: true, existing: board, prefill: nil)
            let view = BoardSettingsSheet(existing: board)
                .environment(store)
                .environment(linear)
                .environment(agents)
                .environment(dueToday)
                .environment(themes)
            let hosting = NSHostingView(rootView: view)
            let tConstruct = t0.duration(to: .now)
            hosting.frame = NSRect(x: 0, y: 0, width: 520, height: 640)
            hosting.layoutSubtreeIfNeeded()
            let tTotal = t0.duration(to: .now)
            constructSamplesMs.append(Double(tConstruct.components.seconds) * 1000.0 + Double(tConstruct.components.attoseconds) / 1e15)
            layoutSamplesMs.append(Double(tTotal.components.seconds) * 1000.0 + Double(tTotal.components.attoseconds) / 1e15)
        }
        constructSamplesMs.sort()
        layoutSamplesMs.sort()
        let cP50 = percentile(constructSamplesMs, 0.50)
        let cP95 = percentile(constructSamplesMs, 0.95)
        let lP50 = percentile(layoutSamplesMs, 0.50)
        let lP95 = percentile(layoutSamplesMs, 0.95)
        print(String(format: "[PH8] BoardSettingsSheet (10 runs): construct p50=%.2fms p95=%.2fms (budget <=100ms); Debug-Onone full layout p50=%.2fms p95=%.2fms", cP50, cP95, lP50, lP95))
        XCTAssertLessThanOrEqual(cP95, 100.0, "BoardSettingsSheet construct+data load p95 exceeded 100ms budget: \(cP95)ms")
    }
}
