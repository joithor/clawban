import AppKit
import SwiftUI

/// Staged boards for `-demo` runs: every card state the board can show.
@MainActor
enum DemoData {
    static func load(into store: AppStore) {
        var project = Board(name: "Trailhead", symbol: "leaf", columns: Board.projectColumns())
        project.t3 = T3Link(projectID: "demo", projectTitle: "trailhead", workspaceRoot: "~/code/trailhead", baseBranch: "main")
        let col = Dictionary(uniqueKeysWithValues: project.columns.map { ($0.role, $0.id) })

        func card(_ title: String, _ role: ColumnRole, id: Int, priority: Priority = .none, labels: [String] = [],
                  notes: String = "", due: Int? = nil, agent: CardAgent? = nil) -> Card {
            Card(boardID: project.id, columnID: col[role]!, title: title, notes: notes, priority: priority,
                 dueDate: due.map { Calendar.current.date(byAdding: .day, value: $0, to: .now)! }, labels: labels,
                 sortOrder: Double(id),
                 linear: CardLinear(issueID: "demo-\(id)", identifier: "TRL-\(id)", url: "https://linear.app/demo/issue/TRL-\(id)"),
                 agent: agent)
        }
        func agent(_ status: AgentStatus, ago: TimeInterval, pending: Int = 0, prs: [PullRequestRef] = []) -> CardAgent {
            CardAgent(threadID: UUID().uuidString, link: nil, status: status, pendingRequestCount: pending,
                      branch: "clawban/trl", pullRequests: prs, startedAt: .now.addingTimeInterval(-ago),
                      updatedAt: .now.addingTimeInterval(-ago / 3))
        }
        let pr = { (n: Int, s: String) in PullRequestRef(number: n, url: "https://github.com/demo/trailhead/pull/\(n)", state: s) }

        var chores = Board(name: "Chores", symbol: "house", columns: Board.personalColumns())
        let cc = chores.columns.map(\.id)
        chores.sortOrder = 0
        project.sortOrder = 1

        store.syncMutate { data in
            data.boards = [chores, project]
            data.cards = [
                card("Share a trip by read-only link", .backlog, id: 11, priority: .medium, labels: ["feature"]),
                card("Offline mode for saved trails", .backlog, id: 12, priority: .low, labels: ["feature", "large"]),
                card("Write the setup guide", .backlog, id: 13, labels: ["docs"]),
                card("Trip planner: dates, group and route", .todo, id: 9, priority: .high, labels: ["feature"],
                     notes: "Let people plan a trip with dates, a group and a route.", due: 3),
                card("Packing checklist per trip", .todo, id: 10, priority: .medium, labels: ["feature"]),
                card("Weather forecast for the trip dates", .inProgress, id: 7, priority: .medium, labels: ["feature"],
                     agent: agent(.running, ago: 74)),
                card("Ask before deleting a trip", .inProgress, id: 14, labels: ["feature", "small"],
                     agent: { () -> CardAgent in
                         // `DemoRequests` stages an approval, a question and a secret on it.
                         var a = agent(.waiting, ago: 300, pending: 1, prs: [pr(37, "open"), pr(38, "open")])
                         a.waitingRequest = "MAPBOX_TOKEN (read-only)"
                         a.waitingKind = .secret
                         return a
                     }()),
                card("Trail page with an elevation chart", .review, id: 4, priority: .medium, labels: ["feature"],
                     agent: agent(.completed, ago: 900, prs: [pr(31, "open")])),
                card("Trail search with filters and saved queries", .review, id: 15, priority: .high, labels: ["feature", "large"],
                     agent: agent(.completed, ago: 2400, prs: [pr(36, "open"), pr(35, "open"), pr(34, "open"), pr(32, "merged")])),
                card("Save trails to a wishlist", .review, id: 8, labels: ["feature"], due: -1,
                     agent: agent(.failed, ago: 1200)),
                card("Fix map tiles flickering on zoom", .done, id: 6, priority: .urgent, labels: ["bug"],
                     agent: agent(.completed, ago: 3600, prs: [pr(27, "merged")])),
                card("Sign in with email links", .done, id: 5, labels: ["feature"],
                     agent: agent(.completed, ago: 5400, prs: [pr(25, "merged")])),
                Card(boardID: chores.id, columnID: cc[0], title: "Take out recycling", sortOrder: 0),
                Card(boardID: chores.id, columnID: cc[0], title: "Renew car registration", priority: .high,
                     dueDate: Calendar.current.date(byAdding: .day, value: 2, to: .now), sortOrder: 1),
                Card(boardID: chores.id, columnID: cc[1], title: "Fix the leaky kitchen tap", notes: "Washer size?", sortOrder: 0),
                Card(boardID: chores.id, columnID: cc[2], title: "Book dentist", sortOrder: 0),
            ]
        }
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-demo-missions-linear") {
            // A Linear board with a project, so the mission header shows Sync to Linear. Demo runs never reach Linear.
            store.syncMutate { data in
                guard let i = data.boards.firstIndex(where: { $0.id == project.id }) else { return }
                data.boards[i].linear = LinearLink(teamID: "demo-team", teamKey: "TRL", teamName: "Trailhead",
                                                   projectID: "demo-project", projectName: "Trailhead v2")
            }
        }
        if args.contains("-demo-missions") || args.contains("-demo-missions-linear") {
            addMissions(to: store, boardID: project.id)
        }
        store.selectedBoardID = project.id
        if ClawbanApp.isDemoBig { addBigBoards(to: store) }
    }

    /// Standalone `-demo-rex` fixture showcasing every Rex card state (running, waiting, multi-pane, missing,
    /// failed, PR open, PR merged), plus a Rex mate, minion, and inbox item — without touching live Rex/store.
    static func loadRex(into store: AppStore) {
        var rexBoard = Board(name: "Rex Workspace", symbol: "terminal", columns: Board.projectColumns())
        rexBoard.rex = RexWorkspaceLink(
            repoPath: "~/code/demo-rex-repo",
            repoTitle: "demo-rex-repo",
            baseBranch: "main",
            autoMoveCards: true,
            moveToReviewOnFinish: nil,
            projectFolder: nil,
            useClove: true,
            approveCloveSteps: nil,
            autoRemoveCleanWorktree: nil,
            sessionName: "clawban-rex-workspace",
            models: BoardRexModels(
                mate: RexCLIChoice(cli: .claude, model: "claude-opus-4-6"),
                minion: RexCLIChoice(cli: .codex, model: "gpt-5.4"),
                agent: RexCLIChoice(cli: .claude, model: "claude-sonnet-4-5")
            )
        )
        rexBoard.mate = MateLink(
            threadID: "rex:block:1000",
            link: nil,
            startedAt: .now.addingTimeInterval(-3600),
            runtime: .rex,
            rex: RexAgentRef(
                agentID: "cb_10000000000000000000000000000001",
                sessionID: "session:de00",
                windowID: "window:1000",
                blockID: "block:1000",
                cli: .claude,
                model: "claude-opus-4-6",
                worktreeKind: .none
            )
        )
        rexBoard.minion = MateLink(
            threadID: "rex:block:1001",
            link: nil,
            startedAt: .now.addingTimeInterval(-3500),
            runtime: .rex,
            rex: RexAgentRef(
                agentID: "cb_10000000000000000000000000000002",
                sessionID: "session:de00",
                windowID: "window:1001",
                blockID: "block:1001",
                cli: .codex,
                model: "gpt-5.4",
                worktreeKind: .none
            )
        )
        rexBoard.inbox = [
            InboxItem(
                id: "rex-demo-1",
                kind: .decision,
                summary: "Run Clove setup hooks for demo-rex-repo?",
                detail: "New Clove clones are currently running with `--no-setup`. Approve repo hooks in Board Settings if you trust `clove.toml`.",
                options: [InboxItem.Option(label: "Keep --no-setup"), InboxItem.Option(label: "Approve repo hooks")],
                pick: 0
            )
        ]

        let col = Dictionary(uniqueKeysWithValues: rexBoard.columns.map { ($0.role, $0.id) })
        func rexAgent(
            blockHex: String,
            cli: RexCLIProvider,
            model: String?,
            status: AgentStatus,
            ago: TimeInterval,
            pending: Int = 0,
            waitingRequest: String? = nil,
            failure: String? = nil,
            settled: Bool? = nil,
            paneCount: Int = 1,
            worktreeKind: WorktreeKind = .clove,
            prs: [PullRequestRef] = []
        ) -> CardAgent {
            CardAgent(
                threadID: "rex:block:\(blockHex)",
                link: nil,
                status: status,
                pendingRequestCount: pending,
                waitingRequest: waitingRequest,
                branch: "clawban/rex-\(blockHex)",
                worktreePath: "~/code/demo-rex-repo.clove/rex-\(blockHex)",
                pullRequests: prs,
                startedAt: .now.addingTimeInterval(-ago),
                updatedAt: .now.addingTimeInterval(-min(ago / 3, 45)),
                settled: settled,
                failure: failure,
                runtime: .rex,
                rex: RexAgentRef(
                    agentID: "cb_\(String(repeating: "a", count: 32 - blockHex.count))\(blockHex)",
                    sessionID: "session:de00",
                    windowID: "window:\(blockHex)",
                    blockID: "block:\(blockHex)",
                    cli: cli,
                    model: model,
                    worktreeKind: worktreeKind,
                    paneCount: paneCount
                )
            )
        }
        let pr = { (n: Int, s: String) in PullRequestRef(number: n, url: "https://github.com/demo/rex-repo/pull/\(n)", state: s) }

        func rexCard(_ title: String, _ role: ColumnRole, sort: Double, priority: Priority = .none,
                     labels: [String] = [], notes: String = "", agent: CardAgent? = nil) -> Card {
            Card(boardID: rexBoard.id, columnID: col[role]!, title: title, notes: notes,
                 priority: priority, labels: labels, sortOrder: sort, agent: agent)
        }

        var chores = Board(name: "Chores", symbol: "house", columns: Board.personalColumns())
        chores.sortOrder = 0
        rexBoard.sortOrder = 1

        store.syncMutate { data in
            data.boards = [chores, rexBoard]
            data.cards = [
                rexCard("Document Codex /hooks trust flow", .todo, sort: 1, priority: .medium, labels: ["docs"]),
                rexCard("Implement Rex OAuth token refresh", .inProgress, sort: 2, priority: .high, labels: ["rex"],
                        notes: "Keep refresh tokens in 0600 files.",
                        agent: rexAgent(blockHex: "2001", cli: .claude, model: "claude-sonnet-4-5", status: .running, ago: 180)),
                rexCard("Approve database migration script", .inProgress, sort: 3, priority: .urgent, labels: ["codex"],
                        agent: rexAgent(blockHex: "2002", cli: .codex, model: "gpt-5.4", status: .waiting, ago: 420,
                                        pending: 1, waitingRequest: "Approve SQL migration in Rex")),
                rexCard("Investigate flaky worktree benchmark (2 panes)", .inProgress, sort: 4, priority: .medium, labels: ["agy"],
                        agent: rexAgent(blockHex: "2003", cli: .agy, model: "gemini-3.1-pro", status: .running, ago: 600, paneCount: 2)),
                rexCard("Add GraphQL PR batching", .review, sort: 5, priority: .high, labels: ["feature"],
                        agent: rexAgent(blockHex: "2004", cli: .claude, model: "claude-sonnet-4-5", status: .completed, ago: 1200,
                                        prs: [pr(101, "open")])),
                rexCard("Fix stale pane recovery UI", .review, sort: 6, priority: .medium, labels: ["bug"],
                        agent: rexAgent(blockHex: "2005", cli: .codex, model: "gpt-5.4", status: .missing, ago: 1500)),
                rexCard("Lint multi-CLI hook schemas", .review, sort: 7, labels: ["ci"],
                        agent: rexAgent(blockHex: "2006", cli: .claude, model: nil, status: .failed, ago: 1800,
                                        failure: "CLI exited with status 1: hook schema validation failed")),
                rexCard("Ship Clove copy-on-write worktree manager", .done, sort: 8, priority: .high, labels: ["clove"],
                        agent: rexAgent(blockHex: "2007", cli: .claude, model: "claude-sonnet-4-5", status: .completed, ago: 5400,
                                        settled: true, prs: [pr(99, "merged")])),
            ]
        }
        store.selectedBoardID = rexBoard.id
    }

    /// `-demo-missions`: Trailhead gets a mate and three missions (one in planning with a decision waiting, one proposed,
    /// one waiting for approval). `-demo-approve` opens the panel on the one waiting for approval; `-demo-build` adds a
    /// fourth mission in Build (S1 merged with proof taken from its PR, S2 with its PR open and no proof, S3 not started) and opens on it;
    /// `-demo-checks` adds one in Checks (every stage merged, the performance sweep passed, the bug sweep failed) and opens on it.
    /// `-demo-filter` filters the board to the mission it opens on; `-demo-full` opens the mate's full view.
    /// `-demo-missions-linear` (implies `-demo-missions` and the Build mission) makes Trailhead a Linear board with a
    /// project and the Build mission synced to a milestone.
    static func addMissions(to store: AppStore, boardID: UUID) {
        store.setMate(MateLink(threadID: "demo-mate"), for: boardID)
        var offline = Mission(title: "Offline mode", goal: "Saved trails work offline")
        offline.phase = .planning
        offline.milestone = "Offline mode"
        offline.decisions = [MissionDecision(number: 1, question: "When do edits sync?",
                                             answer: "Edits made offline sync when the device is back online.")]
        offline.agentDefaults = ["Keep up to 50 saved trails offline", "Re-download map tiles over Wi-Fi only"]
        offline.questions = [MissionQuestion(question: "Two devices edit the same trail: which edit wins?",
                                             context: "Today the last write silently overwrites. 3 of 40 test users have 2 devices.",
                                             options: ["Last write wins", "Ask on conflict"], blocks: "TRL-12")]
        var search = Mission(title: "Search overhaul", goal: "Search finds trails by name, area and difficulty in under a second")
        search.autonomy = .pauseEachStage
        var sharing = Mission(title: "Trail sharing", goal: "Share a saved trail with a link anyone can open")
        sharing.phase = .approve
        sharing.decisions = [MissionDecision(number: 1, question: "Who can open a shared link?", answer: "Anyone with the link, no account."),
                             MissionDecision(number: 2, question: "Can links expire?", answer: "Yes, after 30 days, renewable.")]
        sharing.agentDefaults = ["Links are 10-character random ids"]
        sharing.plan = "Links first (D1), then the public page, then expiry (D2). Each stage ships alone behind the sharing flag."
        let brief = { (goal: String) in
            "**Goal** \(goal)\n**Context** Mission Trail sharing, decisions D1 and D2.\n**Steps** 1. Write it. 2. Test it.\n"
                + "**Done when**\n- [ ] It works in the running app\n**Verify** Run the app and open a shared link.\n**Out of scope** Accounts.\n"
                + "**Proof** Run the app, open a shared link in a private window, and save a screenshot of the page to /tmp/proof.png."
        }
        sharing.stages = [MissionStage(title: "Share links: create and store", brief: brief("Create a share link for a trail.")),
                          MissionStage(title: "Public trail page", brief: brief("A page that shows a shared trail without an account.")),
                          MissionStage(title: "Link expiry and renew", brief: brief("Links expire after 30 days and can be renewed."))]
        sharing.review = MissionReview(verdict: .needsWork, summary: "Sound order; one gap in S2.",
                                       findings: ["S2 doesn't say what a revoked or expired link shows.",
                                                  "S1 and S3 both touch ShareLink.swift; keep them in order."],
                                       by: "minion")
        var missions = [offline, search, sharing]
        var open = ProcessInfo.processInfo.arguments.contains("-demo-approve") ? sharing.id : offline.id
        let linear = ProcessInfo.processInfo.arguments.contains("-demo-missions-linear")
        if ProcessInfo.processInfo.arguments.contains("-demo-build") || linear {
            var build = addBuildMission(to: store, boardID: boardID, brief: brief)
            if linear {
                // `-demo-missions-linear`: the Build mission is synced to a milestone already.
                build.syncToLinear = true
                build.linear = MissionLinear(milestoneID: "demo-milestone", projectID: "demo-project",
                                             url: "https://linear.app/demo/project/trailhead-v2", pushedName: build.title,
                                             pushedGoal: build.goal, remoteUpdatedAt: .now.addingTimeInterval(-600))
            }
            missions.append(build)
            open = build.id
        }
        if ProcessInfo.processInfo.arguments.contains("-demo-checks") {
            let checks = addChecksMission(to: store, boardID: boardID, brief: brief)
            missions.append(checks)
            open = checks.id
        }
        store.updateMissions(boardID: boardID) { $0 = missions }
        store.setLiveMission(open, boardID: boardID)
        let args = ProcessInfo.processInfo.arguments
        store.updateMatePanel(for: boardID) {
            $0.isOpen = true; $0.tab = .chat; $0.missionID = open
            // `-demo-filter`: the board shows only that mission's cards. `-demo-full`: the mate's full view.
            $0.filterMissionID = args.contains("-demo-filter") ? open : nil
            $0.fullView = args.contains("-demo-full")
        }
    }

    /// A mission in Build on Trailhead with its three cards: S1 merged (proof taken from its PR's `## Proof` section, see
    /// `buildS1Proof`), S2 with its PR open and no proof,
    /// S3 not started. Autonomy is pause after each stage, so S3 offers Continue.
    private static func addBuildMission(to store: AppStore, boardID: UUID, brief: (String) -> String) -> Mission {
        var m = Mission(title: "Trail export", goal: "Export a saved trail as GPX, shareable from the trail page")
        m.phase = .build
        m.autonomy = .pauseEachStage
        m.decisions = [MissionDecision(number: 1, question: "Which formats?", answer: "GPX only for now.")]
        m.stages = [MissionStage(title: "GPX writer for a trail", brief: brief("Write a trail as a GPX file.")),
                    MissionStage(title: "Export button on the trail page", brief: brief("Add an Export button that saves the GPX.")),
                    MissionStage(title: "Share the exported file", brief: brief("Let the user share the exported GPX file."))]
        m.stages[0].proof = buildS1Proof
        m.stages[0].proofSource = MissionStage.fromPR
        m.stages[0].provedAt = .now.addingTimeInterval(-3000)
        m.stages[0].checkpointAt = .now.addingTimeInterval(-2900)
        m.stages[0].mergedNoteAt = .now.addingTimeInterval(-1000)
        // The mission's canvas: the plan at a glance, which the chat links to.
        if let canvas = try? store.publishCanvas(boardID: boardID, id: nil, title: "Trail export plan", html: trailExportPlan,
                                                 queries: nil, summary: "Mission plan: GPX export in three stages",
                                                 favorite: false) {
            m.canvasID = canvas.id
        }
        guard let board = store.board(boardID) else { return m }
        let col = Dictionary(uniqueKeysWithValues: board.columns.map { ($0.role, $0.id) })
        func agent(_ status: AgentStatus, ago: TimeInterval, pr: PullRequestRef) -> CardAgent {
            CardAgent(threadID: UUID().uuidString, link: nil, status: status, pendingRequestCount: 0, branch: "clawban/trl",
                      pullRequests: [pr], startedAt: .now.addingTimeInterval(-ago), updatedAt: .now.addingTimeInterval(-ago / 3))
        }
        func pr(_ n: Int, _ s: String) -> PullRequestRef { PullRequestRef(number: n, url: "https://github.com/demo/trailhead/pull/\(n)", state: s) }
        var cards: [Card] = []
        for (i, spec) in [(M: ColumnRole.done, A: agent(.completed, ago: 5000, pr: pr(41, "merged")) as CardAgent?),
                          (.review, agent(.completed, ago: 900, pr: pr(42, "open"))),
                          (.todo, nil)].enumerated() {
            var c = Card(boardID: boardID, columnID: col[spec.M]!, title: m.stages[i].title, notes: m.stages[i].brief,
                         sortOrder: Double(100 + i), agent: spec.A)
            c.missionID = m.id
            m.stages[i].cardID = c.id
            cards.append(c)
        }
        store.syncMutate { $0.cards += cards }
        return m
    }

    private static let trailExportPlan = """
        <style>
        body{font:14px -apple-system,sans-serif;margin:20px}
        .flow{display:flex;flex-wrap:wrap;gap:10px;align-items:center;margin:14px 0}
        .s{border:1px solid #8884;border-radius:8px;padding:8px 10px;min-width:150px}
        .s b{display:block;font-size:12px;opacity:.7}.done{border-color:#3a3}.open{border-color:#48f}
        </style>
        <h2>Trail export</h2>
        <p>Export a saved trail as GPX, shareable from the trail page.</p>
        <div class="flow">
          <div class="s done"><b>S1 · merged</b>GPX writer</div>→
          <div class="s open"><b>S2 · PR open</b>Export button</div>→
          <div class="s"><b>S3 · not started</b>Share the file</div>
        </div>
        <h3>Decided</h3><p>D1 GPX only for now.</p>
        """

    /// A mission in Checks on Trailhead: its three cards are done with merged PRs, the performance sweep passed with two findings
    /// and the bug sweep failed with three.
    private static func addChecksMission(to store: AppStore, boardID: UUID, brief: (String) -> String) -> Mission {
        var m = Mission(title: "Elevation profile", goal: "Every trail page shows an elevation profile that loads in under a second")
        m.phase = .checks
        m.autonomy = .runToEnd
        m.decisions = [MissionDecision(number: 1, question: "Where does elevation data come from?", answer: "Compute it from the GPX points; no new service."),
                       MissionDecision(number: 2, question: "How long a trail?", answer: "Down-sample anything over 2,000 points.")]
        m.stages = [MissionStage(title: "Elevation series from GPX points", brief: brief("Compute an elevation series for a trail.")),
                    MissionStage(title: "Elevation chart on the trail page", brief: brief("Draw the series as a chart on the trail page.")),
                    MissionStage(title: "Down-sample long trails", brief: brief("Down-sample a trail over 2,000 points before drawing."))]
        let proofs = ["Opened Trail 4: the series had 812 points and the min and max matched the GPX file. Screenshot: /tmp/elev-s1.png",
                      "Opened Trail 4 and Trail 9: the chart shows the climb and the labels read in metres. Screenshot: /tmp/elev-s2.png",
                      "Opened the 5,400-point Ridge Loop: the chart drew from 1,997 points. Screenshot: /tmp/elev-s3.png"]
        for i in m.stages.indices {
            m.stages[i].proof = proofs[i]
            m.stages[i].provedAt = .now.addingTimeInterval(-9000 + Double(i) * 1500)
            m.stages[i].checkpointAt = .now.addingTimeInterval(-8800 + Double(i) * 1500)
            m.stages[i].mergedNoteAt = .now.addingTimeInterval(-8000 + Double(i) * 1500)
        }
        m.checks = [MissionCheck(kind: .performance, state: .passed,
                                 summary: "Trail page opens in 0.4 s with the chart (was 0.3 s); no redraw loops.",
                                 findings: ["S2: the chart rebuilds its path on every scroll tick; harmless at 2,000 points, but cache it.",
                                            "S3: down-sampling runs on the main thread, 18 ms for the 5,400-point trail."],
                                 by: "minion", at: .now.addingTimeInterval(-600)),
                    MissionCheck(kind: .bugs, state: .failed,
                                 summary: "Two bugs in the stages' edges; tests pass (212).",
                                 findings: ["S1: a GPX file with no elevation values yields NaN, and the chart draws nothing without saying why.",
                                            "S3: a trail of exactly 2,000 points is down-sampled to 1,999, dropping the last point.",
                                            "S2 and S3: the chart reads the full series, not the down-sampled one, when the trail is edited."],
                                 by: "minion", at: .now.addingTimeInterval(-300))]
        m.checkRequestedAt = .now.addingTimeInterval(-900)
        guard let board = store.board(boardID), let done = board.column(for: .done) else { return m }
        var cards: [Card] = []
        for i in m.stages.indices {
            let pr = PullRequestRef(number: 51 + i, url: "https://github.com/demo/trailhead/pull/\(51 + i)", state: "merged")
            let agent = CardAgent(threadID: UUID().uuidString, link: nil, status: .completed, pendingRequestCount: 0, branch: "clawban/trl",
                                  pullRequests: [pr], startedAt: .now.addingTimeInterval(-9500 + Double(i) * 1500),
                                  updatedAt: .now.addingTimeInterval(-8200 + Double(i) * 1500))
            var c = Card(boardID: boardID, columnID: done.id, title: m.stages[i].title, notes: m.stages[i].brief,
                         sortOrder: Double(200 + i), agent: agent)
            c.missionID = m.id
            m.stages[i].cardID = c.id
            cards.append(c)
        }
        store.syncMutate { $0.cards += cards }
        return m
    }

    /// `-demo-big`, a profiling aid: four project boards with ~60 cards each, in every card state, to scroll through.
    static func addBigBoards(to store: AppStore) {
        let roles: [ColumnRole] = [.backlog, .todo, .inProgress, .review, .done]
        let statuses: [AgentStatus] = [.running, .waiting, .completed, .failed]
        var boards: [Board] = []
        var cards: [Card] = []
        for b in 0..<4 {
            var board = Board(name: "Big \(b + 1)", symbol: "leaf", columns: Board.projectColumns())
            board.t3 = T3Link(projectID: "demo-big-\(b)", projectTitle: "big-\(b)", workspaceRoot: "~/code/big-\(b)", baseBranch: "main")
            board.sortOrder = Double(10 + b)
            let col = Dictionary(uniqueKeysWithValues: board.columns.map { ($0.role, $0.id) })
            for i in 0..<60 {
                let role = roles[i % roles.count]
                guard let column = col[role] else { continue }
                var agent: CardAgent?
                if i % 3 != 0 {
                    let status = statuses[i % statuses.count]
                    let pr = PullRequestRef(number: 100 + i, url: "https://github.com/demo/big/pull/\(100 + i)", state: "open")
                    agent = CardAgent(threadID: UUID().uuidString, link: nil, status: status, pendingRequestCount: status == .waiting ? 1 : 0,
                                      branch: "clawban/big", pullRequests: i % 2 == 0 ? [pr] : [], startedAt: .now.addingTimeInterval(-600),
                                      updatedAt: .now.addingTimeInterval(-200))
                }
                cards.append(Card(boardID: board.id, columnID: column, title: "Task \(b + 1)-\(i): a card with a reasonably long title to wrap",
                                  notes: i % 4 == 0 ? "Some notes" : "", priority: i % 5 == 0 ? .high : .none,
                                  labels: i % 2 == 0 ? ["feature", "small"] : [], sortOrder: Double(i), agent: agent))
            }
            boards.append(board)
        }
        store.syncMutate { data in
            data.boards += boards
            data.cards += cards
        }
        store.selectedBoardID = boards[0].id
    }

    /// The `## Proof` section of the Build mission's merged S1 PR (#41), as Clawban took it from the PR description.
    static let buildS1Proof = "1. Opened Trail 4 and pressed Export.\n2. Opened the file in a GPX viewer: the route and its 812 "
        + "points matched the trail.\n![Export result](https://github.com/demo/trailhead/assets/gpx-s1.png)"

    /// What `gh pr view` would say about the demo PRs, so `-demo` shows titles, checks and reviews.
    static var pullRequestDetails: [PRDetails] {
        func d(_ n: Int, _ title: String, state: String = "open", draft: Bool = false, review: PRReview = .reviewRequired,
               checks: PRChecks = .passing, _ adds: Int, _ dels: Int) -> PRDetails {
            PRDetails(url: "https://github.com/demo/trailhead/pull/\(n)", number: n, title: title, state: state, isDraft: draft,
                      review: review, checks: checks, additions: adds, deletions: dels, headRefName: "clawban/trl-\(n)",
                      mergedAt: state == "merged" ? .now.addingTimeInterval(-3600) : nil)
        }
        return [
            d(25, "Sign in with email magic links", state: "merged", review: .approved, 412, 38),
            d(27, "Stop map tiles flickering on zoom", state: "merged", review: .approved, 57, 21),
            d(31, "Trail page: elevation chart", review: .approved, 288, 14),
            d(32, "Search: index trails by name and region", state: "merged", review: .approved, 190, 12),
            d(34, "Search: filter by distance and difficulty", checks: .failing, 342, 51),
            PRDetails(url: "https://github.com/demo/rex-repo/pull/101", number: 101, title: "Batch GraphQL PR discovery for Rex worktrees",
                      state: "open", isDraft: false, review: .approved, checks: .passing, additions: 214, deletions: 18,
                      headRefName: "clawban/rex-2004", mergedAt: nil),
            PRDetails(url: "https://github.com/demo/rex-repo/pull/99", number: 99, title: "Add direct Clove worktree manager",
                      state: "merged", isDraft: false, review: .approved, checks: .passing, additions: 380, deletions: 12,
                      headRefName: "clawban/rex-2007", mergedAt: .now.addingTimeInterval(-3600)),
            d(35, "Search: save and rename queries", 156, 9),
            d(36, "Search: empty and loading states", draft: true, review: .none, checks: .pending, 74, 3),
            d(37, "Confirm before deleting a trip", review: .changesRequested, 96, 18),
            d(38, "Undo toast after deleting a trip", draft: true, review: .none, checks: .none, 41, 2),
            { var x = d(41, "GPX writer for a trail", state: "merged", review: .approved, 164, 6); x.proofText = buildS1Proof; return x }(),
            d(42, "Export button on the trail page", 88, 12),
        ]
    }
}

