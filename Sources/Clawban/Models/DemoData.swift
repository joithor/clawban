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