/// `-demo -demo-autoscroll v|h|vh`, a profiling aid: scrolls the board's columns (v) and/or the board
/// itself (h) back and forth every frame, like a trackpad would, so `sample` can measure scrolling.
@MainActor
enum DemoAutoScroll {
    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard ClawbanApp.isDemo, let i = args.firstIndex(of: "-demo-autoscroll"), i + 1 < args.count else { return }
        let mode = args[i + 1]
        var direction: [ObjectIdentifier: CGFloat] = [:]
        // `-demo-fps-log <path>`: append how many scroll steps ran each 5 s (60 per second is smooth).
        let logPath = args.firstIndex(of: "-demo-fps-log").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        var ticks = 0
        var windowStart = Date()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
                MainActor.assumeIsolated {
                    ticks += 1
                    if let logPath, Date().timeIntervalSince(windowStart) >= 5 {
                        let line = String(format: "%.1f\n", Double(ticks) / Date().timeIntervalSince(windowStart))
                        if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
                        else { FileManager.default.createFile(atPath: logPath, contents: Data(line.utf8)) }
                        ticks = 0; windowStart = Date()
                    }
                    guard let root = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView else { return }
                    for sv in scrollViews(in: root) {
                        guard let doc = sv.documentView else { continue }
                        let clip = sv.contentView
                        let vertical = doc.frame.height > clip.bounds.height + 1 && sv.frame.width < 400
                        let horizontal = doc.frame.width > clip.bounds.width + 1 && sv.frame.height > 400
                        guard (vertical && mode.contains("v")) || (horizontal && mode.contains("h")) else { continue }
                        let key = ObjectIdentifier(sv)
                        var d = direction[key] ?? 1
                        var p = clip.bounds.origin
                        if vertical {
                            let maxY = doc.frame.height - clip.bounds.height
                            if p.y + 12 * d > maxY || p.y + 12 * d < 0 { d = -d }
                            p.y = min(max(p.y + 12 * d, 0), maxY)
                        } else {
                            let maxX = doc.frame.width - clip.bounds.width
                            if p.x + 12 * d > maxX || p.x + 12 * d < 0 { d = -d }
                            p.x = min(max(p.x + 12 * d, 0), maxX)
                        }
                        direction[key] = d
                        clip.scroll(to: p)
                        sv.reflectScrolledClipView(clip)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        for sub in view.subviews {
            if let sv = sub as? NSScrollView { found.append(sv) }
            found += scrollViews(in: sub)
        }
        return found
    }
}

/// `-demo -demo-toggle-panel`, a profiling aid: visits every board once (so each canvas is kept alive),
/// ends on the first, then opens and closes the mate panel every 1.5s. Demo-only.
@MainActor
enum DemoPanelToggle {
    static func startIfRequested(store: AppStore) {
        guard ClawbanApp.isDemo, ProcessInfo.processInfo.arguments.contains("-demo-toggle-panel") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            let ids = store.boards.sorted { $0.sortOrder < $1.sortOrder }.map(\.id)
            // `-demo-no-visit`: stay on the first board (only one canvas alive), for comparison.
            let visit = !ProcessInfo.processInfo.arguments.contains("-demo-no-visit")
            for id in visit ? Array(ids.dropFirst() + ids.prefix(1)) : [] {
                store.selectedBoardID = id
                try? await Task.sleep(for: .seconds(1))
            }
            // `-demo-no-toggle`: only visit the boards, to measure the idle cost of the alive canvases.
            let toggle = !ProcessInfo.processInfo.arguments.contains("-demo-no-toggle")
            while toggle, !Task.isCancelled {
                withAnimation(Theme.springy) { store.matePanelOpen.toggle() }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
}

/// `-demo -demo-agent-churn <seconds>`, a profiling aid: every N seconds mutates one random agent card through the
/// normal store API (as agent polling does: last message, running/waiting status, pending requests), and every
/// third tick also applies a new T3 visit time for one thread. Demo-only.
@MainActor
enum DemoAgentChurn {
    static func startIfRequested(store: AppStore) {
        let args = ProcessInfo.processInfo.arguments
        guard ClawbanApp.isDemo, let i = args.firstIndex(of: "-demo-agent-churn"), i + 1 < args.count,
              let seconds = Double(args[i + 1]), seconds > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            var tick = 0
            while !Task.isCancelled {
                tick += 1
                let withAgent = store.cardsWithAgents
                if let card = withAgent.randomElement(), var agent = card.agent {
                    switch tick % 3 {
                    case 0:
                        agent.lastMessage = "churn \(tick): working through step \(Int.random(in: 1...99))"
                    case 1:
                        agent.status = agent.status == .running ? .waiting : .running
                    default:
                        agent.pendingRequestCount = (agent.pendingRequestCount == 0) ? 1 : 0
                    }
                    store.setAgent(agent, for: card.id)
                    if tick % 3 == 0, let threadID = withAgent.randomElement()?.agent?.threadID {
                        store.applyT3Visits([threadID: T3Visits.Visit(finishedAt: .now.addingTimeInterval(-60), visitedAt: .now)])
                    }
                }
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }
}

/// `-demo -demo-factory <seconds>`: every N seconds moves a card of the selected board to its next column, as an
/// auto-move does, so the claw can be watched carrying it. Every third time, two cards at once. Demo-only.
@MainActor
enum DemoFactory {
    static func startIfRequested(store: AppStore) {
        let args = ProcessInfo.processInfo.arguments
        guard ClawbanApp.isDemo, let i = args.firstIndex(of: "-demo-factory"), i + 1 < args.count,
              let seconds = Double(args[i + 1]), seconds > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            var tick = 0
            while !Task.isCancelled {
                tick += 1
                if let board = store.board(store.selectedBoardID) {
                    let columns = board.visibleColumns(showDone: true).map(\.id)
                    for card in store.cards(in: board.id).shuffled().prefix(tick % 3 == 0 ? 2 : 1) {
                        guard let at = columns.firstIndex(of: card.columnID) else { continue }
                        store.moveCard(card.id, toColumn: columns[(at + 1) % columns.count], by: "demo")
                    }
                }
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }
}

/// `-demo -demo-hang <seconds>`, a diagnostics check: 5 s after launch, blocks the main thread for that long, so the
/// hang watchdog's report (`~/Library/Logs/Clawban/hangs.log`, `log show --predicate 'subsystem == "Clawban"'`)
/// can be checked end to end. Demo-only.
@MainActor
enum DemoHang {
    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard ClawbanApp.isDemo, let i = args.firstIndex(of: "-demo-hang"), i + 1 < args.count,
              let seconds = Double(args[i + 1]), seconds > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            HangWatchdog.mark("DemoHang (on purpose)")
            Thread.sleep(forTimeInterval: seconds)
        }
    }
}
