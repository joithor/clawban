import Foundation

/// What a tool call returns: MCP-style text plus, for tests, the structured value behind it.
struct ToolResult {
    var text: String
    var isError = false
    var data: Any?

    /// MCP `CallToolResult` shape.
    var mcpJSON: [String: Any] {
        var r: [String: Any] = ["content": [["type": "text", "text": text]]]
        if isError { r["isError"] = true }
        return r
    }
}

struct ToolError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Context the bridge passes along with a call.
struct ToolContext {
    /// The T3 thread the calling agent runs in (from `T3CODE_THREAD_ID`), if known.
    var t3ThreadID: String?
    /// The Rex agent ID (`CLAWBAN_AGENT_ID`), if known.
    var clawbanAgentID: String?
    /// The Rex block ID (`REX_BLOCK`), if known.
    var rexBlockID: String?
    /// Cryptographically authenticated scoped caller identity attached by `LocalAPIServer` (nil for master `mcp.json`).
    var authenticatedCaller: AuthenticatedCaller?

    init(
        t3ThreadID: String? = nil,
        clawbanAgentID: String? = nil,
        rexBlockID: String? = nil,
        authenticatedCaller: AuthenticatedCaller? = nil
    ) {
        self.t3ThreadID = t3ThreadID
        self.clawbanAgentID = clawbanAgentID
        self.rexBlockID = rexBlockID
        self.authenticatedCaller = authenticatedCaller
    }

    init(json: [String: Any]?, authenticatedCaller: AuthenticatedCaller? = nil) {
        let id = (json?["t3ThreadId"] as? String)?.trimmingCharacters(in: .whitespaces)
        self.t3ThreadID = (id?.isEmpty ?? true) ? nil : id
        let aid = (json?["clawbanAgentId"] as? String)?.trimmingCharacters(in: .whitespaces)
        self.clawbanAgentID = (aid?.isEmpty ?? true) ? nil : aid
        let bid = (json?["rexBlockId"] as? String)?.trimmingCharacters(in: .whitespaces)
        self.rexBlockID = (bid?.isEmpty ?? true) ? nil : bid
        self.authenticatedCaller = authenticatedCaller
    }
}

/// Resolved caller identity used by `ToolRouter` to enforce role allowlists and board/card scoping.
struct ResolvedCaller: Equatable, Sendable {
    var role: MCPCallerRole
    var boardID: UUID?
    var cardID: UUID?
    var agentID: String?
    var blockID: String?
    /// True for scoped Rex tokens and tracked imported Rex blocks (strict per-role allowlists + boardID scoping).
    var enforcesStrictAllowlist: Bool
}

/// The Clawban MCP tools: definitions and handling in one place, independent of the HTTP server,
/// so they can be tested against a temporary store.
@MainActor
final class ToolRouter {
    let store: AppStore
    let linear: LinearSync?
    let agents: AgentMonitor?
    var t3Projects: () -> [T3Project] = { T3Client.projects() }
    /// T3 calls the agent tools make; replaced in tests.
    var t3Send: (_ threadID: String, _ message: String) async throws -> Void = { try await T3Client.send(threadID: $0, message: $1) }
    /// Steers the thread's running turn right away instead of queueing behind it.
    var t3SendNow: (_ threadID: String, _ message: String) async throws -> Void = { try await T3Server.sendNow(threadID: $0, message: $1) }
    var t3Conversation: (_ threadID: String, _ messages: Int) async throws -> (snapshot: T3ThreadSnapshot, messages: [T3Message]) = {
        try await T3Client.conversation(threadID: $0, messages: $1)
    }
    /// The requests (questions, approvals, secrets) an agent's thread waits on; nil when T3's database can't be read.
    var t3Requests: (_ threadID: String) async -> [T3PendingRequest]? = { id in
        if ClawbanApp.isDemo { return DemoRequests.requests(threadID: id) }
        return await Task.detached { T3WaitingRequests.requests(threadID: id) }.value
    }
    /// Answers a question an agent's thread waits on (`answers` keyed by question id), as the card's Answer form does.
    var t3Answer: (_ threadID: String, _ requestID: String, _ answers: [String: Any]) async throws -> Void = {
        try await T3RequestResponder.current.answer($0, $1, $2)
    }
    var opener: (DeepLink) -> Bool
    /// Builds the board of tickets due today; nil in tests that don't need it.
    var dueToday: DueTodayAutomation?
    /// Posts the macOS notification for `clawban_notify_user`; replaced in tests.
    var notifier: @MainActor (_ title: String, _ body: String, _ id: String, _ link: DeepLink?, _ urgent: Bool) -> Void = {
        AgentMonitor.deliverNotification(title: $0, body: $1, id: $2, link: $3, urgent: $4)
    }
    /// The Grafana connection for canvases and the `clawban_grafana_*` tools; replaced in tests.
    var grafana: () -> GrafanaClient = { GrafanaClient.current() }
    /// Lists every T3 project's threads; replaced in tests.
    var t3Threads: (_ projects: [T3Project]) async -> T3ThreadListing = { await T3Client.allThreads(projects: $0) }
    /// The base branch for a project's link when it isn't the board's project; replaced in tests.
    var detectBranch: (String) -> String? = { Git.defaultBranch($0) }
    /// Fetches one Linear issue by identifier; replaced in tests. nil uses the Linear connection from Settings.
    var fetchLinearIssue: ((_ identifier: String) async throws -> LinearIssueDetail)?
    /// Enabled T3 providers and their models; replaced in tests.
    var t3Providers: () -> [T3Provider] = { T3Models.load() }
    /// Starts a board's mate and minion; replaced in tests.
    var startMateWithMinion: ((_ boardID: UUID) async throws -> (mate: MateLink, minionError: Error?))?
    /// Registered local repositories for Rex boards; replaced in tests.
    var localRepos: () -> [LocalRepo] = { LocalRepoDefaults.load() }
    /// Sends a message to a Rex card agent; replaced in tests.
    var rexSend: ((_ agent: CardAgent, _ message: String) async throws -> Void)?
    /// Sends a message to a Rex coordinator (mate/minion); replaced in tests.
    var rexSendCoordinator: ((_ link: MateLink, _ message: String) async throws -> Void)?
    /// Reads a Rex card agent's live snapshot + recent text output; replaced in tests.
    var rexRead: ((_ agent: CardAgent, _ messages: Int) async throws -> (status: AgentStatus, needsInput: Bool, lines: [String]))?
    /// Inspects a Rex session during `clawban_import_rex_session`; replaced in tests.
    var rexInspectSession: ((_ sessionID: String) async throws -> RexClient.SessionInspection)?
    /// Audit log for denied authorization attempts.
    var auditLog: RexAuditLog = .shared
    /// Whether Rex runtime is enabled for MCP operations (`D1` zero-spawn gate); replaced in tests.
    var isRexEnabled: () -> Bool = { RuntimeRegistry.rexEnabled() }

    static let cardAllowedTools: Set<String> = [
        "clawban_get_board",
        "clawban_board_status",
        "clawban_update_card",
        "clawban_open",
    ]

    static let mateAllowedTools: Set<String> = [
        "clawban_get_board",
        "clawban_board_status",
        "clawban_show_board",
        "clawban_update_board",
        "clawban_add_cards",
        "clawban_import_linear_issue",
        "clawban_update_card",
        "clawban_start_agent",
        "clawban_send_to_agent",
        "clawban_read_agent",
        "clawban_answer_agent",
        "clawban_detach_agent",
        "clawban_settle_thread",
        "clawban_set_board_icon",
        "clawban_set_pr_labels",
        "clawban_get_canvases",
        "clawban_link_canvas",
        "clawban_unlink_canvas",
        "clawban_canvas_publish",
        "clawban_sketch",
        "clawban_canvas_get",
        "clawban_canvas_list",
        "clawban_canvas_delete",
        "clawban_grafana_datasources",
        "clawban_grafana_query",
        "clawban_inbox",
        "clawban_inbox_resolve",
        "clawban_tell_minion",
        "clawban_watch_pr",
        "clawban_start_mission",
        "clawban_mission_ask",
        "clawban_update_mission",
        "clawban_submit_plan",
        "clawban_review_plan",
        "clawban_stage_proof",
        "clawban_check_result",
        "clawban_notify_user",
        "clawban_open",
        "clawban_list_repos",
        "clawban_list_linear_teams",
        "clawban_list_linear_projects",
        "clawban_list_t3_projects",
    ]

    static let minionAllowedTools: Set<String> = [
        "clawban_get_board",
        "clawban_board_status",
        "clawban_add_cards",
        "clawban_import_linear_issue",
        "clawban_update_card",
        "clawban_start_agent",
        "clawban_send_to_agent",
        "clawban_read_agent",
        "clawban_detach_agent",
        "clawban_settle_thread",
        "clawban_set_board_icon",
        "clawban_set_pr_labels",
        "clawban_get_canvases",
        "clawban_link_canvas",
        "clawban_unlink_canvas",
        "clawban_canvas_publish",
        "clawban_sketch",
        "clawban_canvas_get",
        "clawban_canvas_list",
        "clawban_canvas_delete",
        "clawban_grafana_datasources",
        "clawban_grafana_query",
        "clawban_tell_mate",
        "clawban_inbox",
        "clawban_inbox_resolve",
        "clawban_watch_pr",
        "clawban_review_plan",
        "clawban_check_result",
        "clawban_open",
        "clawban_list_linear_teams",
        "clawban_list_linear_projects",
        "clawban_list_t3_projects",
    ]

    /// Resolves caller role + scope from authenticated scoped token first, then imported `REX_BLOCK` against `store.json`,
    /// then legacy T3 `T3CODE_THREAD_ID`, defaulting to `.interactive`.
    func resolveCaller(_ context: ToolContext) -> ResolvedCaller {
        if let auth = context.authenticatedCaller {
            return ResolvedCaller(
                role: auth.role,
                boardID: auth.boardID,
                cardID: auth.cardID,
                agentID: auth.agentID,
                blockID: auth.blockID,
                enforcesStrictAllowlist: true
            )
        }
        if let rexBlock = context.rexBlockID, RexClient.isValidBlockID(rexBlock) {
            if let board = store.data.boards.first(where: { $0.mate?.rex?.blockID == rexBlock }) {
                return ResolvedCaller(role: .mate, boardID: board.id, cardID: nil,
                                      agentID: board.mate?.rex?.agentID, blockID: rexBlock,
                                      enforcesStrictAllowlist: true)
            }
            if let board = store.data.boards.first(where: { $0.minion?.rex?.blockID == rexBlock }) {
                return ResolvedCaller(role: .minion, boardID: board.id, cardID: nil,
                                      agentID: board.minion?.rex?.agentID, blockID: rexBlock,
                                      enforcesStrictAllowlist: true)
            }
            if let card = store.data.cards.first(where: { !$0.pendingArchive && $0.agent?.rex?.blockID == rexBlock }) {
                return ResolvedCaller(role: .card, boardID: card.boardID, cardID: card.id,
                                      agentID: card.agent?.rex?.agentID, blockID: rexBlock,
                                      enforcesStrictAllowlist: true)
            }
            // Untracked REX_BLOCK must NOT bypass T3 caller resolution (fall through to `t3ThreadID` below).
        }
        if let thread = context.t3ThreadID {
            if let board = store.data.boards.first(where: { $0.minion?.threadID == thread }) {
                return ResolvedCaller(role: .minion, boardID: board.id, cardID: nil,
                                      agentID: nil, blockID: nil, enforcesStrictAllowlist: false)
            }
            if let board = store.data.boards.first(where: { $0.mate?.threadID == thread }) {
                return ResolvedCaller(role: .mate, boardID: board.id, cardID: nil,
                                      agentID: nil, blockID: nil, enforcesStrictAllowlist: false)
            }
            if let card = store.data.cards.first(where: { !$0.pendingArchive && $0.agent?.threadID == thread }) {
                return ResolvedCaller(role: .card, boardID: card.boardID, cardID: card.id,
                                      agentID: nil, blockID: nil, enforcesStrictAllowlist: false)
            }
        }
        return ResolvedCaller(role: .interactive, boardID: nil, cardID: nil,
                              agentID: nil, blockID: context.rexBlockID, enforcesStrictAllowlist: false)
    }

    private func authorize(tool: String, caller: ResolvedCaller, context: ToolContext) throws {
        // REQ-11: When a scoped token is bound to a specific Rex blockID, fail closed on BOTH missing and mismatched REX_BLOCK
        // so sibling split panes or processes unsetting REX_BLOCK cannot reuse the primary agent's scoped token.
        if let auth = context.authenticatedCaller,
           let expectedBlock = auth.blockID,
           context.rexBlockID != expectedBlock {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: context.rexBlockID,
                            tool: tool, reason: "rex_block_mismatch")
            throw ToolError("Access denied: REX_BLOCK (\(context.rexBlockID ?? "missing")) does not match this token's bound block.")
        }
        // Interactive-only tools across all runtimes.
        if (tool == "clawban_delete_board" || tool == "clawban_import_rex_session" || tool == "clawban_set_mate"),
           caller.role != .interactive {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: tool, reason: "interactive_only")
            throw ToolError("`\(tool)` is restricted to interactive callers.")
        }
        guard caller.enforcesStrictAllowlist else { return }
        let allowed: Bool
        switch caller.role {
        case .interactive: allowed = true
        case .card: allowed = Self.cardAllowedTools.contains(tool)
        case .mate: allowed = Self.mateAllowedTools.contains(tool)
        case .minion: allowed = Self.minionAllowedTools.contains(tool)
        }
        guard allowed else {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: tool, reason: "role_allowlist")
            throw ToolError("Tool \"\(tool)\" is not allowed for role \"\(caller.role.rawValue)\".")
        }
    }

    private func enforceBoardScope(_ board: Board, caller: ResolvedCaller, tool: String) throws {
        guard caller.enforcesStrictAllowlist, let allowedBoard = caller.boardID else { return }
        guard board.id == allowedBoard else {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: tool, reason: "cross_board")
            throw ToolError("Access denied: this \(caller.role.rawValue) caller is scoped to its own board.")
        }
    }

    private func enforceCardScope(_ card: Card, caller: ResolvedCaller, tool: String) throws {
        guard caller.enforcesStrictAllowlist else { return }
        if let allowedBoard = caller.boardID, card.boardID != allowedBoard {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: tool, reason: "cross_board_card")
            throw ToolError("Access denied: this \(caller.role.rawValue) caller cannot access cards on another board.")
        }
        if caller.role == .card, let allowedCard = caller.cardID, card.id != allowedCard {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: tool, reason: "cross_card")
            throw ToolError("Access denied: a card agent can only access its own card.")
        }
    }

    init(store: AppStore, linear: LinearSync?, agents: AgentMonitor?) {
        self.store = store
        self.linear = linear
        self.agents = agents
        self.opener = { Navigator.open($0, store: store) }
    }

    // MARK: Dispatch

    /// The mate used to be called the master. Threads started before the rename still call the old tool names and
    /// pass the old argument names, so map them onto the new ones.
    static func renamedFromMaster(_ name: String, _ arguments: [String: Any]) -> (String, [String: Any]) {
        let tools = ["clawban_set_master": "clawban_set_mate", "clawban_tell_master": "clawban_tell_mate"]
        let keys = ["make_me_master": "make_me_mate", "master_thread_id": "mate_thread_id", "start_master": "start_mate"]
        var args = arguments
        for (old, new) in keys where args[new] == nil {
            if let v = args.removeValue(forKey: old) { args[new] = v }
        }
        if (args["by"] as? String) == "master" { args["by"] = "mate" }
        return (tools[name] ?? name, args)
    }

    func call(name: String, arguments: [String: Any], context: ToolContext = ToolContext()) async -> ToolResult {
        let (name, arguments) = Self.renamedFromMaster(name, arguments)
        let caller = resolveCaller(context)
        do {
            try authorize(tool: name, caller: caller, context: context)
            switch name {
            case "clawban_list_boards": return listBoards()
            case "clawban_get_board": return try getBoard(arguments, caller: caller)
            case "clawban_list_linear_teams": return try await listLinearTeams()
            case "clawban_list_linear_projects": return try await listLinearProjects(arguments)
            case "clawban_list_t3_projects": return listT3Projects()
            case "clawban_list_repos": return listRepos()
            case "clawban_create_board": return try await createBoard(arguments, context: context)
            case "clawban_update_board": return try updateBoard(arguments, caller: caller)
            case "clawban_start_mate": return try await startMate(arguments)
            case "clawban_add_cards": return try addCards(arguments, caller: caller)
            case "clawban_import_linear_issue": return try await importLinearIssue(arguments, caller: caller)
            case "clawban_import_t3_thread": return try await importT3Thread(arguments)
            case "clawban_import_rex_session": return try await importRexSession(arguments)
            case "clawban_update_card": return try updateCard(arguments, caller: caller)
            case "clawban_start_agent": return try await startAgent(arguments, caller: caller)
            case "clawban_board_status": return try boardStatus(arguments, context: context, caller: caller)
            case "clawban_show_board": return try showBoard(arguments, context: context, caller: caller)
            case "clawban_set_mate": return try await setMate(arguments, context: context)
            case "clawban_open": return try open(arguments, caller: caller)
            case "clawban_create_due_today_board": return try await createDueTodayBoard(arguments)
            case "clawban_notify_user": return try notifyUser(arguments, context: context, caller: caller)
            case "clawban_delete_board": return try deleteBoard(arguments)
            case "clawban_set_board_icon": return try await setBoardIcon(arguments, caller: caller)
            case "clawban_set_pr_labels": return try setPRLabels(arguments, caller: caller)
            case "clawban_get_canvases": return try getCanvases(arguments, context: context, caller: caller)
            case "clawban_link_canvas": return try linkCanvas(arguments, context: context, caller: caller)
            case "clawban_unlink_canvas": return try unlinkCanvas(arguments, context: context, caller: caller)
            case "clawban_send_to_agent": return try await sendToAgent(arguments, caller: caller)
            case "clawban_read_agent": return try await readAgent(arguments, caller: caller)
            case "clawban_answer_agent": return try await answerAgent(arguments, context: context, caller: caller)
            case "clawban_detach_agent": return try detachAgent(arguments, caller: caller)
            case "clawban_settle_thread": return try await settleThread(arguments, caller: caller)
            case "clawban_canvas_publish": return try await canvasPublish(arguments, context: context, caller: caller)
            case "clawban_sketch": return try await sketch(arguments, context: context, caller: caller)
            case "clawban_canvas_get": return try canvasGet(arguments, context: context, caller: caller)
            case "clawban_canvas_list": return try canvasList(arguments, context: context, caller: caller)
            case "clawban_canvas_delete": return try canvasDelete(arguments, context: context, caller: caller)
            case "clawban_grafana_datasources": return try await grafanaDatasources()
            case "clawban_grafana_query": return try await grafanaQuery(arguments)
            case "clawban_tell_mate": return try tellMate(arguments, context: context, caller: caller)
            case "clawban_inbox": return try inbox(arguments, context: context, caller: caller)
            case "clawban_inbox_resolve": return try await inboxResolve(arguments, context: context, caller: caller)
            case "clawban_tell_minion": return try await tellCoordinator(arguments, context: context, caller: caller, toMinion: true)
            case "clawban_watch_pr": return try await watchPR(arguments, context: context, caller: caller)
            case "clawban_start_mission": return try startMission(arguments, context: context, caller: caller)
            case "clawban_mission_ask": return try missionAsk(arguments, context: context, caller: caller)
            case "clawban_update_mission": return try updateMission(arguments, context: context, caller: caller)
            case "clawban_submit_plan": return try await submitPlan(arguments, context: context, caller: caller)
            case "clawban_review_plan": return try await reviewPlan(arguments, context: context, caller: caller)
            case "clawban_stage_proof": return try stageProof(arguments, context: context, caller: caller)
            case "clawban_check_result": return try await checkResult(arguments, context: context, caller: caller)
            default:
                throw ToolError("Unknown tool \"\(name)\". Call tools/list to see the clawban_* tools.")
            }
        } catch {
            return ToolResult(text: error.localizedDescription, isError: true)
        }
    }

    // MARK: Definitions

    static var tools: [[String: Any]] {
        let boardArg = str("Board id (UUID), clawban://board/<id> link, or the board's name (case-insensitive).")
        let cardArg = str("Card id (UUID), Linear identifier like ENG-12, the card's exact title, or a GitHub PR URL "
                          + "(https://github.com/owner/repo/pull/12, or owner/repo#12) or branch URL to find the card whose agent opened it.")
        let priority = enumStr(["urgent", "high", "medium", "low", "none"], "Priority.")
        let column = str("Column name, or a role: backlog, todo, inProgress, review, done.")
        let due = str("Due date as yyyy-mm-dd. An empty string clears it.")
        let labelsArg: [String: Any] = ["type": "array", "items": ["type": "string"],
                                        "description": "GitHub labels added to every PR the board's agents open. They must exist in the repo."]
        let modelEntryDesc = "Model as \"provider/model\" (e.g. \"antigravity/gemini-4-neon\"), a model id/name, or {\"provider\", \"model\"}. Empty string clears back to Settings."
        let modelsArg = obj([
            "all": str("Set mate, minion and card agents to this model at once. " + modelEntryDesc),
            "mate": str("Model for the board's mate. " + modelEntryDesc),
            "minion": str("Model for the board's minion. " + modelEntryDesc),
            "agent": str("Model for card agents on this board. " + modelEntryDesc),
        ], required: [], "Per-role T3 models for this board (mate, minion, agent, or all).")
        return [
            tool("clawban_list_boards",
                 "List every Clawban board: id, name, kind (personal or linear), linked Linear team/project, linked T3 "
                 + "project, mate thread, card counts per column, and a clawban:// deep link.",
                 [:]),
            tool("clawban_get_board",
                 "Get one board in full: its columns with their cards (id, title, Linear identifier, priority, column, "
                 + "agent status, PRs), the mate thread, and deep links.",
                 ["board": boardArg], required: ["board"]),
            tool("clawban_list_linear_teams",
                 "List the Linear teams the user can see (id, key, name). Needs Linear connected in Clawban's Settings.",
                 [:]),
            tool("clawban_list_linear_projects",
                 "List the projects of a Linear team (id, name, state).",
                 ["team": str("Team id, key (e.g. ENG) or name.")], required: ["team"]),
            tool("clawban_list_t3_projects",
                 "List T3 Code projects (repos) that boards can be linked to, so agents can be started on cards.",
                 [:]),
            tool("clawban_list_repos",
                 "List local repositories registered in Clawban for Rex boards (path, title, default branch, clove status).",
                 [:]),
            tool("clawban_create_board",
                 "Create a Clawban board. kind \"personal\" stays on this Mac; kind \"linear\" mirrors a Linear team, "
                 + "optionally limited to one project (existing via linear_project_id, or a new one via "
                 + "create_linear_project). Link a T3 project so agents can be started on cards. By default the calling "
                 + "T3 thread becomes the board's mate. Returns the board id and an Open in Clawban link.",
                 [
                    "name": str("Board name."),
                    "kind": enumStr(["personal", "linear"], "personal (local) or linear (two-way synced with Linear)."),
                    "linear_team": str("For kind linear: team id, key or name."),
                    "linear_project_id": str("For kind linear: limit the board to this existing Linear project."),
                    "create_linear_project": obj(["name": str("Project name."), "description": str("Project description.")],
                                                 required: ["name"],
                                                 "For kind linear: create a new Linear project in the team and limit the board to it."),
                    "t3_project": str("T3 Code project id or repo path (see clawban_list_t3_projects)."),
                    "runtime": enumStr(["t3", "rex"], "Agent runtime for this board: t3 (default) or rex."),
                    "repo": str("For runtime rex: registered local repository path or title (see clawban_list_repos)."),
                    "cli": enumStr(["claude", "codex", "agy"], "For runtime rex: default CLI provider."),
                    "model": str("For runtime rex: optional allowlisted model slug for the default CLI."),
                    "base_branch": str("Branch agent worktrees are cut from. Default main."),
                    "auto_move_cards": ["type": "boolean", "description": "Move cards as their agents progress. Default true."],
                    "move_to_review_on_finish": ["type": "boolean", "description":
                        "Move cards to In Review when an agent finishes without opening a PR (for review, triage or research boards). Default false."],
                    "models": modelsArg,
                    "mate_instructions": str("Standing instructions for this board's mate and minion."),
                    "start_mate": ["type": "boolean", "description":
                        "Start a dedicated mate and minion on the new board (requires t3_project; sets make_me_mate to false). Default false."],
                    "make_me_mate": ["type": "boolean", "description": "Make the calling T3 thread the board's mate. Default true (false when start_mate is true)."],
                    "mate_thread_id": str("T3 thread id to use as mate, if not the calling thread."),
                    "icon_emoji": str("Optional board icon: a single emoji character."),
                    "icon_image_url": str("Optional board icon: an https URL of a PNG, JPEG, GIF or WebP image (up to 5 MB)."),
                    "pr_labels": labelsArg,
                 ], required: ["name", "kind"]),
            tool("clawban_update_board",
                 "Update a board's settings: name, T3 project, base branch, auto-move toggles, per-role models, "
                 + "mate instructions, mate notifications, or auto-settle on Done. Only the fields given change.",
                 [
                    "board": boardArg,
                    "name": str("New board name."),
                    "t3_project": str("T3 Code project id, title or repo path (see clawban_list_t3_projects)."),
                    "base_branch": str("Branch agent worktrees are cut from."),
                    "auto_move_cards": ["type": "boolean", "description": "Move cards as their agents progress."],
                    "move_to_review_on_finish": ["type": "boolean", "description":
                        "Move cards to In Review when an agent finishes cleanly without opening a PR."],
                    "models": modelsArg,
                    "mate_instructions": str("Standing instructions for this board's mate and minion. Empty string clears them."),
                    "notify_mate": ["type": "boolean", "description": "Send agent updates to the board's mate/minion."],
                    "auto_settle_on_done": ["type": "boolean", "description": "Settle a card's T3 thread when it moves to Done."],
                 ], required: ["board"]),
            tool("clawban_start_mate",
                 "Start a dedicated mate and minion on a board linked to a T3 project, using the board's configured models "
                 + "(else Settings). If the board already has both a mate and a minion, returns them unchanged.",
                 ["board": boardArg], required: ["board"]),
            tool("clawban_add_cards",
                 "Add up to 50 cards to a board. On Linear boards each card becomes a Linear issue on the next sync "
                 + "(a few seconds). Cards go to the To Do column unless a column is given. " + CardBrief.guidance,
                 [
                    "board": boardArg,
                    "cards": ["type": "array", "maxItems": 50, "description": "Cards to add.",
                              "items": obj([
                                "title": str("Card title."),
                                "notes": str("The card's full brief in markdown, written for an agent that sees nothing else. "
                                             + CardBrief.sections),
                                "priority": priority,
                                "column": column,
                                "labels": ["type": "array", "items": ["type": "string"], "description": "Labels (local only)."],
                                "due_date": due,
                              ], required: ["title"], nil)],
                 ], required: ["board", "cards"]),
            tool("clawban_import_linear_issue",
                 "Import one existing Linear issue as a card. On a personal board the card keeps a link to the issue "
                 + "but never syncs (edits stay local; deleting it never touches Linear). On a Linear board of the "
                 + "issue's team (and project) it syncs like any other card and goes to the issue's status column; "
                 + "issues from another team or project are refused. If the issue is already on the board, nothing is "
                 + "added and the existing card is returned.",
                 [
                    "issue": str("Issue identifier like ENG-123, or a linear.app issue URL."),
                    "board": str("Board id or name. Default: the board open in the app."),
                    "column": str("Personal boards only: column name or role. Default To Do."),
                 ], required: ["issue"]),
            tool("clawban_import_t3_thread",
                 "Import a T3 Code thread as a card that tracks it (status, PRs, title). By default the card is "
                 + "hands-off (the user's own session: the mate must not act on it); pass `hands_off: false` to let "
                 + "the board's mate and minion manage the card and receive its updates. The thread is not renamed or "
                 + "messaged. Refused for a board's mate thread and for threads already on a card. "
                 + "Without `column` the card goes where the thread's state fits: running or needing input → In "
                 + "Progress, open PR → In Review, all PRs merged → Done, else To Do. On a Linear board the card "
                 + "becomes a Linear issue unless `create_linear_issue` is false (then it's local-only and never syncs).",
                 [
                    "thread": str("T3 thread id, or its app.t3.codes thread link."),
                    "board": str("Board id or name. Default: the board open in the app."),
                    "column": str("Column name or role. Default: by the thread's state."),
                    "hands_off": ["type": "boolean", "description":
                        "true (default): hands-off card (mate/minion leave it alone). false: mate/minion manage the card and hear its updates."],
                    "create_linear_issue": ["type": "boolean", "description":
                        "Linear boards only: create a Linear issue for the card. Default: the board's choice from the "
                        + "app's New/Import T3 Session sheets (on unless the user turned it off)."],
                 ], required: ["thread"]),
            tool("clawban_import_rex_session",
                 "Import an existing Rex session pane as a card that tracks it (always created with mate/minion excluded). "
                 + "Interactive callers only.",
                 [
                    "session_id": str("Rex session ID (session:...)."),
                    "block_id": str("Rex block ID (block:...) to track; optional if window_id is given."),
                    "window_id": str("Rex window ID (window:...); used to locate the focused block when block_id is omitted."),
                    "board": str("Board id or name. Default: the board open in the app."),
                    "column": str("Column name or role. Default: In Progress or To Do."),
                    "create_linear_issue": ["type": "boolean", "description": "Linear boards only: create a Linear issue for the card."],
                    "cli": enumStr(["claude", "codex", "agy"], "CLI running in the Rex pane. Default claude."),
                    "title": str("Optional card title override."),
                 ], required: ["session_id"]),
            tool("clawban_update_card",
                 "Edit a card: title, notes, priority, due date, labels, auto-move, parent, or move it to another column. Only the fields "
                 + "given change. `parent` makes it a subtask of another card (see clawban_get_board's `parent` and `subtasks`); "
                 + "refused for cards synced with Linear, whose parent is the issue's parent in Linear. Refused on hands-off cards (the user handles those).",
                 [
                    "card": cardArg,
                    "board": str("Optional board (id or name) to narrow the card lookup."),
                    "title": str("New title."),
                    "notes": str("New notes (replaces the old ones)."),
                    "priority": priority,
                    "column": column,
                    "due_date": due,
                    "labels": ["type": "array", "items": ["type": "string"], "description": "Replace the labels."],
                    "auto_move": ["type": "boolean", "description":
                        "false: the card never moves with its agent (In Progress / In Review / Done). true: it follows "
                        + "the board's \"Move cards as agents progress\" again."],
                    "parent": str("Make this card a subtask of another card on the board: its id, Linear identifier or title. "
                                  + "An identifier with no card on the board is remembered by name. An empty string clears the parent. "
                                  + "Not for cards synced with Linear."),
                 ], required: ["card"]),
            tool("clawban_start_agent",
                 "Start a T3 Code agent on a card: a new thread (in its own git worktree unless the board works in the project folder), with the card's title and notes "
                 + "as the prompt. The card then tracks the thread's status and PRs. The agent runs in the card's own T3 project "
                 + "(set with `project`), else the board's; one of them is required. Refused on hands-off cards, and on a "
                 + "parent card (one with subtasks on the board: work happens on the subtasks) unless `parent_ok` is true.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup."),
                  "instructions": str("Extra instructions appended to the prompt."),
                  "worktree": ["type": "boolean", "description":
                    "false: work in the project folder itself instead of a new worktree. Default: the board's setting. "
                    + "Folders that aren't git repos always use the folder."],
                  "parent_ok": ["type": "boolean", "description":
                    "true: start an agent on a card that has subtasks anyway (normally the agents run on the subtasks)."],
                  "project": str("Optional T3 project for this card (id or title, see clawban_list_t3_projects). "
                                 + "Saved on the card; overrides the board's project."),
                  "model": str("Optional model for this agent: an id or name as T3 Code lists it (e.g. claude-opus-5-5), or an allowlisted slug on Rex. Leave it out "
                               + "to use the model the user set in Clawban; pass it only when the user or their instructions ask for one. "
                               + "An unknown model starts nothing and returns the available ones."),
                  "cli": enumStr(["claude", "codex", "agy"], "For Rex boards: optional CLI provider override."),
                  "provider": str("Optional T3 provider instance id (e.g. claudeAgent), when several offer `model`.")],
                 required: ["card"]),
            tool("clawban_board_status",
                 "Compact progress report for a board: cards per column, running agents, agents waiting on the user, "
                 + "open and merged PRs, failed agents, blocked and overdue cards. Hands-off cards (the user handles them) are listed separately without agent details. The mate's main tool: follow up "
                 + "with clawban_read_agent (an agent's status, PRs, recent messages and questions to the user), "
                 + "clawban_send_to_agent (steer a card's agent), clawban_answer_agent (pass on the user's answer to an "
                 + "agent's question), clawban_settle_thread and clawban_detach_agent.",
                 ["board": boardArg], required: ["board"]),
            tool("clawban_show_board",
                 "Draw the board as a page the user can see in this thread from any device with T3 Code (their phone, another "
                 + "computer): what needs them, columns and cards, agents, PRs. Use it whenever the user asks to see the board. "
                 + "Clawban writes the page to a file; show it by passing the returned path, title and height to T3's "
                 + "`html_render`. A snapshot: call it again for a fresh one. To read the board yourself, use clawban_board_status.",
                 ["board": boardArg]),
            tool("clawban_set_mate",
                 "Set (or clear) the thread/pane that coordinates a board. Without thread_id on T3, the calling thread is used; "
                 + "on Rex boards, spawns a Rex mate pane (optional cli and model). Interactive callers only. "
                 + "The mate gets short [Clawban] messages when a card's agent needs input, opens or merges a PR, "
                 + "finishes or fails (the user can turn this off in Board Settings). Follow up with "
                 + "clawban_send_to_agent (never to answer an agent's question to the user: ask the user, then "
                 + "clawban_answer_agent) and read more with clawban_read_agent.",
                 ["board": boardArg,
                  "thread_id": str("T3 thread id. Omit to use the calling thread."),
                  "cli": enumStr(["claude", "codex", "agy"], "For Rex boards: CLI provider override."),
                  "model": str("For Rex boards: optional allowlisted model slug."),
                  "clear": ["type": "boolean", "description": "Remove the board's mate instead."]],
                 required: ["board"]),
            tool("clawban_open",
                 "Bring the Clawban app to the front on a board or card. Returns the deep link.",
                 ["board": boardArg, "card": cardArg]),
            tool("clawban_create_due_today_board",
                 "Build today's board from the open Linear tickets assigned to the user that are due today: a personal "
                 + "board (not tied to a Linear project) with a card per ticket, most urgent first. If today's board "
                 + "exists, adds any newly due tickets. Optionally gives its mate standing instructions (how to "
                 + "triage and run the day) and starts the mate. Needs Linear connected in Clawban's Settings.",
                 ["include_overdue": ["type": "boolean", "description": "Also include open tickets due before today."],
                  "instructions": str("Standing instructions for this board's mate. Defaults to the user's saved "
                                      + "Due Today instructions."),
                  "runtime": enumStr(["t3", "rex"], "Optional runtime for a new board: t3 or rex."),
                  "repo": str("For runtime rex: registered local repository path or title (see clawban_list_repos)."),
                  "cli": enumStr(["claude", "codex", "agy"], "For runtime rex: default CLI provider."),
                  "model": str("For runtime rex: optional allowlisted model slug."),
                  "start_mate": ["type": "boolean", "description": "Start a mate on a new board (needs a linked "
                                   + "T3 project, inherited from the last Due Today or Misc board). Default true when "
                                   + "there are instructions."]]),
            tool("clawban_notify_user",
                 "Send the user a macOS notification so they know you need them. Use it whenever you're unsure and "
                 + "would be guessing: an unclear request, a choice between approaches, something costly or hard to "
                 + "undo, or before replying to an agent in a way that's the user's call (kind `question` or "
                 + "`reply_to_agent`). Keep the message to the question itself, then ask it with your built-in question "
                 + "tool (`AskUserQuestion`, or `request_user_input` on Codex): Clawban shows its options in the mate "
                 + "chat as a picker, with a field for the user's own answer. Without that tool, put the options and "
                 + "the one you'd pick in the message so they can answer in a word. Use kind `update` when you finish a chunk of work they asked for or get blocked. Clawban already "
                 + "notifies them when an agent needs input and when a PR is green and ready, so don't repeat those. It is "
                 + "how you ask; a question left only in your thread goes unseen. Clicking it opens the card, or this "
                 + "board's mate chat. Keep the title short and the message to one or two sentences that stand on "
                 + "their own.",
                 ["kind": enumStr(["question", "reply_to_agent", "update"],
                                  "question: you need an answer from the user. reply_to_agent: you want the user's "
                                  + "go-ahead or wording before you answer an agent. update: FYI. Default question."),
                  "message": str("What you need or want to tell the user."),
                  "title": str("Optional short title; defaults from the kind."),
                  "card": cardArg,
                  "board": boardArg],
                 required: ["message"]),
            tool("clawban_tell_mate",
                 "Minion only: put an item in the user's Inbox (a tray in the board's mate panel): a decision for them "
                 + "(`decision`), something they must do (`action`), or something worth knowing such as a finished chunk "
                 + "of work or a blocker (`fyi`). One item per decision. Write for someone switching in cold: a plain one-line "
                 + "`summary` (under about 80 characters, no [decision] tag, no ticket recital), a `message` of at most "
                 + "four short lines (what happened, what you need, your pick and why; commands only if the user must "
                 + "run them), and for a decision the `options` and your `pick`, so the user can answer in one click. Decisions and actions also notify the "
                 + "user. Their answer comes back to you as a `[User] Re: <summary> — <answer>` message; carry on with "
                 + "other work meanwhile. Skip routine progress: that goes on the canvas.",
                 ["message": str("A plain-text version in one or two lines (it's what the mate and notifications read)."),
                  "sketch": ["type": "object",
                             "description": "Preferred over `html`: draw the item as a napkin sketch. Same spec as "
                                 + "`clawban_sketch` ({title?, blocks:[flow|compare|steps|note]}): e.g. one `compare` block with a "
                                 + "column per option and a verdict on your pick, or a small `flow`. Keep it tiny.",
                             "additionalProperties": true],
                  "html": str("Fallback when a sketch can't say it: the item as a small, dead-simple HTML page (or fragment) the inbox shows inline. "
                              + "What it's about, what happened, what you need, the options as side-by-side cards with your "
                              + "pick highlighted; at most about 120 words; self-contained (no scripts, no network, no "
                              + "external images). The user's theme (light or dark) is applied, so never hardcode text or background colors: use <div class=\"card\">, "
                              + "<div class=\"grid\"> for side-by-side cards, <span class=\"badge ok|warn|bad|blue\">, "
                              + "<h3>, <p>, <code>, class=\"dim\". Commands go in a collapsed <details>."),
                  "summary": str("One line the inbox shows (about 120 characters). Defaults to the message's first sentence."),
                  "kind": enumStr(["decision", "action", "fyi"],
                                  "decision: the user picks between options. action: the user must do something. fyi: "
                                  + "worth knowing, nothing to answer. Default decision."),
                  "card": cardArg,
                  "options": ["type": "array",
                              "items": ["type": "object",
                                        "properties": ["label": ["type": "string", "description": "A short answer the user can click."],
                                                       "detail": ["type": "string", "description": "What it means, in a sentence."]],
                                        "required": ["label"]],
                              "description": "For a decision: the choices, at most about five."],
                  "pick": ["type": ["integer", "string"],
                           "description": "The option you'd pick: its 0-based index or its label."],
                  "board": boardArg],
                 required: ["message"]),
            tool("clawban_inbox",
                 "A board's Inbox: what its minion brought to the user (id, kind, summary, detail, card, options, pick, "
                 + "age). Open items by default; resolved ones too (with the answer) when include_resolved is true. Both the "
                 + "mate and the minion read it: the minion before sending an item (don't duplicate or re-ask), the mate "
                 + "to triage.",
                 ["board": boardArg,
                  "include_resolved": ["type": "boolean", "description": "Also list resolved items, newest first."]]),
            tool("clawban_inbox_resolve",
                 "Minion: withdraw one of your own items that no longer needs the user (silently; `answer` is the reason). "
                 + "Mate: resolve an Inbox item once the user has decided in chat, or when you settled it yourself: Clawban passes their answer to the minion "
                 + "(as `[User] Re: <summary> — <answer>`) and clears the item. Without answer the item is dismissed "
                 + "(the minion hears \"dismissed\" for decisions and actions).",
                 ["item": str("The item's id (ib-…)."),
                  "answer": str("The user's answer, in their words or the option they chose; or yours when by is mate."),
                  "hold": ["type": "boolean", "description": "Mate: you're raising this item with the user in chat yourself "
                           + "(or they're discussing it with you). Moves it out of their inbox count and notifications without "
                           + "resolving it or telling the minion; resolve it for real once they've decided."],
                  "by": enumStr(["user", "mate"], "user (default): the user decided in chat. mate: you settled it "
                                + "yourself while triaging the Inbox; the minion is told it was you, not the user.")],
                 required: ["item"]),
            tool("clawban_tell_minion",
                 "Mate only: send the board's minion (the thread running the board day to day) the user's direction or "
                 + "an answer to its question: what to work on, priorities, a decision. It does the work and reports back "
                 + "with [Minion] messages only when the user needs to know.",
                 ["message": str("What the minion should do or know."), "board": boardArg],
                 required: ["message"]),
            tool("clawban_watch_pr",
                 "Mate or minion: have Clawban watch a GitHub PR and message you (\"[Clawban] Watched PR update\") when it "
                 + "changes in a way that matters: approved or changes requested, checks passing or failing, merge conflicts, "
                 + "merge queue, ready to merge, merged or closed. Changes are told once they settle, and a message for the "
                 + "mate waits until its chat is quiet. Works for any PR, on a card or not. Use it whenever you tell the user "
                 + "you'll report back on a PR, instead of promising to check later. Watching ends when the PR merges or "
                 + "closes, after 14 days, or with stop: true. Without `pr`, lists the PRs you watch.",
                 ["pr": str("The PR: its GitHub URL, owner/repo#123, or a number (with `repo`, or when one card on the board has that PR)."),
                  "repo": str("owner/repo, when `pr` is a bare number."),
                  "why": str("One line on what you promised, e.g. \"tell the user when it's ready to merge\"."),
                  "stop": ["type": "boolean", "description": "Stop watching this PR."],
                  "board": boardArg]),
            tool("clawban_start_mission",
                 "Mate only: propose a mission to the user, for a job big enough that you'd lose track of it (many "
                 + "cards, many decisions). A mission is a goal on this board that you plan with the user first and build "
                 + "after. Nothing starts: the user sees a card in the chat with Start planning and Not now, and you get a "
                 + "[Clawban] message with what they chose. Don't propose one for a small job, or one the user said not now to.",
                 ["goal": str("One sentence: what done looks like."),
                  "title": str("A short name, a few words. Defaults to the first words of the goal."),
                  "autonomy": ["type": "string", "enum": ["pause_each_stage", "run_to_end"],
                               "description": "How much you do before stopping for the user. Default pause_each_stage."],
                  "milestone": str("A Linear milestone or project this follows, by name."),
                  "board": boardArg],
                 required: ["goal"]),
            tool("clawban_mission_ask",
                 "Mate only: ask the user ONE decision for a mission in its Plan phase, or in Build when the build shows the plan is "
                 + "wrong (stop that card first; the mission shows Plan again until they answer). It shows in the chat as a card with "
                 + "your options as buttons and a box to reply in their own words; their answer comes back as a "
                 + "[Clawban] message \"Decision D<n>\" and is saved with that number. Give background and a concrete "
                 + "example in `context`, and 2-4 options. Ask one at a time; don't carry on with a guess.",
                 ["question": str("The decision, as one question."),
                  "context": str("Why it matters, with a real example."),
                  "options": ["type": "array", "items": ["type": "string"], "description": "2-4 likely answers."],
                  "blocks": str("The card or stage this holds up, if any."),
                  "mission": str("The mission (id or name). Default: the live one."),
                  "board": boardArg],
                 required: ["question"]),
            tool("clawban_update_mission",
                 "Mate only: keep a mission's record current. `agent_defaults` is everything you had to assume and the user "
                 + "hasn't decided (replaces the list: send it whole; an item you've asked about and got a decision on "
                 + "comes off it). `notes` is your working notes for resuming (replaces them). `add_cards` / `remove_cards` "
                 + "attach cards the board already has to the mission (a card belongs to at most one mission). Without "
                 + "arguments, returns the mission: goal, phase, numbered decisions, defaults, questions, notes.",
                 ["mission": str("The mission (id or name). Default: the live one."),
                  "goal": str("A corrected goal."),
                  "title": str("A corrected short name."),
                  "notes": str("Your notes on where the mission stands, for resuming after a switch."),
                  "agent_defaults": ["type": "array", "items": ["type": "string"]],
                  "add_cards": ["type": "array", "items": ["type": "string"], "description": "Card ids, Linear identifiers or titles."],
                  "remove_cards": ["type": "array", "items": ["type": "string"]],
                  "board": boardArg]),
            tool("clawban_submit_plan",
                 "Mate only: submit a mission's plan for approval once its decisions are in. Each stage becomes one card and one "
                 + "PR, but only when the user approves: until then nothing is created. Clawban asks the board's minion to vet "
                 + "the plan (without a minion, you vet it yourself with clawban_review_plan), and the user sees an approve card "
                 + "with the stages and the verdict. Resubmitting replaces the stages and clears the old verdict. Write each "
                 + "brief as a full card brief: " + CardBrief.missionSections,
                 ["summary": str("The plan in a few sentences: the approach and the order, citing decisions (D1, D2...)."),
                  "stages": ["type": "array", "description": "In build order, 1-\(Missions.maxStages). Each is one card and one PR.",
                             "items": ["type": "object", "properties": ["title": str("Card title."), "brief": str("The card's notes.")],
                                       "required": ["title", "brief"]]],
                  "agent_defaults": ["type": "array", "items": ["type": "string"],
                                     "description": "What you still assume (replaces the list). The user sees these before approving."],
                  "mission": str("The mission (id or name). Default: the live one."),
                  "board": boardArg],
                 required: ["summary", "stages"]),
            tool("clawban_stage_proof",
                 "Mate only, in a mission's Build phase: record the proof for a stage, what was shown working in the running app "
                 + "before its PR (the steps run, what was seen, and a screenshot path). Clawban records it on its own from a "
                 + "PR description's `## Proof` section; call this for a stage whose PR has none. Clawban tells "
                 + "you when a stage's PR is up and the user sees on the Build card whether proof is missing. Recording again "
                 + "replaces the earlier proof, including one taken from the PR. Green tests alone are not proof.",
                 ["stage": str("The stage: S1, S2, ... Or pass `card`."),
                  "card": str("The stage's card (id, Linear identifier or title)."),
                  "proof": str("What was shown working in the running app: numbered steps, what you saw, the screenshot path."),
                  "mission": str("The mission (id or name). Default: the live one."),
                  "board": boardArg],
                 required: ["proof"]),
            tool("clawban_review_plan",
                 "The vet pass on a submitted mission plan, by the board's minion (or the mate when there's no minion). Call it "
                 + "with only `mission` to read the whole plan: goal, decisions, assumptions, every stage's brief. Then call it "
                 + "once with your verdict. The user sees it on the approve card and the mate hears it.",
                 ["verdict": ["type": "string", "enum": ["pass", "needs_work", "blocked"],
                              "description": "blocked: it would build the wrong thing or break something. needs_work: fixable gaps."],
                  "summary": str("One line: the verdict's reason."),
                  "findings": ["type": "array", "items": ["type": "string"],
                               "description": "Each one sentence, naming the stage (S1, S2...)."],
                  "mission": str("The mission (id or name). Default: the live one."),
                  "board": boardArg]),
            tool("clawban_check_result",
                 "A mission's closing checks, by the board's minion (or the mate when there's no minion). Clawban asks for them "
                 + "once every stage is merged: a performance sweep and a bug sweep. They are checks, not PRs: change no code, "
                 + "and never open, merge or push anything. Call it with only `mission` to read everything the sweeps need "
                 + "(stages, cards, PRs, proof, decisions). Then call it once per check with `check`, `result` (pass or fail), "
                 + "a one-line `summary` and `findings`. The user sees each result on the Checks card; the mate hears a failure "
                 + "and proposes fixes. The mission is done when both pass.",
                 ["check": enumStr(["performance", "bugs"], "Which sweep: performance (regressions, measured where possible) or bugs (every PR's diff read together, tests run)."),
                  "result": enumStr(["pass", "fail"], "fail only for something that should be fixed before the mission is called done."),
                  "summary": str("One line: why it passed or failed, with numbers if you have them."),
                  "findings": ["type": "array", "items": ["type": "string"],
                               "description": "Each one sentence, naming the stage (S1, S2...) and the file or the number."],
                  "mission": str("The mission (id or name). Default: the live one."),
                  "board": boardArg]),
            tool("clawban_delete_board",
                 "Delete a personal board and its cards from Clawban. Only for boards the user asked to delete. "
                 + "Linear boards can't be deleted here (the user can remove them in the app). confirm_name must "
                 + "repeat the board's exact name.",
                 ["board": boardArg, "confirm_name": str("The board's exact name, as a safety check.")],
                 required: ["board", "confirm_name"]),
            tool("clawban_set_board_icon",
                 "Set a board's icon in the sidebar: an emoji, an image (PNG, JPEG, GIF or WebP up to 5 MB; GIFs "
                 + "animate), or clear it to go back to the default symbol. Pass exactly one of emoji, image_url, "
                 + "image_path or clear. Slack emoji sites like slackmojis.com give direct image URLs (right-click "
                 + "the emoji and copy the image address).",
                 [
                    "board": boardArg,
                    "board_id": str("Same as board; either works."),
                    "emoji": str("A single emoji character, e.g. 🚀."),
                    "image_url": str("https URL of the image."),
                    "image_path": str("Absolute path of a local image file."),
                    "clear": ["type": "boolean", "description": "Remove the custom icon."],
                 ]),
            tool("clawban_set_pr_labels",
                 "Set the GitHub labels Clawban adds to every PR that agents open for the board's cards (e.g. "
                 + "security-audit, ai-generated). Each PR is labelled once, when Clawban first sees it; the labels must "
                 + "already exist in the repo (Clawban doesn't create them). An empty list turns labelling off.",
                 ["board": boardArg, "labels": labelsArg], required: ["board", "labels"]),
            tool("clawban_canvas_publish",
                 CanvasGuide.publishDescription,
                 ["board": boardArg,
                  "id": str("Update this canvas (same id: the view reloads and the version goes up). Omit to make a new one."),
                  "title": str("A short title, shown on the canvas's tab."),
                  "description": CanvasGuide.descriptionArg,
                  "favorite": CanvasGuide.favoriteArg,
                  "mission": str("Make this the mission's canvas (mission id or name): its high-level plan. The mission "
                                 + "panel in the chat links to it."),
                  "html": str("The page: a complete HTML document or just the body's markup, with inline <style> and <script>."),
                  "data": ["type": "object",
                           "description": "Named Grafana queries the page can run with clawban.query(name, {range}). Each: "
                               + "{datasource: uid or name, expr: PromQL | sql: one ClickHouse SELECT, legend?: series name or {{label}} template}. "
                               + "At most 20.",
                           "additionalProperties": ["type": "object"]]],
                 required: ["html"]),
            tool("clawban_sketch",
                 SketchGuide.description,
                 ["board": boardArg,
                  "id": str("Update this canvas instead of making a new one (the board's sketch canvas: reuse its id)."),
                  "title": str("Headline on the sketch, also the canvas tab's title."),
                  "subtitle": str("One line under the title."),
                  "description": CanvasGuide.descriptionArg,
                  "favorite": CanvasGuide.favoriteArg,
                  "blocks": SketchGuide.blocksSchema],
                 required: ["blocks"]),
            tool("clawban_canvas_get",
                 "Read one of the board's canvases: its title, description, version and the HTML it was published from, to edit and "
                 + "publish again. Without id: the board's most recently updated canvas.",
                 ["board": boardArg, "id": str("Canvas id.")]),
            tool("clawban_canvas_list",
                 "The canvases the mate has drawn for a board, favorites first, then newest first (id, title, "
                 + "description, favorite, version, updated).",
                 ["board": boardArg]),
            tool("clawban_canvas_delete",
                 "Delete one of a board's canvases (only when the user asks).",
                 ["board": boardArg, "id": str("Canvas id.")], required: ["id"]),
            tool("clawban_grafana_datasources",
                 "List the Grafana datasources a canvas can query (uid, name, type). Needs Grafana set up in Clawban's "
                 + "Settings. Only Prometheus and ClickHouse datasources are allowed.",
                 [:]),
            tool("clawban_grafana_query",
                 "Run one Grafana query now and return its columns, row count and first rows, to check a query before "
                 + "putting it in a canvas's `data`. PromQL for Prometheus (`expr`), one SELECT for ClickHouse (`sql`).",
                 ["datasource": str("Datasource uid or name."), "expr": str("PromQL."), "sql": str("ClickHouse SELECT."),
                  "legend": str("Series name or {{label}} template."),
                  "range": str("Time range: 15m, 1h, 6h, 1d, 7d… Default 1h.")],
                 required: ["datasource"]),
            tool("clawban_get_canvases",
                 "The Vitalize canvases linked to a board: its tracking pages (id, title, link). A linked canvas is the "
                 + "board's living status page: read it with Vitalize's canvas__get {id}, and keep it current with "
                 + "canvas__publish {id, ...} (same id: the link stays and the version goes up). Without board, the "
                 + "calling agent's own board (or the board it is mate of) is used.",
                 ["board": boardArg]),
            tool("clawban_link_canvas",
                 "Link a Vitalize canvas to a board, so it shows on the board, in the mate's and agents' prompts and "
                 + "behind the board's Canvas button. Pass the canvas link (https://studio.vitalize.build/c/<id>) or its "
                 + "id, e.g. from canvas__publish. Linking one that's already linked just updates its title. Without "
                 + "board, the calling agent's own board is used.",
                 ["board": boardArg, "canvas": str("Canvas link or id."),
                  "title": str("The canvas's title (from canvas__get / canvas__publish). Optional.")],
                 required: ["canvas"]),
            tool("clawban_unlink_canvas",
                 "Unlink a canvas from a board. The canvas itself is left alone.",
                 ["board": boardArg, "canvas": str("Canvas link or id.")], required: ["canvas"]),
            tool("clawban_send_to_agent",
                 "Send a message to the T3 agent working on a card: give feedback or ask for changes. Refused while the "
                 + "agent waits on the user's answer to its question: ask the user, then pass their answer on with "
                 + "clawban_answer_agent. Errors if the card has no agent. Refused on hands-off cards.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup."),
                  "message": str("The message to send to the agent's thread."),
                  "deliver": enumStr(["queue", "now"], "queue (default): the message waits for the agent's current turn "
                                     + "to end, then becomes its next turn. now: it steers the running turn right away, like "
                                     + "\"Send now\" in T3. Use now only when waiting would do harm: the agent is about to "
                                     + "do something that must not happen (publish, push, merge, delete) or is heading the "
                                     + "wrong way and every minute costs work. Otherwise queue.")],
                 required: ["card", "message"]),
            tool("clawban_read_agent",
                 "Read the T3 agent on a card: status, whether it needs input, branch, PRs, and its last messages "
                 + "(role and text, each cut to about 2,000 characters). When it asked the user something, "
                 + "`pending_questions` has each question's id, text and options (answer with clawban_answer_agent once "
                 + "the user has), and `other_requests` lists approvals and secrets it waits on (the user answers those "
                 + "with the card's Answer button in Clawban). Refused on hands-off cards.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup."),
                  "messages": ["type": "integer", "minimum": 1, "maximum": 50,
                               "description": "How many recent messages to return. Default 10, at most 50."]],
                 required: ["card"]),
            tool("clawban_answer_agent",
                 "Pass the user's answer to a question a card's agent asked them (`pending_questions` in "
                 + "clawban_read_agent). Only ever the user's own answer: put the agent's questions and options to them "
                 + "with your question tool first, then send exactly what they picked or typed. Never pick an answer "
                 + "yourself. Approvals and secrets can't be answered here; the user answers those with the card's Answer "
                 + "button in Clawban. Refused for the minion and on hands-off cards.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup."),
                  "answers": ["type": "object",
                              "description": "Question id (from pending_questions) to the user's answer: an option's label "
                                  + "or their own words, or a list of labels for a multi-select question. Every question "
                                  + "of the request needs an answer.",
                              "additionalProperties": ["anyOf": [["type": "string"],
                                                                 ["type": "array", "items": ["type": "string"]]]]]],
                 required: ["card", "answers"]),
            tool("clawban_detach_agent",
                 "Stop tracking a card's T3 agent in Clawban. The thread itself keeps going in T3 Code (Clawban can't "
                 + "stop threads); a new agent can then be started on the card. Refused on hands-off cards.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup.")],
                 required: ["card"]),
            tool("clawban_settle_thread",
                 "Settle a card's T3 thread: mark it done in T3 Code so it leaves the active thread list (the same as "
                 + "Settle in T3). Use it once the card's work is finished, e.g. its PRs merged. Pass settled: false to "
                 + "unsettle. Refused while the agent is still running, and on hands-off cards.",
                 ["card": cardArg, "board": str("Optional board to narrow the card lookup."),
                  "settled": ["type": "boolean", "description": "true (default) settles; false unsettles."]],
                 required: ["card"]),
        ]
    }

    private static func tool(_ name: String, _ description: String, _ props: [String: Any],
                             required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": obj(props, required: required, nil)]
    }

    private static func obj(_ props: [String: Any], required: [String], _ description: String?) -> [String: Any] {
        var o: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { o["required"] = required }
        if let description { o["description"] = description }
        return o
    }

    private static func str(_ description: String) -> [String: Any] { ["type": "string", "description": description] }

    private static func enumStr(_ values: [String], _ description: String) -> [String: Any] {
        ["type": "string", "enum": values, "description": description]
    }

    // MARK: Lookup

    func resolveBoard(_ value: Any?, caller: ResolvedCaller? = nil) throws -> Board {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ToolError("Missing `board`. Pass a board id or name (see clawban_list_boards).")
        }
        if let url = URL(string: raw), let link = DeepLink(url: url) {
            switch link {
            case .board(let id), .mate(let id), .inbox(let id): if let b = store.board(id) { return b }
            case .card(let id): if let c = store.card(id), let b = store.board(c.boardID) { return b }
            }
        }
        if let id = UUID(uuidString: raw), let b = store.board(id) { return b }
        let boards: [Board]
        if let caller, caller.enforcesStrictAllowlist, let bid = caller.boardID {
            boards = store.boards.filter { $0.id == bid }
        } else {
            boards = store.boards
        }
        let exact = boards.filter { $0.name.compare(raw, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 { throw ToolError("Several boards are named \"\(raw)\". Use the board id: \(exact.map(\.id.uuidString).joined(separator: ", "))") }
        let partial = boards.filter { $0.name.localizedCaseInsensitiveContains(raw) }
        if partial.count == 1 { return partial[0] }
        if caller?.enforcesStrictAllowlist == true {
            throw ToolError("Access denied or board \"\(raw)\" not found in caller's scope.")
        }
        let names = boards.map { "\"\($0.name)\"" }.joined(separator: ", ")
        if partial.count > 1 { throw ToolError("\"\(raw)\" matches several boards: \(partial.map { "\"\($0.name)\"" }.joined(separator: ", ")). Be more specific.") }
        throw ToolError("No board \"\(raw)\". Boards: \(names.isEmpty ? "none" : names).")
    }

    func resolveCard(_ value: Any?, board: Board? = nil) throws -> Card {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ToolError("Missing `card`. Pass a card id, Linear identifier (ENG-12), exact title, or a GitHub PR/branch URL.")
        }
        let pool = store.data.cards.filter { !$0.pendingArchive && (board == nil || $0.boardID == board!.id) }
        if let url = URL(string: raw), case .card(let id)? = DeepLink(url: url), let c = pool.first(where: { $0.id == id }) { return c }
        if let id = UUID(uuidString: raw), let c = pool.first(where: { $0.id == id }) { return c }
        if let c = pool.first(where: { $0.linearIssue?.identifier.caseInsensitiveCompare(raw) == .orderedSame }) { return c }
        if let ref = GitHubRef.parse(raw) {
            let found = pool.filter { ref.matches($0) }
            if found.count == 1 { return found[0] }
            if found.count > 1 {
                throw ToolError("Several cards have an agent on \(ref.description): "
                                + "\(found.map { "\"\($0.title)\" (\($0.id.uuidString))" }.joined(separator: ", ")). Use the card id.")
            }
            // Not a GitHub thing any agent owns; a card could still be titled with it, so fall through.
        }
        let titled = pool.filter { $0.title.caseInsensitiveCompare(raw) == .orderedSame }
        if titled.count == 1 { return titled[0] }
        if titled.count > 1 {
            throw ToolError("Several cards are titled \"\(raw)\". Use the card id: \(titled.map(\.id.uuidString).joined(separator: ", "))")
        }
        let hint = GitHubRef.parse(raw) != nil ? " No card's agent has opened that PR or branch (only PRs Clawban has seen on an agent are searched)." : ""
        throw ToolError("No card \"\(raw)\"\(board.map { " on board \"\($0.name)\"" } ?? ""). Use clawban_get_board to see card ids.\(hint)")
    }

    static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func resolveColumn(_ value: Any?, board: Board) throws -> BoardColumn {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            if let c = board.column(for: .todo) ?? board.column(for: .backlog) ?? board.columns.first(where: { !$0.hidden }) {
                return c
            }
            throw ToolError("Board \"\(board.name)\" has no columns yet\(board.isLinear ? " (Linear sync hasn't run; check the Linear connection in Settings)" : "").")
        }
        let n = Self.normalize(raw)
        if let id = UUID(uuidString: raw), let c = board.columns.first(where: { $0.id == id }) { return c }
        if let c = board.columns.first(where: { Self.normalize($0.name) == n }) { return c }
        let aliases: [String: ColumnRole] = ["doing": .inProgress, "wip": .inProgress, "started": .inProgress,
                                             "inreview": .review, "unstarted": .todo, "completed": .done,
                                             "cancelled": .canceled]
        let role = ColumnRole.allCases.first { Self.normalize($0.rawValue) == n || Self.normalize($0.label) == n } ?? aliases[n]
        if let role, let c = board.column(for: role) { return c }
        throw ToolError("No column \"\(raw)\" on \"\(board.name)\". Columns: \(board.columns.filter { !$0.hidden }.map(\.name).joined(separator: ", ")).")
    }

    static func parsePriority(_ value: Any?) throws -> Priority? {
        if value == nil || value is NSNull { return nil }
        if let i = value as? Int, let p = Priority(rawValue: i) { return p }
        guard let s = value as? String else { throw ToolError("priority must be urgent, high, medium, low or none.") }
        switch normalize(s) {
        case "urgent": return .urgent
        case "high": return .high
        case "medium", "normal": return .medium
        case "low": return .low
        case "none", "nopriority", "": return Priority.none
        default: throw ToolError("Unknown priority \"\(s)\". Use urgent, high, medium, low or none.")
        }
    }

    /// nil: not given. .some(nil): clear.
    static func parseDue(_ value: Any?) throws -> Date?? {
        guard let value, !(value is NSNull) else { return nil }
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespaces) else { throw ToolError("due_date must be yyyy-mm-dd.") }
        if s.isEmpty { return .some(nil) }
        guard let d = LinearDates.fromDay(s) else { throw ToolError("due_date \"\(s)\" isn't yyyy-mm-dd.") }
        return .some(d)
    }

    // MARK: Presentation

    private func columnName(_ card: Card, _ board: Board) -> String {
        board.columns.first { $0.id == card.columnID }?.name ?? "?"
    }

    /// The parent and subtask links of `board`'s cards. Compute it once per call that lists many cards.
    func relations(on board: Board) -> [UUID: CardRelations] {
        Subtasks.relations(cards: store.data.cards, board: board)
    }

    /// Where a card sits among its parent and subtasks: `parent` and `subtasks` entries for `cardInfo`.
    private func relationInfo(_ r: CardRelations, board: Board) -> [String: Any] {
        var d: [String: Any] = [:]
        if let p = r.parent {
            var pd: [String: Any] = ["on_board": p.cardID != nil]
            if let id = p.identifier { pd["identifier"] = id }
            if let t = p.title { pd["title"] = t }
            if let id = p.cardID {
                pd["id"] = id.uuidString
                if let card = store.card(id) { pd["column"] = columnName(card, board) }
            }
            d["parent"] = pd
        }
        if r.hasChildren {
            let children = r.children.compactMap { store.card($0) }.map { k -> [String: Any] in
                var kd: [String: Any] = ["id": k.id.uuidString, "title": k.title, "column": columnName(k, board)]
                if let l = k.linearIssue { kd["identifier"] = l.identifier }
                if k.isHandsOff { kd["hands_off"] = true } else if let a = k.agent { kd["agent_status"] = a.status.rawValue }
                return kd
            }
            d["subtasks"] = [
                "summary": r.rollup.summary, "total": r.rollup.total, "done": r.rollup.done,
                "in_progress": r.rollup.inProgress, "canceled": r.rollup.canceled, "children": children,
                "note": Self.parentNote,
            ] as [String: Any]
        }
        return d
    }

    /// A card's Linear issue as the mate reads it. `assignee` is who the issue is assigned to in Linear, and
    /// `is_you` says whether that's the user; "unassigned" when Linear has no assignee.
    static func linearInfo(_ l: CardLinear) -> [String: Any] {
        var d: [String: Any] = ["identifier": l.identifier, "url": l.url]
        if let a = l.assignee { d["assignee"] = ["name": a.name, "is_you": a.isYou] as [String: Any] }
        else { d["assignee"] = "unassigned" }
        return d
    }

    static let parentNote = "This card is a parent: the work happens on its subtasks and its column follows them. "
        + "Don't start an agent on it (start them on the subtasks); the mate moves it as they progress."

    func cardInfo(_ c: Card, board: Board, includeNotes: Bool = true, relations: [UUID: CardRelations]? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "id": c.id.uuidString, "title": c.title, "column": columnName(c, board),
            "priority": c.priority == .none ? "none" : c.priority.label.lowercased(),
            "link": DeepLink.card(c.id).string,
        ]
        if let l = c.linear { d["linear"] = Self.linearInfo(l) }
        else if board.isLinear && c.isLocalOnly { d["local_only"] = true }
        else if board.isLinear { d["linear"] = "pending sync" }
        if c.linear == nil, let l = c.importedFrom {
            d["imported_from"] = Self.linearInfo(l).merging(["syncs": false]) { $1 }
        }
        if !c.labels.isEmpty { d["labels"] = c.labels }
        // Only when the card's PR labels differ from the board's.
        if c.prLabelOverride != nil || c.prLabels?.isEmpty == false { d["pr_labels"] = c.agentPRLabels(on: board) }
        if let due = LinearDates.day(c.dueDate) { d["due_date"] = due }
        if includeNotes, !c.notes.isEmpty { d["notes"] = c.notes.count > 400 ? String(c.notes.prefix(400)) + "…" : c.notes }
        if c.isHandsOff {
            d["hands_off"] = true
            d["hands_off_note"] = Self.handsOffNote + " No agent details are shown."
        } else if let a = c.agent {
            d["auto_move"] = c.movesWithAgent
            var ad: [String: Any] = ["thread_id": a.threadID, "status": a.status.rawValue, "state": a.displayState,
                                     "needs_input": a.needsInput]
            if let link = a.link { ad["t3_link"] = link }
            if a.effectiveRuntime == .rex {
                ad["runtime"] = AgentRuntimeKind.rex.rawValue
                if let r = a.rex {
                    var rd: [String: Any] = [
                        "agent_id": r.agentID, "session_id": r.sessionID,
                        "window_id": r.windowID, "block_id": r.blockID,
                        "cli": r.cli.rawValue, "worktree_kind": r.worktreeKind.rawValue,
                    ]
                    if let m = r.model { rd["model"] = m }
                    if let pc = r.paneCount { rd["pane_count"] = pc }
                    ad["rex"] = rd
                }
            }
            if let failure = a.failure {
                ad["failure"] = failure
                ad["suggested_fix"] = T3Failures.suggestedFix(failure, branch: a.branch)
            }
            if !a.pullRequests.isEmpty {
                ad["pull_requests"] = a.pullRequests.map(pullRequestInfo)
            }
            d["agent"] = ad
        }
        if let t = c.t3 { d["t3_project"] = t.projectTitle }
        if let r = (relations ?? self.relations(on: board))[c.id] { d.merge(relationInfo(r, board: board)) { a, _ in a } }
        return d
    }

    func boardInfo(_ b: Board) -> [String: Any] {
        let cards = store.cards(in: b.id)
        var d: [String: Any] = [
            "id": b.id.uuidString, "name": b.name, "kind": b.isLinear ? "linear" : "personal",
            "link": DeepLink.board(b.id).string,
            "card_counts": Dictionary(b.columns.filter { !$0.hidden }.map { col in
                (col.name, cards.filter { $0.columnID == col.id }.count)
            }, uniquingKeysWith: { a, _ in a }),
        ]
        if let l = b.linear {
            var ld: [String: Any] = ["team": l.teamName, "team_key": l.teamKey, "team_id": l.teamID]
            if let p = l.projectName { ld["project"] = p }
            if let p = l.projectID { ld["project_id"] = p }
            if let e = l.lastSyncError { ld["sync_error"] = e }
            d["linear"] = ld
        }
        if let t = b.t3 {
            var td: [String: Any] = [
                "id": t.projectID, "title": t.projectTitle, "path": t.workspaceRoot,
                "base_branch": t.baseBranch, "auto_move_cards": t.autoMoveCards,
            ]
            if t.movesToReviewOnFinish { td["move_to_review_on_finish"] = true }
            d["t3_project"] = td
        }
        if let r = b.rex {
            var rd: [String: Any] = [
                "repo_path": r.repoPath, "repo_title": r.repoTitle,
                "base_branch": r.baseBranch, "auto_move_cards": r.autoMoveCards,
                "use_clove": r.useClove,
            ]
            if let sn = r.sessionName { rd["session_name"] = sn }
            d["rex_workspace"] = rd
        }
        if let models = b.models, !models.isEmpty {
            var md: [String: Any] = [:]
            if let m = models.mate { md["mate"] = m.stored }
            if let m = models.minion { md["minion"] = m.stored }
            if let m = models.agent { md["agent"] = m.stored }
            d["models"] = md
        }
        if let instr = b.mateInstructions { d["mate_instructions"] = instr }
        if let m = b.mate {
            var md: [String: Any] = ["thread_id": m.threadID]
            if let link = m.link { md["t3_link"] = link }
            if !b.notifiesMate { md["notifications"] = false }
            d["mate"] = md
        }
        if let m = b.minion {
            var md: [String: Any] = ["thread_id": m.threadID]
            if let link = m.link { md["t3_link"] = link }
            d["minion"] = md
        }
        if b.isCompleted { d["completed"] = true }
        if !b.agentPRLabels.isEmpty { d["pr_labels"] = b.agentPRLabels }
        if !b.linkedCanvases.isEmpty { d["canvases"] = b.linkedCanvases.map(Self.canvasInfo) }
        if let e = b.prLabelError { d["pr_label_error"] = e }
        switch b.icon {
        case .emoji(let e)?: d["icon"] = ["emoji": e]
        case .image(let name)?: d["icon"] = ["image": name]
        case nil: break
        }
        return d
    }

    static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return String(describing: value) }
        return String(decoding: data, as: UTF8.self)
    }

    private func result(_ summary: String, _ data: Any) -> ToolResult {
        ToolResult(text: summary + "\n\n" + Self.json(data), data: data)
    }

    // MARK: Read tools

    private func listBoards() -> ToolResult {
        let boards = store.boards.map { b -> [String: Any] in
            var info = boardInfo(b)
            if b.id == store.selectedBoardID { info["selected_in_app"] = true }
            return info
        }
        return result("\(boards.count) board(s).", ["boards": boards])
    }

    private func getBoard(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let b: Board
        if args["board"] != nil {
            b = try resolveBoard(args["board"], caller: caller)
        } else if let bid = caller.boardID, let own = store.board(bid) {
            b = own
        } else {
            b = try resolveBoard(args["board"], caller: caller)
        }
        try enforceBoardScope(b, caller: caller, tool: "clawban_get_board")
        var info = boardInfo(b)
        let relations = relations(on: b)
        info["columns"] = b.columns.filter { !$0.hidden }.map { col -> [String: Any] in
            ["name": col.name, "role": col.role.rawValue,
             "cards": store.cards(in: b.id, column: col.id).map { cardInfo($0, board: b, relations: relations) }]
        }
        info["inbox"] = b.openInbox.map { inboxInfo($0, board: b) }
        return result("Board \"\(b.name)\". \(DeepLink.board(b.id).markdown)", info)
    }

    private func requireLinear() throws -> (LinearSync, LinearClient) {
        guard let linear, let client = linear.client else {
            throw ToolError("Linear isn't connected. Ask the user to sign in with Linear (or paste an API key) in Clawban → Settings (⌘,) → Linear.")
        }
        return (linear, client)
    }

    private func listLinearTeams() async throws -> ToolResult {
        let (_, client) = try requireLinear()
        let teams = try await client.teams()
        return result("\(teams.count) team(s).", ["teams": teams.map { ["id": $0.id, "key": $0.key, "name": $0.name] }])
    }

    private func resolveTeam(_ value: Any?, client: LinearClient) async throws -> LinearTeam {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            throw ToolError("Missing `linear_team`. Pass a team id, key or name (see clawban_list_linear_teams).")
        }
        let teams = try await client.teams()
        if let t = teams.first(where: { $0.id == raw || $0.key.caseInsensitiveCompare(raw) == .orderedSame
            || $0.name.caseInsensitiveCompare(raw) == .orderedSame }) { return t }
        throw ToolError("No Linear team \"\(raw)\". Teams: \(teams.map { "\($0.key) (\($0.name))" }.joined(separator: ", ")).")
    }

    private func listLinearProjects(_ args: [String: Any]) async throws -> ToolResult {
        let (_, client) = try requireLinear()
        let team = try await resolveTeam(args["team"], client: client)
        let projects = try await client.projects(teamID: team.id)
        return result("\(projects.count) project(s) in \(team.name).",
                      ["team": team.name, "projects": projects.map { ["id": $0.id, "name": $0.name, "state": $0.state ?? ""] }])
    }

    private func listT3Projects() -> ToolResult {
        let projects = t3Projects()
        if projects.isEmpty {
            return ToolResult(text: T3Client.isInstalled
                              ? "No T3 Code projects found. Add the repo in T3 Code first."
                              : "T3 Code's CLI isn't installed (~/.t3/bin/t3). Open T3 Code once to install it.",
                              isError: !T3Client.isInstalled, data: ["projects": []])
        }
        return result("\(projects.count) T3 project(s).",
                      ["projects": projects.map { ["id": $0.id, "title": $0.title, "path": $0.workspaceRoot] }])
    }

    private func listRepos() -> ToolResult {
        let repos = localRepos()
        return result("\(repos.count) local repo(s).",
                      ["repos": repos.map { [
                          "path": $0.repoPath,
                          "title": $0.title,
                          "default_branch": $0.defaultBranch,
                          "clove_initialized": $0.isCloveInitialized,
                      ] }])
    }

    private func resolveLocalRepo(_ raw: String) throws -> LocalRepo {
        let repos = localRepos()
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        let canonical = TrustedBinaryLocator.canonicalPath(expanded) ?? URL(fileURLWithPath: expanded).standardizedFileURL.path
        if let hit = repos.first(where: {
            $0.repoPath == canonical
                || $0.repoPath == expanded
                || $0.title.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return hit
        }
        let available = repos.map { "\($0.title) (\($0.repoPath))" }.joined(separator: ", ")
        throw ToolError("Repository \"\(raw)\" is not registered in Clawban. Register repos in Settings → Rex Runtime first."
                        + (available.isEmpty ? "" : " Registered: \(available)."))
    }

    private static func parseRexCLI(_ raw: Any?) throws -> RexCLIProvider? {
        guard let s = nonEmpty(raw) else { return nil }
        guard let cli = RexCLIProvider(rawValue: s.lowercased()) else {
            throw ToolError("Unknown `cli` \"\(s)\". Use claude, codex, or agy.")
        }
        return cli
    }

    private static func parseRexModel(_ raw: Any?) throws -> String? {
        guard let s = nonEmpty(raw) else { return nil }
        guard CLIModelCatalog.isValidModelSlug(s) else {
            throw ToolError(CLIModelCatalog.CatalogError.invalidModelSlug(s).localizedDescription)
        }
        return s
    }

    private func resolveT3Project(_ raw: String) throws -> T3Project {
        let projects = t3Projects()
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let path = (trimmed as NSString).expandingTildeInPath
        let std = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
        if let p = projects.first(where: { $0.id == trimmed || std($0.workspaceRoot) == std(path)
            || $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) { return p }
        throw ToolError("No T3 Code project \"\(raw)\". Projects: \(projects.map { "\($0.title) (\($0.id))" }.joined(separator: ", ")). "
                        + "Add the repo in T3 Code if it's missing.")
    }

    // MARK: Write tools

    private func createBoard(_ args: [String: Any], context: ToolContext) async throws -> ToolResult {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw ToolError("Missing `name`.")
        }
        let kind = (args["kind"] as? String ?? "personal").lowercased()
        guard kind == "personal" || kind == "linear" else { throw ToolError("kind must be \"personal\" or \"linear\".") }
        // Check the icon before creating anything, so a bad one doesn't leave a board behind.
        let iconEmoji = Self.nonEmpty(args["icon_emoji"])
        let iconURL = Self.nonEmpty(args["icon_image_url"])
        if iconEmoji != nil && iconURL != nil { throw ToolError("Pass icon_emoji or icon_image_url, not both.") }
        let icon = try await iconChoice(emoji: iconEmoji, imageURL: iconURL, imagePath: nil)
        let prLabels = try Self.labels(args["pr_labels"])
        let boardModels = try Self.parseBoardModels(args["models"], existing: nil, providers: t3Providers())
        let autoMoveCards = try Self.optionalBool(args["auto_move_cards"], name: "auto_move_cards")
        let moveToReviewOnFinish = try Self.optionalBool(args["move_to_review_on_finish"], name: "move_to_review_on_finish")
        let startMateFlag = try Self.optionalBool(args["start_mate"], name: "start_mate") ?? false
        let runtimeRaw = Self.nonEmpty(args["runtime"])?.lowercased()
        if let runtimeRaw, runtimeRaw != "t3" && runtimeRaw != "rex" {
            throw ToolError("`runtime` must be \"t3\" or \"rex\".")
        }
        let isRex = runtimeRaw == "rex" || Self.nonEmpty(args["repo"]) != nil

        var t3: T3Link?
        var rex: RexWorkspaceLink?
        if isRex {
            guard isRexEnabled() else {
                throw ToolError("Rex runtime is not enabled. Enable Rex Runtime in Clawban Settings first.")
            }
            guard let rawRepo = Self.nonEmpty(args["repo"]) else {
                throw ToolError("`runtime: \"rex\"` requires `repo` (a registered local repository; see clawban_list_repos).")
            }
            let repo = try resolveLocalRepo(rawRepo)
            let base = Self.nonEmpty(args["base_branch"]) ?? repo.defaultBranch
            guard WorktreeManager.isValidRef(base) else {
                throw ToolError("Invalid `base_branch` \"\(base)\".")
            }
            let cli = try Self.parseRexCLI(args["cli"])
            let rexModel = try Self.parseRexModel(args["model"])
            var rexModels: BoardRexModels?
            if let cli {
                let choice = RexCLIChoice(cli: cli, model: rexModel)
                rexModels = BoardRexModels(mate: choice, minion: choice, agent: choice)
            } else if let rexModel {
                let choice = RexCLIChoice(cli: CLIModelCatalog.defaultCLI(for: .card), model: rexModel)
                rexModels = BoardRexModels(mate: choice, minion: choice, agent: choice)
            }
            rex = RexWorkspaceLink(
                repoPath: repo.repoPath,
                repoTitle: repo.title,
                baseBranch: base,
                autoMoveCards: autoMoveCards ?? true,
                useClove: repo.isCloveInitialized,
                models: rexModels
            )
        } else if let raw = args["t3_project"] as? String, !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = try resolveT3Project(raw)
            let base = (args["base_branch"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "main"
            t3 = T3Link(projectID: p.id, projectTitle: p.title, workspaceRoot: p.workspaceRoot, baseBranch: base,
                        autoMoveCards: autoMoveCards ?? true,
                        moveToReviewOnFinish: moveToReviewOnFinish == true ? true : nil)
        } else if startMateFlag {
            throw ToolError("`start_mate: true` requires `t3_project`.")
        }

        var board: Board
        var notes: [String] = []
        if kind == "linear" {
            let (_, client) = try requireLinear()
            let team = try await resolveTeam(args["linear_team"], client: client)
            var link = LinearLink(teamID: team.id, teamKey: team.key, teamName: team.name)
            if let create = args["create_linear_project"] as? [String: Any] {
                guard let pname = (create["name"] as? String)?.trimmingCharacters(in: .whitespaces), !pname.isEmpty else {
                    throw ToolError("create_linear_project needs a `name`.")
                }
                let p = try await client.createProject(name: pname, description: create["description"] as? String, teamIDs: [team.id])
                link.projectID = p.id
                link.projectName = p.name
                notes.append("Created Linear project \"\(p.name)\"\(p.url.map { " (\($0))" } ?? "").")
            } else if let pid = (args["linear_project_id"] as? String)?.trimmingCharacters(in: .whitespaces), !pid.isEmpty {
                let projects = try await client.projects(teamID: team.id)
                guard let p = projects.first(where: { $0.id == pid || $0.name.caseInsensitiveCompare(pid) == .orderedSame }) else {
                    throw ToolError("No project \"\(pid)\" in team \(team.name). Use clawban_list_linear_projects.")
                }
                link.projectID = p.id
                link.projectName = p.name
            }
            board = Board(name: name, symbol: "point.3.connected.trianglepath.dotted", columns: [], linear: link, t3: t3, rex: rex)
        } else {
            board = Board(name: name, symbol: "square.grid.3x1.below.line.grid.1x2", columns: Board.projectColumns(), t3: t3, rex: rex)
        }

        let makeMate = startMateFlag ? false : (args["make_me_mate"] as? Bool ?? true)
        let mateID = (args["mate_thread_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? context.t3ThreadID
        if makeMate, let mateID {
            board.mate = MateLink(threadID: mateID, link: nil, startedAt: .now)
        }
        if let boardModels, !boardModels.isEmpty { board.models = boardModels }
        if let rawInstr = args["mate_instructions"] as? String {
            board.mateInstructions = MateInstructions.clean(rawInstr)
        }
        if case .emoji(let e)? = icon { board.icon = .emoji(e) }
        board.prLabels = prLabels?.isEmpty == false ? prLabels : nil
        board = store.addBoard(board)
        if case .image(let image)? = icon {
            do { try store.setIconImage(image, for: board.id) } catch {
                notes.append("Couldn't save the icon image: \(error.localizedDescription)")
            }
        }

        if board.isLinear, let linear {
            await linear.sync(boardID: board.id)
            if let err = store.board(board.id)?.linear?.lastSyncError {
                notes.append("The first Linear sync failed: \(err)")
            }
        }
        if startMateFlag {
            if board.effectiveRuntime == .rex {
                let started = try await startRexCoordinators(boardID: board.id)
                notes.append("Started Rex mate (\(started.mate.threadID)).")
                if let err = started.minionError {
                    notes.append("Minion didn't start: \(err.localizedDescription)")
                }
            } else {
                let starter = startMateWithMinion ?? { id in try await MateSession.startWithMinion(boardID: id, store: self.store) }
                let started = try await starter(board.id)
                notes.append("Started mate (\(started.mate.threadID)).")
                if let err = started.minionError {
                    notes.append("Minion didn't start: \(err.localizedDescription)")
                }
            }
        } else if makeMate {
            notes.append(mateID == nil
                         ? "No mate set: the calling thread's id is unknown. Use clawban_set_mate with a thread_id."
                         : "Mate thread: \(mateID!).")
        }
        if t3 == nil && rex == nil { notes.append("No T3 project linked, so agents can't be started on its cards yet.") }
        let b = store.board(board.id) ?? board
        return result("Created board \"\(b.name)\" (\(b.isLinear ? "Linear" : "personal")). \(DeepLink.board(b.id).markdown)\n"
                      + notes.joined(separator: "\n"), boardInfo(b))
    }

    private func updateBoard(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        var b = try resolveBoard(args["board"], caller: caller)
        try enforceBoardScope(b, caller: caller, tool: "clawban_update_board")
        var changed: [String] = []
        if let raw = args["name"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ToolError("`name` can't be empty.") }
            b.name = trimmed
            changed.append("name")
        }
        if let rawProject = args["t3_project"] as? String, !rawProject.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = try resolveT3Project(rawProject)
            let base = (args["base_branch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? b.t3?.baseBranch ?? detectBranch(p.workspaceRoot) ?? "main"
            b.t3 = T3Link(projectID: p.id, projectTitle: p.title, workspaceRoot: p.workspaceRoot, baseBranch: base,
                          autoMoveCards: b.t3?.autoMoveCards ?? true,
                          moveToReviewOnFinish: b.t3?.moveToReviewOnFinish,
                          projectFolder: b.t3?.projectFolder)
            changed.append("t3_project")
        } else if let base = Self.nonEmpty(args["base_branch"]) {
            guard b.t3 != nil else { throw ToolError("Link a `t3_project` before setting `base_branch`.") }
            b.t3?.baseBranch = base
            changed.append("base_branch")
        }
        if let autoMove = try Self.optionalBool(args["auto_move_cards"], name: "auto_move_cards") {
            guard b.t3 != nil else { throw ToolError("Link a `t3_project` before setting `auto_move_cards`.") }
            b.t3?.autoMoveCards = autoMove
            changed.append("auto_move_cards")
        }
        if let finishMove = try Self.optionalBool(args["move_to_review_on_finish"], name: "move_to_review_on_finish") {
            guard b.t3 != nil else { throw ToolError("Link a `t3_project` before setting `move_to_review_on_finish`.") }
            b.t3?.moveToReviewOnFinish = finishMove ? true : nil
            changed.append("move_to_review_on_finish")
        }
        if args["models"] != nil {
            let parsed = try Self.parseBoardModels(args["models"], existing: b.models, providers: t3Providers())
            b.models = parsed?.isEmpty == false ? parsed : nil
            changed.append("models")
        }
        if let rawInstr = args["mate_instructions"] as? String {
            b.mateInstructions = MateInstructions.clean(rawInstr)
            changed.append("mate_instructions")
        } else if args["mate_instructions"] is NSNull {
            b.mateInstructions = nil
            changed.append("mate_instructions")
        }
        if let notify = try Self.optionalBool(args["notify_mate"], name: "notify_mate") {
            b.notifyMate = notify ? nil : false
            changed.append("notify_mate")
        }
        if let settle = try Self.optionalBool(args["auto_settle_on_done"], name: "auto_settle_on_done") {
            b.autoSettleOnDone = settle ? nil : false
            changed.append("auto_settle_on_done")
        }
        guard !changed.isEmpty else { throw ToolError("No fields to update.") }
        store.updateBoard(b)
        let now = store.board(b.id) ?? b
        return result("Updated \"\(now.name)\" (\(changed.joined(separator: ", "))). \(DeepLink.board(now.id).markdown)",
                      boardInfo(now))
    }

    private func startRexCoordinators(boardID: UUID) async throws -> (mate: MateLink, minionError: Error?) {
        guard isRexEnabled(), let rexRT = agents?.runtimes.runtime(for: .rex) as? RexRuntime else {
            throw ToolError("Rex runtime is not enabled.")
        }
        guard let board = store.board(boardID), board.rex != nil else {
            throw ToolError("Board has no Rex workspace configured.")
        }
        var minionError: Error?
        if board.minion == nil {
            do {
                let minion = try await rexRT.startCoordinator(
                    role: .minion,
                    board: board,
                    prompt: MateSession.prompt(for: board, role: .minion)
                )
                store.setMinion(minion, for: boardID)
            } catch {
                minionError = error
            }
        }
        let refreshed = store.board(boardID) ?? board
        let mateRole: MateSession.Role = refreshed.minion == nil ? .mate : .mateWithMinion
        let mate = try await rexRT.startCoordinator(
            role: .mate,
            board: refreshed,
            prompt: MateSession.prompt(for: refreshed, role: mateRole)
        )
        store.setMate(mate, for: boardID)
        return (mate, minionError)
    }

    private func startMate(_ args: [String: Any]) async throws -> ToolResult {
        let b = try resolveBoard(args["board"])
        if b.effectiveRuntime == .rex {
            if let mate = b.mate, let minion = b.minion {
                return result("Board \"\(b.name)\" already has a mate (\(mate.threadID)) and minion (\(minion.threadID)). "
                              + DeepLink.mate(b.id).markdown, boardInfo(b))
            }
            let started = try await startRexCoordinators(boardID: b.id)
            let now = store.board(b.id) ?? b
            var msg = "Started Rex mate (\(started.mate.threadID)) on \"\(now.name)\"."
            if let m = now.minion { msg += " Minion: \(m.threadID)." }
            if let err = started.minionError { msg += " Minion didn't start: \(err.localizedDescription)" }
            return result("\(msg) \(DeepLink.mate(now.id).markdown)", boardInfo(now))
        }
        guard b.t3 != nil else {
            throw ToolError("Board \"\(b.name)\" has no T3 project. Link one with clawban_update_board (t3_project) first.")
        }
        if let mate = b.mate, let minion = b.minion {
            return result("Board \"\(b.name)\" already has a mate (\(mate.threadID)) and minion (\(minion.threadID)). "
                          + DeepLink.mate(b.id).markdown, boardInfo(b))
        }
        let starter = startMateWithMinion ?? { id in try await MateSession.startWithMinion(boardID: id, store: self.store) }
        let started = try await starter(b.id)
        let now = store.board(b.id) ?? b
        var msg = "Started mate (\(started.mate.threadID)) on \"\(now.name)\"."
        if let m = now.minion { msg += " Minion: \(m.threadID)." }
        if let err = started.minionError { msg += " Minion didn't start: \(err.localizedDescription)" }
        return result("\(msg) \(DeepLink.mate(now.id).markdown)", boardInfo(now))
    }

    static func optionalBool(_ value: Any?, name: String) throws -> Bool? {
        switch value {
        case nil, is NSNull: return nil
        case let b as Bool: return b
        default: throw ToolError("`\(name)` must be true or false.")
        }
    }

    /// Parses a board's `models` MCP object (`mate`, `minion`, `agent`, and optional `all` shorthand).
    static func parseBoardModels(_ value: Any?, existing: BoardModels?, providers: [T3Provider]) throws -> BoardModels? {
        guard let value, !(value is NSNull) else { return nil }
        guard let dict = value as? [String: Any] else {
            throw ToolError("`models` must be an object with keys `mate`, `minion`, `agent` or `all`.")
        }
        let allowed: Set<String> = ["all", "mate", "minion", "agent"]
        for k in dict.keys where !allowed.contains(k) {
            throw ToolError("Unknown key \"\(k)\" in `models`. Use mate, minion, agent or all.")
        }
        func resolveEntry(_ raw: Any?, key: String) throws -> T3ModelChoice? {
            if raw == nil || raw is NSNull { return nil }
            if let s = raw as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return nil }
                if let choice = T3ModelChoice(stored: trimmed) {
                    do { return try T3Models.resolve(model: choice.model, provider: choice.provider, in: providers) } catch {
                        throw ToolError("models.\(key): \(error.localizedDescription)")
                    }
                }
                do { return try T3Models.resolve(model: trimmed, provider: nil, in: providers) } catch {
                    throw ToolError("models.\(key): \(error.localizedDescription)")
                }
            }
            if let obj = raw as? [String: Any] {
                guard let model = nonEmpty(obj["model"]) else {
                    throw ToolError("models.\(key) object requires `model`.")
                }
                let provider = nonEmpty(obj["provider"])
                do { return try T3Models.resolve(model: model, provider: provider, in: providers) } catch {
                    throw ToolError("models.\(key): \(error.localizedDescription)")
                }
            }
            throw ToolError("models.\(key) must be a string (\"provider/model\" or model name), {\"provider\", \"model\"}, or empty string.")
        }
        var out = existing ?? BoardModels()
        if let allVal = dict["all"] {
            let choice = try resolveEntry(allVal, key: "all")
            out.mate = choice
            out.minion = choice
            out.agent = choice
        }
        for role in T3ThreadRole.allCases where dict.keys.contains(role.rawValue) {
            out[role] = try resolveEntry(dict[role.rawValue], key: role.rawValue)
        }
        return out
    }

    private func importLinearIssue(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        guard let raw = (args["issue"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ToolError("Missing `issue`. Pass an identifier like ENG-123 or a Linear issue URL.")
        }
        guard let identifier = LinearImport.parseReference(raw) else {
            throw ToolError("\"\(raw)\" isn't a Linear issue identifier (like ENG-123) or issue URL.")
        }
        let board: Board
        if args["board"] != nil {
            board = try resolveBoard(args["board"], caller: caller)
        } else if let bid = caller.boardID, let b = store.board(bid) {
            board = b
        } else if let b = store.board(store.selectedBoardID) {
            board = b
        } else {
            throw ToolError("Missing `board`. Pass a board id or name (see clawban_list_boards).")
        }
        try enforceBoardScope(board, caller: caller, tool: "clawban_import_linear_issue")
        // Check the column before going to Linear. Linear boards place the card by the issue's state.
        let column = try (args["column"] as? String).flatMap { raw in
            raw.trimmingCharacters(in: .whitespaces).isEmpty ? nil : try resolveColumn(raw, board: board)
        }
        let issue: LinearIssueDetail
        if let fetchLinearIssue {
            issue = try await fetchLinearIssue(identifier)
        } else {
            issue = try await requireLinear().1.issue(idOrIdentifier: identifier)
        }
        let outcome = try store.importLinearIssue(issue, boardID: board.id, columnID: column?.id)
        let card = outcome.card
        let info = cardInfo(card, board: board)
        switch outcome {
        case .existing:
            return result("\(issue.identifier) is already on \"\(board.name)\"; nothing added. \(DeepLink.card(card.id).markdown)",
                          ["board": board.name, "added": false, "card": info])
        case .added:
            var summary = "Imported \(issue.identifier) to \"\(board.name)\" · \(columnName(card, board)). \(DeepLink.card(card.id).markdown)"
            summary += board.isLinear ? "\nIt syncs with Linear like the board's other cards."
                                      : "\nIt stays local: edits don't sync and deleting it doesn't touch Linear."
            return result(summary, ["board": board.name, "added": true, "card": info])
        }
    }

    private func importT3Thread(_ args: [String: Any]) async throws -> ToolResult {
        guard let raw = Self.nonEmpty(args["thread"]), let ref = T3Import.threadReference(raw) else {
            throw ToolError("Missing `thread`. Pass a T3 thread id or its thread link.")
        }
        let board: Board
        if args["board"] != nil {
            board = try resolveBoard(args["board"])
        } else if let b = store.board(store.selectedBoardID) {
            board = b
        } else {
            throw ToolError("Missing `board`. Pass a board id or name (see clawban_list_boards).")
        }
        let column = try Self.nonEmpty(args["column"]).map { try resolveColumn($0, board: board) }
        let handsOff = try Self.optionalBool(args["hands_off"], name: "hands_off") ?? true
        let createIssue: Bool?
        switch args["create_linear_issue"] {
        case nil, is NSNull: createIssue = nil
        case let b as Bool: createIssue = b
        default: throw ToolError("`create_linear_issue` must be true or false.")
        }
        // Refuse before listing T3: mates and threads already on a card.
        switch T3Import.claims(store.data)[T3Import.key(ref)] {
        case .mate(_, let name):
            throw ToolError("Thread \(ref) is the mate of board \"\(name)\"; it can't be imported as a card.")
        case .card(let cardID, _, let name):
            throw ToolError("Thread \(ref) is already on board \"\(name)\" (card \(cardID.uuidString)). "
                            + DeepLink.card(cardID).markdown)
        case nil: break
        }
        let projects = t3Projects()
        guard !projects.isEmpty else {
            throw ToolError(T3Client.isInstalled ? "No T3 Code projects found." : "T3 Code's CLI isn't installed (~/.t3/bin/t3).")
        }
        let listing = await t3Threads(projects)
        guard let thread = listing.threads.first(where: { T3Import.key($0.id) == T3Import.key(ref) }) else {
            let failed = listing.errors.isEmpty ? "" : " Some projects couldn't be listed: \(listing.errors.joined(separator: "; "))."
            throw ToolError("No T3 thread \(ref) in any T3 Code project.\(failed) Is T3 Code running?")
        }
        guard let project = projects.first(where: { $0.id == thread.projectID }) else {
            throw ToolError("Thread \(ref)'s T3 project isn't available.")
        }
        let link = T3Link.link(for: project, board: board.t3, detectBranch: detectBranch)
        let card: Card
        do {
            card = try store.importT3Thread(thread, t3: link, boardID: board.id, columnID: column?.id,
                                            createLinearIssue: createIssue, handsOff: handsOff)
        } catch {
            throw ToolError(error.localizedDescription)
        }
        if let agents { await agents.refresh(cardID: card.id) }
        let now = store.card(card.id) ?? card
        var info = cardInfo(now, board: board, includeNotes: false)
        info["thread_id"] = thread.id
        let linearNote = !board.isLinear ? "" : now.isLocalOnly ? " It's local-only: no Linear issue."
            : " It becomes a Linear issue on the next sync."
        let modeNote = handsOff
            ? "as a hands-off card (the thread wasn't renamed or messaged)"
            : "managed by the board's mate (hands-off off; the thread wasn't renamed or messaged)"
        return result("Imported T3 thread \"\(now.title)\" to \"\(board.name)\" · \(columnName(now, board)) \(modeNote).\(linearNote) \(DeepLink.card(now.id).markdown)", info)
    }

    private func importRexSession(_ args: [String: Any]) async throws -> ToolResult {
        guard isRexEnabled() else {
            throw ToolError("Rex runtime is not enabled. Enable Rex Runtime in Clawban Settings first.")
        }
        guard let sessionID = Self.nonEmpty(args["session_id"]), RexClient.isValidSessionID(sessionID) else {
            throw ToolError("Missing or invalid `session_id` (expected session:<hex>).")
        }
        let givenBlock = Self.nonEmpty(args["block_id"])
        let givenWindow = Self.nonEmpty(args["window_id"])
        if let givenBlock, !RexClient.isValidBlockID(givenBlock) {
            throw ToolError("Invalid `block_id` \"\(givenBlock)\" (expected block:<hex>).")
        }
        if let givenWindow, !RexClient.isValidWindowID(givenWindow) {
            throw ToolError("Invalid `window_id` \"\(givenWindow)\" (expected window:<hex>).")
        }
        let board: Board
        if args["board"] != nil {
            board = try resolveBoard(args["board"])
        } else if let b = store.board(store.selectedBoardID) {
            board = b
        } else {
            throw ToolError("Missing `board`. Pass a board id or name (see clawban_list_boards).")
        }
        let column = try Self.nonEmpty(args["column"]).map { try resolveColumn($0, board: board) }
            ?? board.column(for: .inProgress) ?? board.column(for: .todo) ?? board.columns.first(where: { !$0.hidden })
        guard let column else { throw ToolError("Board \"\(board.name)\" has no columns yet.") }
        let createIssue = try Self.optionalBool(args["create_linear_issue"], name: "create_linear_issue")
        let cli = try Self.parseRexCLI(args["cli"]) ?? .claude

        let inspect = rexInspectSession ?? { sid in try await RexClient().inspectSession(sessionID: sid) }
        let inspection: RexClient.SessionInspection
        do {
            inspection = try await inspect(sessionID)
        } catch {
            throw ToolError("Couldn't inspect Rex session \(sessionID): \(error.localizedDescription)")
        }

        let targetWindow: RexClient.WindowSummary
        let targetBlockID: String
        if let givenBlock {
            guard let win = inspection.window(containing: givenBlock) else {
                throw ToolError("Block \(givenBlock) was not found in Rex session \(sessionID).")
            }
            targetWindow = win
            targetBlockID = givenBlock
        } else if let givenWindow {
            guard let win = inspection.windows.first(where: { $0.windowID == givenWindow }),
                  let bid = win.focusedBlockID ?? win.blocks.first?.blockID else {
                throw ToolError("Window \(givenWindow) was not found or has no blocks in Rex session \(sessionID).")
            }
            targetWindow = win
            targetBlockID = bid
        } else if let active = inspection.windows.first(where: { $0.windowID == inspection.activeWindowID }) ?? inspection.windows.first,
                  let bid = active.focusedBlockID ?? active.blocks.first?.blockID {
            targetWindow = active
            targetBlockID = bid
        } else {
            throw ToolError("Rex session \(sessionID) has no blocks to import.")
        }

        // Refuse duplicate import if block is already claimed on a board or card.
        if let claimedBoard = store.data.boards.first(where: {
            $0.mate?.rex?.blockID == targetBlockID || $0.minion?.rex?.blockID == targetBlockID
        }) {
            throw ToolError("Rex block \(targetBlockID) is already a coordinator on board \"\(claimedBoard.name)\".")
        }
        if let claimedCard = store.data.cards.first(where: { !$0.pendingArchive && $0.agent?.rex?.blockID == targetBlockID }) {
            throw ToolError("Rex block \(targetBlockID) is already tracked by card \"\(claimedCard.title)\" (\(claimedCard.id.uuidString)).")
        }

        let title = Self.nonEmpty(args["title"]) ?? (targetWindow.label.isEmpty ? inspection.label : targetWindow.label)
        guard var card = store.addCard(
            title: title,
            boardID: board.id,
            columnID: column.id,
            notes: "",
            localOnly: !(createIssue ?? board.createsTicketsForSessions)
        ) else {
            throw ToolError("Couldn't create card on \"\(board.name)\".")
        }
        let ref = RexAgentRef(
            agentID: RexRuntime.generateAgentID(),
            sessionID: sessionID,
            windowID: targetWindow.windowID,
            blockID: targetBlockID,
            cli: cli,
            model: nil,
            worktreeKind: .none,
            paneCount: targetWindow.blocks.count
        )
        card.agent = CardAgent(threadID: "rex:\(targetBlockID)", link: nil, status: .running, runtime: .rex, rex: ref)
        card.mateHandsOff = true
        store.updateCard(card)
        let now = store.card(card.id) ?? card
        return result("Imported Rex pane \(targetBlockID) to \"\(board.name)\" · \(columnName(now, board)). \(DeepLink.card(now.id).markdown)",
                      cardInfo(now, board: board, includeNotes: false))
    }

    private func addCards(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let board = try resolveBoard(args["board"], caller: caller)
        try enforceBoardScope(board, caller: caller, tool: "clawban_add_cards")
        guard let specs = args["cards"] as? [[String: Any]], !specs.isEmpty else {
            throw ToolError("`cards` must be a non-empty array of {title, notes?, priority?, column?, labels?, due_date?}.")
        }
        guard specs.count <= 50 else { throw ToolError("At most 50 cards per call (got \(specs.count)). Split them up.") }
        // Validate everything first so a bad card doesn't leave a half-added batch.
        struct Planned { var title: String; var notes: String; var priority: Priority; var column: BoardColumn; var labels: [String]; var due: Date? }
        var planned: [Planned] = []
        for (i, spec) in specs.enumerated() {
            guard let title = (spec["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
                throw ToolError("Card \(i + 1) has no title.")
            }
            do {
                planned.append(Planned(title: title, notes: spec["notes"] as? String ?? "",
                                       priority: try Self.parsePriority(spec["priority"]) ?? .none,
                                       column: try resolveColumn(spec["column"], board: board),
                                       labels: spec["labels"] as? [String] ?? [],
                                       due: try Self.parseDue(spec["due_date"]) ?? nil))
            } catch {
                throw ToolError("Card \(i + 1) (\"\(title)\"): \(error.localizedDescription)")
            }
        }
        var added: [Card] = []
        for p in planned {
            guard var card = store.addCard(title: p.title, boardID: board.id, columnID: p.column.id,
                                           notes: p.notes, priority: p.priority) else { continue }
            if !p.labels.isEmpty || p.due != nil {
                card.labels = p.labels
                card.dueDate = p.due
                store.updateCard(card)
            }
            added.append(store.card(card.id) ?? card)
        }
        var summary = "Added \(added.count) card(s) to \"\(board.name)\". \(DeepLink.board(board.id).markdown)"
        let thin = added.filter { CardBrief.isThin($0.notes) }
        if !thin.isEmpty {
            summary += "\n\nThese cards are too thin to hand to an agent: "
                + thin.map { "\"\($0.title)\"" }.joined(separator: ", ")
                + ". Rewrite their notes with clawban_update_card. " + CardBrief.sections
        }
        if board.isLinear {
            linear?.scheduleSoon()
            summary += "\nThey will appear in Linear as issues within a few seconds (identifiers show up in clawban_get_board after the sync)."
        }
        let relations = relations(on: board)
        return result(summary, ["board": board.name, "cards": added.map { cardInfo($0, board: board, includeNotes: false, relations: relations) }])
    }

    static let handsOffNote = "The user handles this card themselves; the mate must not act on it."

    /// Refuses tools that would act on a card the user marked hands-off for the mate.
    private func refuseHandsOff(_ card: Card, tool: String) throws {
        guard card.isHandsOff else { return }
        throw ToolError("\"\(card.title)\" is marked hands-off: \(Self.handsOffNote) \(tool) is not allowed on it. "
                        + "Leave it alone and tell the user if it needs attention. \(DeepLink.card(card.id).markdown)")
    }

    private func scopedBoardForCardLookup(_ args: [String: Any], caller: ResolvedCaller, tool: String) throws -> Board? {
        if let rawBoard = args["board"] as? String {
            let b = try resolveBoard(rawBoard, caller: caller)
            try enforceBoardScope(b, caller: caller, tool: tool)
            return b
        }
        if caller.enforcesStrictAllowlist, let bid = caller.boardID {
            guard let own = store.board(bid) else {
                throw ToolError("Caller's board no longer exists.")
            }
            return own
        }
        return nil
    }

    private func updateCard(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let scope = try scopedBoardForCardLookup(args, caller: caller, tool: "clawban_update_card")
        var card = try resolveCard(args["card"], board: scope)
        try enforceCardScope(card, caller: caller, tool: "clawban_update_card")
        if caller.role == .card && caller.enforcesStrictAllowlist && args["auto_move"] != nil {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: "clawban_update_card", reason: "card_cannot_toggle_auto_move")
            throw ToolError("Card agents cannot change `auto_move`.")
        }
        try refuseHandsOff(card, tool: "clawban_update_card")
        guard let board = store.board(card.boardID) else { throw ToolError("The card's board no longer exists.") }
        var changed: [String] = []
        if let t = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != card.title {
            card.title = t; changed.append("title")
        }
        if let n = args["notes"] as? String {
            if n != card.notes {
                card.notes = n
                card.allowSlashPassthrough = nil
                changed.append("notes")
            } else if card.allowSlashPassthrough != nil {
                // Any MCP write to `notes` clears `allowSlashPassthrough` unconditionally.
                card.allowSlashPassthrough = nil
                store.updateCard(card)
            }
        }
        if let p = try Self.parsePriority(args["priority"]), p != card.priority { card.priority = p; changed.append("priority") }
        if let due = try Self.parseDue(args["due_date"]), due != card.dueDate { card.dueDate = due; changed.append("due date") }
        if let labels = args["labels"] as? [String], labels != card.labels { card.labels = labels; changed.append("labels") }
        let target = args["column"] != nil ? try resolveColumn(args["column"], board: board) : nil
        if let raw = args["parent"] as? String, try setParent(raw, on: &card, board: board) { changed.append("parent") }
        if !changed.isEmpty { store.updateCard(card) }
        if let on = args["auto_move"] as? Bool, on != card.movesWithAgent {
            store.setAutoMove(on, cardID: card.id)
            changed.append("auto-move \(on ? "on" : "off")")
        }
        if let target, target.id != card.columnID {
            store.moveCard(card.id, toColumn: target.id, by: "a clawban_update_card tool call (an agent or the mate)")
            changed.append("column → \(target.name)")
        }
        let now = store.card(card.id) ?? card
        let summary = changed.isEmpty ? "Nothing changed on \"\(now.title)\"."
            : "Updated \"\(now.title)\": \(changed.joined(separator: ", "))." + (AppStore.syncs(now, board) ? " Syncing to Linear." : "")
        return result(summary + " \(DeepLink.card(now.id).markdown)", cardInfo(now, board: board))
    }

    /// Sets or (with "") clears `card`'s parent from `raw` (card id, Linear identifier or title). Returns whether it changed.
    /// An identifier no card on the board has is kept by name only.
    private func setParent(_ raw: String, on card: inout Card, board: Board) throws -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if card.linear != nil || AppStore.syncs(card, board) {
            throw ToolError("\"\(card.title)\" syncs with Linear, so its parent is the issue's parent in Linear: change it there. "
                            + "`parent` is for local cards.")
        }
        var cardID: UUID?
        var identifier: String?
        if !value.isEmpty {
            var found: Card?
            do { found = try resolveCard(value, board: board) } catch where Self.looksLikeIdentifier(value) {}
            if let parent = found {
                if parent.id == card.id || Subtasks.wouldLoop(child: card.id, parent: parent.id, relations: relations(on: board)) {
                    throw ToolError("\"\(parent.title)\" can't be the parent of \"\(card.title)\": it would be under itself.")
                }
                cardID = parent.id
            } else {
                identifier = value.uppercased()
            }
        }
        guard card.parentCardID != cardID || card.parentIdentifier != identifier else { return false }
        card.parentCardID = cardID
        card.parentIdentifier = identifier
        return true
    }

    /// "PLA-123": letters, a dash, digits.
    static func looksLikeIdentifier(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z][A-Za-z0-9]*-[0-9]+$"#, options: .regularExpression) != nil
    }

    private func startAgent(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        let scope = try scopedBoardForCardLookup(args, caller: caller, tool: "clawban_start_agent")
        var card = try resolveCard(args["card"], board: scope)
        try enforceCardScope(card, caller: caller, tool: "clawban_start_agent")
        try refuseHandsOff(card, tool: "clawban_start_agent")
        guard let board = store.board(card.boardID) else { throw ToolError("The card's board no longer exists.") }
        if let a = card.agent, a.isLive {
            let whereStr = a.effectiveRuntime == .rex ? "Rex" : "T3"
            throw ToolError("An agent is already working on \"\(card.title)\" (\(a.displayState), thread \(a.threadID)). "
                            + "Don't start another: message it with clawban_send_to_agent, or open it in \(whereStr).")
        }
        if agents?.startingCardIDs.contains(card.id) == true {
            throw ToolError("An agent is already starting on \"\(card.title)\". Don't start another: wait for it, "
                            + "then check it with clawban_read_agent.")
        }
        if args["parent_ok"] as? Bool != true, let r = relations(on: board)[card.id], r.hasChildren {
            let kids = r.children.compactMap { store.card($0) }.map { $0.linearIssue?.identifier ?? "\"\($0.title)\"" }
            let shown = kids.prefix(6).joined(separator: ", ") + (kids.count > 6 ? ", and \(kids.count - 6) more" : "")
            let name = card.linearIssue?.identifier ?? "\"\(card.title)\""
            throw ToolError("\(name) is a parent of \(shown): start agents on the subtasks; pass `parent_ok: true` to start one "
                            + "on the parent anyway. \(DeepLink.card(card.id).markdown)")
        }

        // Rex board / card launch path (never accepts raw extra CLI flags).
        if (card.effectiveRuntime ?? board.effectiveRuntime) == .rex, AppStore.effectiveRex(card, board) != nil {
            let rexCLI = try Self.parseRexCLI(args["cli"])
            let rexModel = try Self.parseRexModel(args["model"])
            guard let agents else { throw ToolError("Agents aren't available in this Clawban session.") }
            let before = card.agent?.threadID
            if let refusal = await agents.startAgent(
                cardID: card.id,
                extraInstructions: args["instructions"] as? String ?? "",
                useWorktree: args["worktree"] as? Bool,
                rexCLI: rexCLI,
                rexModel: rexModel
            ) {
                throw ToolError("Not started: \(refusal)")
            }
            guard let now = store.card(card.id), let agent = now.agent, agent.threadID != before else {
                throw ToolError("Couldn't start the Rex agent: \(agents.lastError ?? "unknown error").")
            }
            return result("Started a Rex agent on \"\(now.title)\" (\(agent.threadID)\(rexModel.map { ", model \($0)" } ?? "")). "
                          + DeepLink.card(now.id).markdown,
                          cardInfo(now, board: board, includeNotes: false))
        }

        // Checked before the project is saved, so a bad model changes nothing.
        let model = try Self.agentModel(args, providers: T3Models.load())
        if let raw = Self.nonEmpty(args["project"]) {
            card.t3 = T3Link.link(for: try resolveT3Project(raw), board: board.t3)
            store.updateCard(card)
        }
        guard AppStore.effectiveT3(card, board) != nil else {
            throw ToolError("\"\(card.title)\" has no T3 Code project and board \"\(board.name)\" isn't linked to one. Pass `project` "
                            + "(see clawban_list_t3_projects), or link one in Clawban's Board Settings.")
        }
        guard let agents else { throw ToolError("Agents aren't available in this Clawban session.") }
        guard T3Client.isInstalled else { throw ToolError("T3 Code's CLI isn't installed (~/.t3/bin/t3).") }
        let before = card.agent?.threadID
        if let refusal = await agents.startAgent(cardID: card.id, extraInstructions: args["instructions"] as? String ?? "",
                                                 useWorktree: args["worktree"] as? Bool, model: model) {
            throw ToolError("Not started: \(refusal)")
        }
        guard let now = store.card(card.id), let agent = now.agent, agent.threadID != before else {
            throw ToolError("Couldn't start the agent: \(agents.lastError ?? "unknown error"). Is T3 Code running?")
        }
        return result("Started an agent on \"\(now.title)\" (thread \(agent.threadID)\(model.map { ", model \($0.stored)" } ?? "")). "
                      + DeepLink.card(now.id).markdown,
                      cardInfo(now, board: board, includeNotes: false))
    }

    /// The model `clawban_start_agent` was asked for, or nil when it wasn't.
    static func agentModel(_ args: [String: Any], providers: @autoclosure () -> [T3Provider]) throws -> T3ModelChoice? {
        let provider = nonEmpty(args["provider"])
        guard let model = nonEmpty(args["model"]) else {
            if provider != nil { throw ToolError("Pass `model` along with `provider`.") }
            return nil
        }
        do { return try T3Models.resolve(model: model, provider: provider, in: providers()) } catch {
            throw ToolError(error.localizedDescription)
        }
    }

    func boardStatus(_ args: [String: Any], context: ToolContext = ToolContext(), caller: ResolvedCaller? = nil) throws -> ToolResult {
        let resolved = caller ?? resolveCaller(context)
        let b: Board
        if args["board"] != nil {
            b = try resolveBoard(args["board"], caller: resolved)
        } else if let bid = resolved.boardID, let own = store.board(bid) {
            b = own
        } else {
            b = try resolveBoard(args["board"], caller: resolved)
        }
        try enforceBoardScope(b, caller: resolved, tool: "clawban_board_status")
        let allCards = store.cards(in: b.id)
        let handsOff = allCards.filter(\.isHandsOff)
        let cards = allCards.filter { !$0.isHandsOff }
        let doneIDs = Set(b.columns.filter { $0.role == .done || $0.role == .canceled }.map(\.id))
        let today = Calendar.current.startOfDay(for: .now)
        let relations = relations(on: b)
        let label = { (c: Card) in
            (c.linearIssue.map { "\($0.identifier) " } ?? "") + c.title
                + (relations[c.id]?.parent.map { " (subtask of \($0.label))" } ?? "")
        }

        let counts = b.columns.filter { !$0.hidden }.map { col in (col.name, allCards.filter { $0.columnID == col.id }.count) }
        let running = cards.filter { $0.agent?.status.isActive == true && $0.agent?.needsInput != true }
        let waiting = cards.filter { $0.agent?.needsInput == true }
        let failed = cards.filter { $0.agent?.status.isFinishedBadly == true }
        let prs = cards.flatMap { c in (c.agent?.pullRequests ?? []).map { (c, $0) } }
        let openPRs = prs.filter { $0.1.state == "open" }
        let mergedPRs = prs.filter { $0.1.state == "merged" }
        let blocked = cards.filter { c in !doneIDs.contains(c.columnID) && c.labels.contains { $0.localizedCaseInsensitiveContains("block") } }
        let overdue = cards.filter { c in !doneIDs.contains(c.columnID) && (c.dueDate.map { $0 < today } ?? false) }

        var lines = ["Board \"\(b.name)\" — " + counts.map { "\($0.0): \($0.1)" }.joined(separator: " · ")]
        func section(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            lines.append("\(title) (\(items.count)):")
            lines += items.map { "  - \($0)" }
        }
        section("Running agents", running.map { "\(label($0)) [\(columnName($0, b))]" })
        section("Waiting on the user", waiting.map { "\(label($0)) — \($0.agent?.link ?? "")" })
        section("Agents that stopped badly", failed.map { c in
            "\(label(c)): \(c.agent?.status.rawValue ?? "")" + (c.agent?.failure.map { " — \(MateNotifications.oneLine($0, limit: 200))" } ?? "")
        })
        section("Open PRs", openPRs.map { "#\($0.1.number) \($0.1.url) (\(label($0.0)))\(pullRequestSuffix($0.1))" })
        section("Merged PRs", mergedPRs.map { "#\($0.1.number) (\(label($0.0)))" })
        section("Blocked", blocked.map(label))
        section("Overdue", overdue.map { "\(label($0)) (due \(LinearDates.day($0.dueDate) ?? ""))" })
        let parents = cards.filter { relations[$0.id]?.hasChildren == true }
        section("Subtasks (the work happens on the subtasks; the parent's column follows them)", parents.map { p in
            let r = relations[p.id] ?? CardRelations()
            var line = "\(label(p)) [\(columnName(p, b))] — \(r.rollup.summary)"
            if r.rollup.inProgress > 0 { line += ", \(r.rollup.inProgress) in progress" }
            if r.rollup.canceled > 0 { line += ", \(r.rollup.canceled) canceled" }
            return line + Self.parentColumnHint(r.rollup, parent: p, board: b)
        })
        section("Inbox (waiting on the user)", b.openInbox.map { item in
            "\(item.id) [\(item.kind.rawValue)] \(item.summary)"
                + (item.cardID.flatMap { store.card($0) }.map { " (\(label($0)))" } ?? "") + " — \(InboxActions.age(of: item, now: .now)) old"
        })
        section("Hands-off (the user handles these; do not act on them)", handsOff.map { "\(label($0)) [\(columnName($0, b))] \(DeepLink.card($0.id).string)" })
        if running.isEmpty && waiting.isEmpty && failed.isEmpty { lines.append("No agents running.") }
        if let e = b.linear?.lastSyncError { lines.append("Linear sync error: \(e)") }
        if !b.linkedCanvases.isEmpty {
            lines.append("Board canvas (the tracking page; keep it current): "
                + b.linkedCanvases.map { "\($0.title) \($0.url.absoluteString)" }.joined(separator: ", "))
        }
        let instructions = MateInstructions.text(board: b)
        if let instructions { lines.append("The user's standing instructions (follow them):\n" + instructions) }
        if let m = b.mate { lines.append("Mate thread: \(m.threadID)") }
        if let m = b.minion { lines.append("Minion thread: \(m.threadID)") }
        lines.append(MateNotifications.reminder(board: b, caller: context.t3ThreadID))
        lines.append(DeepLink.board(b.id).markdown)

        let data: [String: Any] = [
            "board": b.name,
            "counts": Dictionary(counts, uniquingKeysWith: { a, _ in a }),
            "running": running.map(\.id.uuidString), "waiting": waiting.map(\.id.uuidString),
            "failed": failed.map(\.id.uuidString), "open_prs": openPRs.count, "merged_prs": mergedPRs.count,
            "blocked": blocked.map(\.id.uuidString), "overdue": overdue.map(\.id.uuidString),
            "hands_off": handsOff.map(\.id.uuidString), "hands_off_note": Self.handsOffNote,
            "subtasks": parents.map { p -> [String: Any] in
                let r = relations[p.id] ?? CardRelations()
                return ["card": p.id.uuidString, "summary": r.rollup.summary, "total": r.rollup.total, "done": r.rollup.done,
                        "in_progress": r.rollup.inProgress, "canceled": r.rollup.canceled,
                        "children": r.children.map(\.uuidString)]
            },
            "canvases": b.linkedCanvases.map(Self.canvasInfo),
            "inbox": b.openInbox.map { inboxInfo($0, board: b, includeDetail: false) },
        ]
        return ToolResult(text: lines.joined(separator: "\n"), data: data)
    }

    /// `clawban_show_board`: writes the board as an HTML page (`BoardPage`) for the caller to show with T3's `html_render`.
    private func showBoard(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_show_board")
        let html = BoardPage.html(board: b, cards: store.cards(in: b.id), pr: { [agents] in agents?.prs.details($0) })
        let file = store.boardPagesDirectory.appendingPathComponent("\(b.id.uuidString).html")
        try FileManager.default.createDirectory(at: store.boardPagesDirectory, withIntermediateDirectories: true)
        try Data(html.utf8).write(to: file, options: .atomic)
        return result("The page is ready but the user can't see it yet. Show it now: call T3's `html_render` with the `path`, "
                      + "`title` and `height` below, as they are. Skip `html_preview` and don't rewrite the page. Then reply in "
                      + "one sentence at most, without repeating what the page shows.",
                      ["path": file.path, "title": "\(b.name.prefix(180)) board", "height": BoardPage.frameHeight])
    }

    /// " — move it to Done" and the like, when a parent's column doesn't match its subtasks. Empty when it does.
    static func parentColumnHint(_ rollup: SubtaskRollup, parent: Card, board: Board) -> String {
        let role = board.columns.first { $0.id == parent.columnID }?.role
        if rollup.isComplete, role != .done, role != .canceled { return " — all subtasks are done: move it to Done" }
        if rollup.isStarted, !rollup.isComplete, let role, [.triage, .backlog, .todo].contains(role) {
            return " — subtasks are underway: move it to In Progress"
        }
        return ""
    }

    private func setMate(_ args: [String: Any], context: ToolContext) async throws -> ToolResult {
        let b = try resolveBoard(args["board"])
        if args["clear"] as? Bool == true {
            if let oldMate = b.mate, oldMate.effectiveRuntime == .rex,
               let rexRT = agents?.runtimes.runtime(for: .rex) as? RexRuntime {
                rexRT.revokeCoordinator(oldMate)
            }
            store.setMate(nil, for: b.id)
            return result("Removed the mate from \"\(b.name)\". \(DeepLink.board(b.id).markdown)", boardInfo(store.board(b.id) ?? b))
        }
        if b.effectiveRuntime == .rex {
            guard isRexEnabled(), let rexRT = agents?.runtimes.runtime(for: .rex) as? RexRuntime else {
                throw ToolError("Rex runtime is not enabled. Enable Rex Runtime in Clawban Settings first.")
            }
            let cli = try Self.parseRexCLI(args["cli"])
            let model = try Self.parseRexModel(args["model"])
            let role: MateSession.Role = b.minion == nil ? .mate : .mateWithMinion
            let mate = try await rexRT.startCoordinator(
                role: .mate,
                board: b,
                prompt: MateSession.prompt(for: b, role: role),
                cli: cli,
                model: model
            )
            if let oldMate = b.mate, oldMate.effectiveRuntime == .rex {
                rexRT.revokeCoordinator(oldMate)
            }
            store.setMate(mate, for: b.id)
            return result("Started Rex mate (\(mate.threadID)) for \"\(b.name)\". \(DeepLink.mate(b.id).markdown)",
                          boardInfo(store.board(b.id) ?? b))
        }
        let given = (args["thread_id"] as? String)?.trimmingCharacters(in: .whitespaces)
        guard let id = (given?.isEmpty == false ? given : nil) ?? context.t3ThreadID else {
            throw ToolError("Pass `thread_id`: this call didn't come from a T3 thread Clawban could identify.")
        }
        store.setMate(MateLink(threadID: id, link: b.mate?.threadID == id ? b.mate?.link : nil, startedAt: .now), for: b.id)
        return result("Thread \(id) is now the mate of \"\(b.name)\". \(DeepLink.mate(b.id).markdown)", boardInfo(store.board(b.id) ?? b))
    }

    private func deleteBoard(_ args: [String: Any]) throws -> ToolResult {
        let b = try resolveBoard(args["board"])
        guard (args["confirm_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == b.name else {
            throw ToolError("confirm_name must be exactly \"\(b.name)\" to delete this board.")
        }
        guard !b.isLinear else {
            throw ToolError("\"\(b.name)\" is a Linear board. Clawban won't delete it over MCP; the user can remove it in the app.")
        }
        let cards = store.cards(in: b.id)
        if let busy = cards.first(where: { $0.agent?.status.isActive == true || $0.agent?.needsInput == true }) {
            throw ToolError("An agent is still working on \"\(busy.title)\". Stop it before deleting the board.")
        }
        // Revoke scoped tokens and delete prompt files for any Rex agents/coordinators on this board.
        if let rexRT = agents?.runtimes.runtime(for: .rex) as? RexRuntime {
            if let mate = b.mate { rexRT.revokeCoordinator(mate) }
            if let minion = b.minion { rexRT.revokeCoordinator(minion) }
            for card in cards {
                if let agent = card.agent, agent.effectiveRuntime == .rex {
                    rexRT.detachCleanup(agent: agent)
                }
            }
        }
        store.deleteBoard(b.id)
        return ToolResult(text: "Deleted board \"\(b.name)\" and its \(cards.count) card(s).",
                          data: ["deleted": b.id.uuidString, "cards": cards.count])
    }

    // MARK: Board icons

    enum IconChoice {
        case emoji(String)
        case image(IconImage)
    }

    static func nonEmpty(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Validate (and for URLs, download) at most one icon source. nil when none is given.
    func iconChoice(emoji: String?, imageURL: String?, imagePath: String?) async throws -> IconChoice? {
        if let emoji {
            guard let e = BoardIcons.emoji(from: emoji) else {
                throw ToolError("\"\(emoji)\" isn't an emoji. Pass the emoji character itself (e.g. 🚀), not a :shortcode:.")
            }
            return .emoji(e)
        }
        do {
            if let imageURL {
                return .image(try await BoardIcons.download(try BoardIcons.httpsURL(imageURL)))
            }
            if let imagePath {
                let path = (imagePath as NSString).expandingTildeInPath
                guard path.hasPrefix("/") else { throw ToolError("image_path must be an absolute path.") }
                return .image(try BoardIcons.load(fileURL: URL(fileURLWithPath: path)))
            }
        } catch let e as BoardIcons.Failure {
            throw ToolError(e.message)
        } catch let e as ToolError {
            throw e
        } catch {
            throw ToolError("Couldn't get the image: \(error.localizedDescription)")
        }
        return nil
    }

    private func setBoardIcon(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        let b = try resolveBoard(args["board"] ?? args["board_id"], caller: caller)
        try enforceBoardScope(b, caller: caller, tool: "clawban_set_board_icon")
        let emoji = Self.nonEmpty(args["emoji"])
        let url = Self.nonEmpty(args["image_url"])
        let path = Self.nonEmpty(args["image_path"])
        let clear = args["clear"] as? Bool == true
        let given = [emoji != nil, url != nil, path != nil, clear].filter { $0 }.count
        guard given == 1 else {
            throw ToolError("Pass exactly one of `emoji`, `image_url`, `image_path` or `clear: true`.")
        }
        if path != nil && caller.role != .interactive {
            auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                            cardID: caller.cardID, agentID: caller.agentID, blockID: caller.blockID,
                            tool: "clawban_set_board_icon", reason: "image_path_interactive_only")
            throw ToolError("`image_path` is restricted to interactive callers.")
        }
        let summary: String
        if clear {
            store.setIcon(nil, for: b.id)
            summary = "Cleared the icon of \"\(b.name)\"."
        } else {
            switch try await iconChoice(emoji: emoji, imageURL: url, imagePath: path) {
            case .emoji(let e)?:
                store.setIcon(.emoji(e), for: b.id)
                summary = "Set the icon of \"\(b.name)\" to \(e)."
            case .image(let image)?:
                do { try store.setIconImage(image, for: b.id) } catch {
                    throw ToolError("Couldn't save the image: \(error.localizedDescription)")
                }
                summary = "Set the icon of \"\(b.name)\" to a \(image.ext.uppercased()) image."
            case nil:
                throw ToolError("Pass exactly one of `emoji`, `image_url`, `image_path` or `clear: true`.")
            }
        }
        return result(summary + " \(DeepLink.board(b.id).markdown)", boardInfo(store.board(b.id) ?? b))
    }

    // MARK: PR labels

    /// A `labels` argument: an array of strings (a comma-separated string also works). nil when absent.
    static func labels(_ value: Any?) throws -> [String]? {
        switch value {
        case nil, is NSNull: return nil
        case let list as [String]: return PRLabelLogic.normalize(list)
        case let text as String: return PRLabelLogic.parse(text)
        default: throw ToolError("Labels must be an array of strings.")
        }
    }

    private func setPRLabels(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let b = try resolveBoard(args["board"], caller: caller)
        try enforceBoardScope(b, caller: caller, tool: "clawban_set_pr_labels")
        guard let labels = try Self.labels(args["labels"]) else {
            throw ToolError("Missing `labels`. Pass an array of label names, or [] to turn labelling off.")
        }
        store.setPRLabels(labels, for: b.id)
        let summary = labels.isEmpty
            ? "PRs on \"\(b.name)\" won't be labelled any more."
            : "New agent PRs on \"\(b.name)\" will be labelled \(PRLabelLogic.format(labels)). PRs already open keep "
                + "their labels; the user can label them with Label existing PRs in Board Settings."
        return result(summary + " \(DeepLink.board(b.id).markdown)", boardInfo(store.board(b.id) ?? b))
    }

    // MARK: Canvases

    /// The board the call is about: the one named, else the calling agent's card's board, else the board it mates.
    private func callerBoard(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller? = nil, tool: String = "") throws -> Board {
        let resolved = caller ?? resolveCaller(context)
        if let named = args["board"] as? String, !named.trimmingCharacters(in: .whitespaces).isEmpty {
            let b = try resolveBoard(named, caller: resolved)
            try enforceBoardScope(b, caller: resolved, tool: tool)
            return b
        }
        if let bid = resolved.boardID {
            guard let b = store.board(bid) else {
                throw ToolError("Caller's board no longer exists.")
            }
            return b
        }
        if !resolved.enforcesStrictAllowlist, let thread = context.t3ThreadID {
            if let card = store.data.cards.first(where: { $0.agent?.threadID == thread }), let b = store.board(card.boardID) { return b }
            if let b = store.boards.first(where: { $0.isCoordinator(thread) }) { return b }
        }
        throw ToolError("Missing `board`. Pass a board id or name (see clawban_list_boards).")
    }

    static func canvasInfo(_ c: LinkedCanvas) -> [String: Any] {
        ["id": c.id, "title": c.title, "link": c.url.absoluteString]
    }

    private func canvasResult(_ b: Board, _ summary: String) -> ToolResult {
        let list = (store.board(b.id) ?? b).linkedCanvases
        return result(summary, ["board": b.name, "canvases": list.map(Self.canvasInfo),
                                "how_to_use": BoardCanvasPrompt.howTo])
    }

    private func getCanvases(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_get_canvases")
        let n = b.linkedCanvases.count
        return canvasResult(b, n == 0 ? "No canvas is linked to \"\(b.name)\" yet. Link one with clawban_link_canvas."
                                      : "\(n) canvas(es) linked to \"\(b.name)\".")
    }

    private func linkCanvas(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_link_canvas")
        guard let id = (args["canvas"] as? String).flatMap(LinkedCanvas.parseID) else {
            throw ToolError("`canvas` must be a Studio canvas link (https://studio.vitalize.build/c/<id>) or a canvas id.")
        }
        guard let c = store.linkCanvas(id: id, title: args["title"] as? String, to: b.id) else {
            throw ToolError("That board no longer exists.")
        }
        return canvasResult(b, "Linked canvas \"\(c.title)\" to \"\(b.name)\". \(DeepLink.board(b.id).markdown)")
    }

    private func unlinkCanvas(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_unlink_canvas")
        guard let id = (args["canvas"] as? String).flatMap(LinkedCanvas.parseID),
              b.linkedCanvases.contains(where: { $0.id == id }) else {
            throw ToolError("That canvas isn't linked to \"\(b.name)\" (see clawban_get_canvases).")
        }
        store.unlinkCanvas(id: id, from: b.id)
        return canvasResult(b, "Unlinked the canvas from \"\(b.name)\".")
    }

    // MARK: Board canvases (HTML the mate draws)

    static func boardCanvasInfo(_ c: MateCanvas) -> [String: Any] {
        var d: [String: Any] = ["id": c.id, "title": c.title, "version": c.version,
                                "updated": ISO8601DateFormatter().string(from: c.updatedAt), "favorite": c.isFavorite]
        if let s = c.summary { d["description"] = s }
        if let q = c.queries { d["queries"] = q.keys.sorted() }
        return d
    }

    private func canvasOf(_ b: Board, _ id: Any?) throws -> MateCanvas {
        let list = (store.board(b.id) ?? b).boardCanvases
        if let id = (id as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty {
            guard let c = list.first(where: { $0.id == id }) else {
                throw ToolError("No canvas \"\(id)\" on \"\(b.name)\". Use clawban_canvas_list.")
            }
            return c
        }
        guard let c = list.max(by: { $0.updatedAt < $1.updatedAt }) else {
            throw ToolError("\"\(b.name)\" has no canvas yet. Make one with clawban_canvas_publish.")
        }
        return c
    }

    private func parseQueries(_ raw: Any?) throws -> [String: CanvasQuery]? {
        guard let raw = raw as? [String: Any], !raw.isEmpty else { return nil }
        guard raw.count <= 20 else { throw ToolError("A canvas can declare at most 20 queries.") }
        var out: [String: CanvasQuery] = [:]
        for (name, v) in raw {
            guard name.range(of: "^[A-Za-z0-9_.-]{1,40}$", options: .regularExpression) != nil else {
                throw ToolError("Query name \"\(name)\" must be 1 to 40 letters, digits, _ . or -.")
            }
            guard let d = v as? [String: Any], let ds = (d["datasource"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !ds.isEmpty else { throw ToolError("Query \"\(name)\" needs a `datasource`.") }
            let expr = d["expr"] as? String, sql = d["sql"] as? String
            guard (expr ?? "").isEmpty != (sql ?? "").isEmpty else {
                throw ToolError("Query \"\(name)\" needs exactly one of `expr` (PromQL) or `sql` (ClickHouse).")
            }
            out[name] = CanvasQuery(datasource: ds, expr: expr, sql: sql, legend: d["legend"] as? String)
        }
        return out
    }

    private func canvasPublish(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_canvas_publish")
        guard let html = (args["html"] as? String), !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("Pass `html`: the page to show.")
        }
        let queries = try parseQueries(args["data"])
        // Run each query once over the last 15 minutes, so a typo shows up now and not as an empty chart later.
        var warnings: [String] = []
        if let queries {
            let client = grafana()
            if !client.isConfigured {
                warnings.append("Grafana isn't set up, so these queries weren't checked and will fail in the page. "
                                + "The user can add the URL and a token in Clawban → Settings → Grafana.")
            } else {
                for (name, q) in queries.sorted(by: { $0.key < $1.key }) {
                    do {
                        let r = try await client.run(q, range: "15m")
                        if r.rows.isEmpty && (r.textRows ?? []).isEmpty { warnings.append("Query \"\(name)\" returned no rows.") }
                    } catch {
                        warnings.append("Query \"\(name)\" failed: \(error.localizedDescription)")
                    }
                }
            }
        }
        let canvas: MateCanvas
        do {
            canvas = try store.publishCanvas(boardID: b.id, id: (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                             title: args["title"] as? String, html: html, queries: queries,
                                             summary: args["description"] as? String, favorite: Self.flag(args["favorite"]))
        } catch {
            throw ToolError(error.localizedDescription)
        }
        var text = "Published canvas \"\(canvas.title)\" (id \(canvas.id), version \(canvas.version)) on \"\(b.name)\". "
            + "The user sees it in the mate panel's Canvas tab and inline in this chat. Canvas id: \(canvas.id)"
        if let raw = (args["mission"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let m = Missions.find(raw, in: b.allMissions, live: nil) {
                store.setMissionCanvas(canvas.id, missionID: m.id, boardID: b.id)
                text += ". It is the canvas of mission \"\(m.title)\""
            } else {
                warnings.append("No mission \"\(raw)\", so the canvas isn't linked to one.")
            }
        }
        if canvas.isFavorite { text += " (a favorite: one of the board's main canvases)" }
        if canvas.summary == nil {
            warnings.append("This canvas has no description. Publish it again with `description`: one line on what it is for.")
        }
        if !warnings.isEmpty { text += "\nWarnings:\n- " + warnings.joined(separator: "\n- ") }
        var data = Self.boardCanvasInfo(canvas)
        data["warnings"] = warnings
        return ToolResult(text: text, data: data)
    }

    /// A boolean tool argument; also takes "true"/"false" strings. nil when it's absent or not a boolean.
    static func flag(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        switch (v as? String)?.lowercased() { case "true": return true; case "false": return false; default: return nil }
    }

    /// `clawban_sketch`: describe a drawing (flow / compare / steps / note blocks); Clawban draws it napkin-style and
    /// publishes it as a canvas.
    private func sketch(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let html: String
        do { html = try SketchRenderer.html(args) } catch { throw ToolError(error.localizedDescription) }
        var forward = args
        forward["html"] = html
        forward["data"] = nil
        var out = try await canvasPublish(forward, context: context, caller: caller)
        out.text += "\n\n" + SketchGuide.afterDrawing
        return out
    }

    private func canvasGet(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_canvas_get")
        let c = try canvasOf(b, args["id"])
        let html = store.canvasHTML(id: c.id) ?? ""
        var data = Self.boardCanvasInfo(c)
        data["html"] = html
        if let q = c.queries {
            data["data"] = q.mapValues { ["datasource": $0.datasource, "expr": $0.expr as Any, "sql": $0.sql as Any,
                                          "legend": $0.legend as Any] }
        }
        let about = (c.summary.map { " \($0)." } ?? "") + (c.isFavorite ? " A favorite (main canvas)." : "")
        return ToolResult(text: "Canvas \"\(c.title)\" (id \(c.id), version \(c.version)).\(about) Its HTML:\n\n\(html)", data: data)
    }

    private func canvasList(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_canvas_list")
        let list = MateCanvas.ordered((store.board(b.id) ?? b).boardCanvases)
        let lines = list.map { c in
            "\(c.isFavorite ? "★ " : "")\(c.title) — id \(c.id), version \(c.version)" + (c.summary.map { ": \($0)" } ?? "")
        }
        return result(list.isEmpty ? "\"\(b.name)\" has no canvas yet." : lines.joined(separator: "\n"),
                      ["board": b.name, "canvases": list.map(Self.boardCanvasInfo)])
    }

    private func canvasDelete(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_canvas_delete")
        let c = try canvasOf(b, args["id"])
        store.deleteCanvas(id: c.id, from: b.id)
        return result("Deleted canvas \"\(c.title)\".", ["id": c.id])
    }

    private func grafanaDatasources() async throws -> ToolResult {
        do {
            let list = try await grafana().datasources()
            let lines = list.map { "\($0.name) — uid \($0.uid), \($0.type)\($0.allowed ? "" : " (not allowed in canvases)")" }
            return result(lines.isEmpty ? "No datasources." : lines.joined(separator: "\n"),
                          ["datasources": list.map { ["uid": $0.uid, "name": $0.name, "type": $0.type, "allowed": $0.allowed] }])
        } catch {
            throw ToolError(error.localizedDescription)
        }
    }

    private func grafanaQuery(_ args: [String: Any]) async throws -> ToolResult {
        guard let ds = (args["datasource"] as? String), !ds.isEmpty else { throw ToolError("Pass `datasource`.") }
        let q = CanvasQuery(datasource: ds, expr: args["expr"] as? String, sql: args["sql"] as? String, legend: args["legend"] as? String)
        do {
            let r = try await grafana().run(q, range: args["range"] as? String ?? "1h")
            let count = r.textRows?.count ?? r.rows.count
            var json = r.json
            if let rows = json["rows"] as? [Any] { json["rows"] = Array(rows.prefix(5)); json["total_rows"] = rows.count }
            return result("\(count) row(s); columns: \(r.columns.joined(separator: ", ")).", json)
        } catch {
            throw ToolError(error.localizedDescription)
        }
    }

    // MARK: Card agents

    /// The card named by `card` (optionally within `board`) and its agent, or an error if it has none.
    private func agentCard(_ args: [String: Any], tool: String, caller: ResolvedCaller) throws -> (Card, CardAgent) {
        let scope = try scopedBoardForCardLookup(args, caller: caller, tool: tool)
        let card = try resolveCard(args["card"], board: scope)
        try enforceCardScope(card, caller: caller, tool: tool)
        try refuseHandsOff(card, tool: tool)
        guard let agent = card.agent else {
            throw ToolError("\"\(card.title)\" has no agent. Start one with clawban_start_agent. \(DeepLink.card(card.id).markdown)")
        }
        return (card, agent)
    }

    static let agentMessageLimit = 2000

    private func sendToAgent(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        let (card, agent) = try agentCard(args, tool: "clawban_send_to_agent", caller: caller)
        guard let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw ToolError("Missing `message`.")
        }
        if agent.effectiveRuntime == .rex {
            if (args["deliver"] as? String) == "now" {
                let errData: [String: Any] = ["error": "unsupported_on_rex", "hint": "omit deliver or use default"]
                return ToolResult(text: "deliver: \"now\" is not supported on Rex agents. Omit `deliver` or use default.\n\n" + Self.json(errData),
                                  isError: true, data: errData)
            }
            if agent.needsInput || agent.status == .waiting {
                throw ToolError("The Rex agent on \"\(card.title)\" is waiting for the user's answer in Rex. Don't answer or steer it. "
                                + DeepLink.card(card.id).markdown)
            }
            do {
                if let rexSend {
                    try await rexSend(agent, message)
                } else if let rt = agents?.runtimes.runtime(for: .rex) {
                    try await rt.send(to: agent, message: message, automated: true)
                } else {
                    throw ToolError("Rex runtime is not enabled.")
                }
            } catch let e as ToolError {
                throw e
            } catch {
                throw ToolError("Couldn't send to Rex pane \(agent.threadID): \(error.localizedDescription)")
            }
            await agents?.refresh(cardID: card.id)
            let now = store.card(card.id) ?? card
            let board = store.board(now.boardID)
            return result("Sent to the Rex agent on \"\(now.title)\" (\(agent.threadID)). \(DeepLink.card(now.id).markdown)",
                          board.map { cardInfo(now, board: $0, includeNotes: false) } ?? ["id": now.id.uuidString])
        }
        // A question T3 put to the user is theirs to answer. Check T3 now (the stored state can lag a few seconds).
        var waitingOnUser = agent.needsInput
        if let snap = try? await t3Conversation(agent.threadID, 1).snapshot {
            waitingOnUser = waitingOnUser || snap.status == .waiting || snap.pendingRequestCount > 0
        }
        if waitingOnUser {
            throw ToolError("The agent on \"\(card.title)\" is waiting for the user's answer to its question, so it can't "
                            + "take messages now. Read the question with clawban_read_agent, ask the user it with your "
                            + "question tool (same questions and options), then pass on exactly what they answer with "
                            + "clawban_answer_agent. Never answer it yourself. " + DeepLink.card(card.id).markdown)
        }
        var how = ""
        if (args["deliver"] as? String) == "now" {
            do {
                try await t3SendNow(agent.threadID, message)
                how = " It steers the agent's current turn right away."
            } catch {
                try await sendQueued(agent.threadID, message)
                how = " Couldn't send it right away (\(error.localizedDescription)), so it is queued behind the agent's current turn."
            }
        } else {
            try await sendQueued(agent.threadID, message)
        }
        await agents?.refresh(cardID: card.id)
        let now = store.card(card.id) ?? card
        let board = store.board(now.boardID)
        return result("Sent to the agent on \"\(now.title)\" (thread \(agent.threadID)).\(how) \(DeepLink.card(now.id).markdown)",
                      board.map { cardInfo(now, board: $0, includeNotes: false) } ?? ["id": now.id.uuidString])
    }

    private func sendQueued(_ threadID: String, _ message: String) async throws {
        do { try await t3Send(threadID, message) } catch {
            throw ToolError("Couldn't send to thread \(threadID): \(error.localizedDescription). Is T3 Code running?")
        }
    }

    /// `clawban_tell_mate`: the minion puts an item in the user's Inbox (the mate isn't messaged). Decisions and
    /// actions also post a notification that opens the inbox.
    private func tellMate(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_tell_mate")
        guard let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw ToolError("Missing `message`.")
        }
        guard b.mate != nil else {
            throw ToolError("\"\(b.name)\" has no mate. Tell the user with clawban_notify_user instead.")
        }
        guard let minion = b.minion else {
            throw ToolError("\"\(b.name)\" has no minion: clawban_tell_mate is for a board's minion.")
        }
        let isBoardMinion = (caller.role == .minion && caller.boardID == b.id)
            || (!caller.enforcesStrictAllowlist && context.t3ThreadID != nil && context.t3ThreadID == minion.threadID)
        guard isBoardMinion else {
            throw ToolError("clawban_tell_mate is for the board's minion; the mate talks with the user directly.")
        }
        let card = args["card"] == nil || args["card"] is NSNull ? nil : try resolveCard(args["card"], board: b)
        let options = try InboxActions.options(args["options"])
        let pick = try InboxActions.pick(args["pick"], options: options ?? [])
        let kind = try InboxActions.kind(args["kind"]) ?? .decision
        let given = (args["summary"] as? String).map { InboxActions.stripKindTag(InboxActions.flatten($0)) } ?? ""
        let summary = InboxActions.cap(given.isEmpty ? InboxActions.summary(from: InboxActions.stripKindTag(message)) : given,
                                       InboxActions.summaryLimit)
        var htmlSource = args["html"] as? String
        if htmlSource == nil, let spec = args["sketch"] as? [String: Any] {
            do { htmlSource = try SketchRenderer.html(spec) } catch { throw ToolError(error.localizedDescription) }
        }
        let html = htmlSource.map { String($0.prefix(InboxActions.htmlLimit)) }
        let item = InboxItem(kind: kind, summary: summary, detail: InboxActions.stripKindTag(message), cardID: card?.id, html: html, options: options, pick: pick)
        store.addInboxItem(item, to: b.id)
        // No notification yet: the mate triages the Inbox and settles what it can. Clawban notifies the user later,
        // only for what is still open (`AgentMonitor.notifyUnsettledInbox`).
        return result("Added \(item.id) (\(kind.rawValue)) to the user's inbox on \"\(b.name)\". Their answer comes back as a "
                      + "[User] Re: … message; carry on with other work meanwhile.",
                      inboxInfo(item, board: b))
    }

    /// An inbox item for the tools. `includeDetail` false leaves out the full message and the options.
    func inboxInfo(_ item: InboxItem, board: Board, includeDetail: Bool = true) -> [String: Any] {
        var d: [String: Any] = ["id": item.id, "kind": item.kind.rawValue, "summary": item.summary,
                                "age": InboxActions.age(of: item, now: .now),
                                "created_at": ISO8601DateFormatter().string(from: item.createdAt)]
        if let id = item.cardID {
            var c: [String: Any] = ["id": id.uuidString, "link": DeepLink.card(id).string]
            if let card = store.card(id) { c["title"] = MateNotifications.cardLabel(card) }
            d["card"] = c
        }
        if includeDetail {
            d["detail"] = item.detail
            if !item.choices.isEmpty {
                d["options"] = item.choices.map { o -> [String: Any] in
                    var od: [String: Any] = ["label": o.label]
                    if let detail = o.detail { od["detail"] = detail }
                    return od
                }
            }
            if let pick = item.pick { d["pick"] = pick }
        }
        if let r = item.resolvedAt { d["resolved_at"] = ISO8601DateFormatter().string(from: r) }
        if let a = item.resolution { d["answer"] = a }
        return d
    }

    private func inbox(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_inbox")
        let open = b.openInbox.map { inboxInfo($0, board: b) }
        var data: [String: Any] = ["board": b.name, "open": open, "link": DeepLink.inbox(b.id).string]
        var text = "\(open.count) open item(s) in \"\(b.name)\"'s inbox."
        if (args["include_resolved"] as? Bool) == true {
            let resolved = b.resolvedInbox.map { inboxInfo($0, board: b) }
            data["resolved"] = resolved
            text += " \(resolved.count) resolved."
        }
        return result(text + " \(DeepLink.inbox(b.id).markdown)", data)
    }

    private func inboxResolve(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        guard let raw = (args["item"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ToolError("Missing `item`: the inbox item's id (ib-…), from clawban_inbox.")
        }
        guard let (b, item) = store.inboxItem(raw) else {
            throw ToolError("No inbox item \"\(raw)\". clawban_inbox lists them.")
        }
        try enforceBoardScope(b, caller: caller, tool: "clawban_inbox_resolve")
        guard item.isOpen else {
            throw ToolError("\(item.id) is already resolved (\(item.resolution ?? "")).")
        }
        // Distinguish minion via authenticated `caller.role` (never only `t3ThreadID`), so a Rex minion
        // can ONLY withdraw its own items and can NEVER approve as `by: .user` / `by: .mate` or `hold`.
        if caller.role == .minion || (!caller.enforcesStrictAllowlist && context.t3ThreadID != nil && context.t3ThreadID == b.minion?.threadID) {
            if (args["hold"] as? Bool) == true || (args["by"] != nil && !(args["by"] is NSNull)) {
                auditLog.record(event: "auth_deny", role: caller.role.rawValue, boardID: caller.boardID,
                                agentID: caller.agentID, blockID: caller.blockID,
                                tool: "clawban_inbox_resolve", reason: "minion_cannot_approve_or_hold")
                throw ToolError("The minion can only withdraw its own inbox items (omit `by` and `hold`).")
            }
            let why = (args["answer"] as? String).map(InboxActions.flatten) ?? ""
            store.resolveInboxItem(item.id, boardID: b.id, resolution: why.isEmpty ? "Withdrawn by the minion" : "Withdrawn: " + why)
            return result("Withdrew \(item.id) from the user's inbox.", inboxInfo(store.inboxItem(item.id)?.item ?? item, board: b))
        }
        if (args["hold"] as? Bool) == true {
            store.holdInboxItem(item.id, boardID: b.id)
            return result("\(item.id) is with you now: out of the user's inbox count and notifications. Resolve it "
                          + "with clawban_inbox_resolve once they've decided.", inboxInfo(store.inboxItem(item.id)?.item ?? item, board: b))
        }
        let answer = (args["answer"] as? String).map(InboxActions.flatten) ?? ""
        let by: InboxActions.Responder = (args["by"] as? String) == "mate" ? .mate : .user
        let sendToMinion: (_ threadID: String, _ message: String) async throws -> Void
        if let minion = b.minion, minion.effectiveRuntime == .rex {
            sendToMinion = { [weak self] _, msg in
                if let custom = self?.rexSendCoordinator {
                    try await custom(minion, msg)
                } else if let rt = self?.agents?.runtimes.runtime(for: .rex) as? RexRuntime {
                    try await rt.sendToCoordinator(minion, message: msg, automated: true)
                } else {
                    throw ToolError("Rex runtime is not enabled.")
                }
            }
        } else {
            sendToMinion = t3Send
        }
        do {
            if answer.isEmpty {
                try await InboxActions.dismiss(item, boardID: b.id, store: store, send: sendToMinion, by: by)
            } else {
                try await InboxActions.answer(item, with: answer, boardID: b.id, store: store, send: sendToMinion, by: by)
            }
        } catch {
            throw ToolError("Couldn't send the answer to the minion: \(error.localizedDescription).")
        }
        let resolved = store.inboxItem(item.id)?.item ?? item
        return result(answer.isEmpty ? "Dismissed \(item.id)." : "Resolved \(item.id); the minion has the answer.",
                      inboxInfo(resolved, board: b))
    }

    // MARK: Watched PRs

    static func watchInfo(_ w: PRWatch) -> [String: Any] {
        var d: [String: Any] = ["url": w.url, "number": w.number, "since": ISO8601DateFormatter().string(from: w.since)]
        if let why = w.why { d["why"] = why }
        if let s = w.lastReported { d["state"] = s.summary }
        return d
    }

    /// `clawban_watch_pr`: the calling mate or minion (the board's mate when the caller is unknown) watches a PR.
    private func watchPR(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_watch_pr")
        let watcher: String
        if caller.role == .mate, let mate = b.mate?.threadID {
            watcher = mate
        } else if caller.role == .minion, let minion = b.minion?.threadID {
            watcher = minion
        } else if let t3Caller = context.t3ThreadID {
            guard b.isCoordinator(t3Caller) else {
                throw ToolError("Only \"\(b.name)\"'s mate or minion can watch PRs (Clawban messages the thread that asked).")
            }
            watcher = t3Caller
        } else if let mate = b.mate?.threadID {
            watcher = mate
        } else {
            throw ToolError("\"\(b.name)\" has no mate to tell about the PR.")
        }
        guard let raw = (args["pr"] as? String) ?? (args["pr"] as? NSNumber)?.stringValue,
              !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            let mine = b.prWatches.filter { $0.threadID == watcher }
            return result(mine.isEmpty ? "You aren't watching any PRs on \"\(b.name)\"."
                                       : "You're watching \(mine.count) PR(s) on \"\(b.name)\".",
                          ["board": b.name, "watching": mine.map(Self.watchInfo)])
        }
        let known = store.cards(in: b.id).flatMap { $0.agent?.pullRequests.map(\.url) ?? [] }
        guard let url = PRWatches.canonicalURL(raw, repo: args["repo"] as? String, known: known),
              let (_, _, number) = PRLogic.repoParts(url) else {
            throw ToolError("Couldn't tell which PR \"\(raw)\" is. Pass its GitHub URL (https://github.com/owner/repo/pull/123), "
                            + "owner/repo#123, or the number with `repo`.")
        }
        if (args["stop"] as? Bool) == true {
            let had = b.prWatches.contains { $0.url == url && $0.threadID == watcher }
            store.updatePRWatches(boardID: b.id) { $0.removeAll { $0.url == url && $0.threadID == watcher } }
            return result(had ? "Stopped watching PR #\(number)." : "You weren't watching PR #\(number).", ["url": url])
        }
        let why = (args["why"] as? String).map { MateNotifications.oneLine($0, limit: 200) }.flatMap { $0.isEmpty ? nil : $0 }
        let existing = b.prWatches.first { $0.url == url && $0.threadID == watcher }
        if existing == nil && b.prWatches.count >= PRWatches.limit {
            throw ToolError("\"\(b.name)\" already watches \(PRWatches.limit) PRs; stop watching some first (clawban_watch_pr with stop: true).")
        }
        // Look now, so the baseline is today's state and the reply says where the PR stands.
        if let prs = agents?.prs, prs.isLive { await prs.refresh([url], force: true) }
        let details = agents?.prs.details(url)
        let snapshot = details.map(PRWatchSnapshot.init)
        if let snapshot, snapshot.isFinal {
            store.updatePRWatches(boardID: b.id) { $0.removeAll { $0.url == url && $0.threadID == watcher } }
            return result("PR #\(number) is already \(snapshot.state): nothing to watch.", ["url": url, "state": snapshot.state])
        }
        store.updatePRWatches(boardID: b.id) { list in
            if let i = list.firstIndex(where: { $0.url == url && $0.threadID == watcher }) {
                if let why { list[i].why = why }
                if let snapshot { list[i].lastReported = snapshot }
            } else {
                list.append(PRWatch(url: url, number: number, threadID: watcher, since: .now, why: why, lastReported: snapshot))
            }
        }
        var data: [String: Any] = ["url": url, "number": number, "watching": true]
        let now: String
        if let snapshot, let details {
            data["state"] = snapshot.summary
            data["title"] = details.title
            now = "It's \(snapshot.summary) now" + (snapshot.isReadyToMerge ? ": already ready to merge" : "") + "."
        } else {
            now = "Clawban hasn't read it from GitHub yet (gh may be missing or signed out); you'll hear what it finds."
        }
        return result("Watching PR #\(number)\(existing == nil ? "" : " (already was)"). \(now) Clawban will message this "
                      + "thread when it changes in a way that matters, until it merges or closes.", data)
    }

    // MARK: Missions

    private func sendCoordinatorMessage(_ target: MateLink, _ message: String) async throws {
        if target.effectiveRuntime == .rex {
            if let custom = rexSendCoordinator {
                try await custom(target, message)
            } else if let rt = agents?.runtimes.runtime(for: .rex) as? RexRuntime {
                try await rt.sendToCoordinator(target, message: message, automated: true)
            } else {
                throw ToolError("Rex runtime is not enabled.")
            }
        } else {
            try await t3Send(target.threadID, message)
        }
    }

    private func missionMate(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller, tool: String) throws -> Board {
        let b = try callerBoard(args, context: context, caller: caller, tool: tool)
        guard let mate = b.mate else { throw ToolError("\"\(b.name)\" has no mate; missions run through it.") }
        if caller.role == .minion || caller.role == .card {
            throw ToolError("\(tool) is for \"\(b.name)\"'s mate: the thread the user talks to.")
        }
        if let t3Caller = context.t3ThreadID, t3Caller != mate.threadID {
            throw ToolError("\(tool) is for \"\(b.name)\"'s mate: the thread the user talks to.")
        }
        return b
    }

    static func missionInfo(_ m: Mission, stageStatuses: [StageStatus]? = nil, prs: [PullRequestRef?]? = nil) -> [String: Any] {
        var d: [String: Any] = ["id": m.id.uuidString, "title": m.title, "goal": m.goal, "phase": m.phase.rawValue,
                                "autonomy": m.autonomy.rawValue]
        if let milestone = m.milestone { d["milestone"] = milestone }
        if let notes = m.notes { d["notes"] = notes }
        if let canvas = m.canvasID { d["canvas"] = canvas }
        d["decisions"] = m.decisions.map { ["id": $0.tag, "question": $0.question, "answer": $0.answer] }
        d["agent_defaults"] = m.agentDefaults
        d["waiting_on_user"] = m.questions.map { $0.question }
        if let plan = m.plan { d["plan"] = plan }
        if !m.stages.isEmpty {
            d["stages"] = m.stages.enumerated().map { i, st -> [String: Any] in
                var e: [String: Any] = ["id": Mission.stageTag(i), "title": st.title]
                if let c = st.cardID { e["card"] = c.uuidString }
                if let all = stageStatuses, i < all.count { e["status"] = all[i].rawValue }
                if let all = prs, i < all.count, let pr = all[i] { e["pr"] = pr.number; e["pr_url"] = pr.url }
                if m.phase == .build || m.phase == .checks {
                    e["proof"] = st.proof ?? "missing"
                    if st.proofFromPR { e["proof_source"] = "pr" }
                }
                return e
            }
        }
        if m.isReplanning { d["replanning"] = true }
        if m.phase == .checks || m.phase == .done || !m.checks.isEmpty {
            d["checks"] = m.checks.map { c -> [String: Any] in
                var e: [String: Any] = ["check": c.kind.tag, "name": c.kind.label, "state": c.state.rawValue,
                                        "summary": c.summary, "findings": c.findings]
                if let by = c.by { e["by"] = by }
                return e
            }
        }
        if let r = m.review { d["review"] = ["verdict": r.verdict.rawValue, "summary": r.summary, "findings": r.findings, "by": r.by] }
        return d
    }

    private func pickMission(_ args: [String: Any], on b: Board) throws -> Mission {
        let list = b.allMissions
        if let m = Missions.find(args["mission"] as? String, in: list, live: b.liveMissionID) { return m }
        let open = list.filter(\.isOpen)
        let names = open.map { "\"\($0.title)\"" }.joined(separator: ", ")
        throw ToolError(open.isEmpty ? "\"\(b.name)\" has no mission yet. Propose one with clawban_start_mission."
                                     : "Which mission? Pass `mission` (id or name). Open: \(names).")
    }

    /// `clawban_start_mission`: the mate proposes; the user starts or declines from the chat.
    private func startMission(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try missionMate(args, context: context, caller: caller, tool: "clawban_start_mission")
        guard let goal = (args["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty else {
            throw ToolError("Missing `goal`: one sentence on what done looks like.")
        }
        let key = Missions.normalize(goal)
        if let same = b.allMissions.first(where: { $0.isOpen && Missions.normalize($0.goal) == key }) {
            return result("That mission already exists (\(same.phase.label)); the user answers it in the chat.", Self.missionInfo(same))
        }
        if b.allMissions.filter(\.isOpen).count >= Missions.openLimit {
            throw ToolError("\"\(b.name)\" already has \(Missions.openLimit) open missions; finish or cancel one first.")
        }
        var m = Mission(title: "", goal: goal)
        let t = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        m.title = t.isEmpty ? Missions.title(from: goal) : t
        if let a = (args["autonomy"] as? String).flatMap(MissionAutonomy.init(rawValue:)) { m.autonomy = a }
        if let ms = (args["milestone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ms.isEmpty { m.milestone = ms }
        store.updateMissions(boardID: b.id) { $0.append(m) }
        return result("Proposed mission \"\(m.title)\". The user sees a card in the chat with Start planning and Not now; "
                      + "you'll get a [Clawban] message with their choice. Until then, don't plan it, create cards or start agents for it.",
                      Self.missionInfo(m))
    }

    /// `clawban_mission_ask`: one decision for the user, as a card in the chat.
    private func missionAsk(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try missionMate(args, context: context, caller: caller, tool: "clawban_mission_ask")
        let m = try pickMission(args, on: b)
        guard m.phase == .planning || m.phase == .build else {
            throw ToolError(m.phase == .proposed ? "The user hasn't started planning \"\(m.title)\" yet; wait for their [Clawban] message."
                                                 : "\"\(m.title)\" is in the \(m.phase.label) phase; decisions are asked while it's in Plan "
                                                 + "(or in Build, when the build shows the plan is wrong).")
        }
        guard let question = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
            throw ToolError("Missing `question`.")
        }
        if m.questions.count >= Missions.pendingQuestionLimit {
            throw ToolError("\(m.questions.count) decisions already wait on the user. Wait for their answers before asking more.")
        }
        if m.questions.contains(where: { Missions.normalize($0.question) == Missions.normalize(question) }) {
            return result("The user already has that question to answer.", Self.missionInfo(m))
        }
        var q = MissionQuestion(question: question)
        q.context = (args["context"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        q.options = ((args["options"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(Missions.maxOptions).map { $0 }
        q.blocks = (args["blocks"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        store.updateMissions(boardID: b.id) { list in
            if let i = list.firstIndex(where: { $0.id == m.id }) { list[i].questions.append(q); list[i].updatedAt = .now }
        }
        return result("Asked. It shows in the chat as a card; their answer comes back as a [Clawban] \"Decision D\(m.nextDecisionNumber)\" "
                      + "message. Don't continue past it on a guess.", ["mission": m.title, "question": question])
    }

    /// `clawban_update_mission`: notes, agent defaults, goal and cards; with nothing to change, the mission.
    private func updateMission(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try missionMate(args, context: context, caller: caller, tool: "clawban_update_mission")
        let m = try pickMission(args, on: b)
        func strings(_ key: String) -> [String]? {
            guard let raw = args[key] as? [Any] else { return nil }
            return raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        func text(_ key: String) -> String? {
            (args[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        var attach: [UUID] = [], detach: [UUID] = []
        for ref in strings("add_cards") ?? [] {
            let c = try resolveCard(ref, board: b)
            if let other = c.missionID, other != m.id, b.allMissions.contains(where: { $0.id == other && $0.isOpen }) {
                throw ToolError("\"\(c.title)\" already belongs to another mission; a card is in at most one.")
            }
            attach.append(c.id)
        }
        for ref in strings("remove_cards") ?? [] {
            let c = try resolveCard(ref, board: b)
            if c.missionID == m.id { detach.append(c.id) }
        }
        let changes = args["goal"] != nil || args["title"] != nil || args["notes"] != nil || args["agent_defaults"] != nil
            || !attach.isEmpty || !detach.isEmpty
        guard changes else { return result("Mission \"\(m.title)\".", infoWithBuild(m, board: b)) }
        store.updateMissions(boardID: b.id) { list in
            guard let i = list.firstIndex(where: { $0.id == m.id }) else { return }
            if let g = text("goal"), !g.isEmpty { list[i].goal = g }
            if let t = text("title"), !t.isEmpty { list[i].title = t }
            if let n = text("notes") { list[i].notes = n.isEmpty ? nil : String(n.prefix(4000)) }
            if let d = strings("agent_defaults") { list[i].agentDefaults = Array(d.prefix(30)) }
            list[i].updatedAt = .now
        }
        for id in attach { if var c = store.data.cards.first(where: { $0.id == id }) { c.missionID = m.id; store.updateCard(c) } }
        for id in detach { if var c = store.data.cards.first(where: { $0.id == id }) { c.missionID = nil; store.updateCard(c) } }
        let now = store.board(b.id)?.allMissions.first { $0.id == m.id } ?? m
        return result("Updated mission \"\(now.title)\".", infoWithBuild(now, board: b))
    }

    /// `clawban_submit_plan`: the stages wait for the user's approval; the minion is asked to vet them.
    private func submitPlan(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let b = try missionMate(args, context: context, caller: caller, tool: "clawban_submit_plan")
        let m = try pickMission(args, on: b)
        switch m.phase {
        case .planning, .approve: break
        case .proposed: throw ToolError("The user hasn't started planning \"\(m.title)\" yet.")
        default: throw ToolError("\"\(m.title)\" is past approval (\(m.phase.label)); its cards already exist.")
        }
        if !m.questions.isEmpty {
            throw ToolError("\(m.questions.count) decision(s) still wait on the user. Submit the plan once they've answered.")
        }
        guard let summary = (args["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            throw ToolError("Missing `summary`.")
        }
        guard let specs = args["stages"] as? [[String: Any]], !specs.isEmpty else {
            throw ToolError("`stages` must be a non-empty array of {title, brief}.")
        }
        guard specs.count <= Missions.maxStages else {
            throw ToolError("At most \(Missions.maxStages) stages (got \(specs.count)). A bigger job is two missions.")
        }
        var stages: [MissionStage] = []
        var thin: [String] = [], noProof: [String] = []
        for (i, spec) in specs.enumerated() {
            let title = (spec["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let brief = (spec["brief"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { throw ToolError("Stage \(Mission.stageTag(i)) has no title.") }
            if CardBrief.isThin(brief) { thin.append(Mission.stageTag(i)) } else if !CardBrief.hasProof(brief) { noProof.append(Mission.stageTag(i)) }
            stages.append(MissionStage(title: title, brief: brief))
        }
        if !thin.isEmpty {
            throw ToolError("These briefs are too thin to hand to an agent: \(thin.joined(separator: ", ")). " + CardBrief.missionSections)
        }
        if !noProof.isEmpty {
            throw ToolError("These briefs have no **Proof** section: \(noProof.joined(separator: ", ")). " + CardBrief.proof)
        }
        let defaults = (args["agent_defaults"] as? [Any])?.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var submitted = m
        store.updateMissions(boardID: b.id) { list in
            guard let i = list.firstIndex(where: { $0.id == m.id }) else { return }
            list[i].plan = String(summary.prefix(2000))
            list[i].stages = stages
            if let defaults { list[i].agentDefaults = Array(defaults.prefix(30)) }
            list[i].phase = .approve
            list[i].review = nil
            list[i].reviewRequestedAt = nil
            list[i].updatedAt = .now
            submitted = list[i]
        }
        var summaryText = "Submitted the plan for \"\(submitted.title)\" (\(stages.count) stage\(stages.count == 1 ? "" : "s")). "
            + "The user sees an approve card; no cards exist until they approve. "
        if let minion = b.minion {
            do {
                try await sendCoordinatorMessage(minion, Missions.vetRequest(submitted))
                store.updateMissions(boardID: b.id) { list in
                    if let i = list.firstIndex(where: { $0.id == m.id }) { list[i].reviewRequestedAt = .now }
                }
                summaryText += "The minion is vetting it; you'll get a [Clawban] message with its verdict."
            } catch {
                summaryText += "Couldn't reach the minion (\(error.localizedDescription)), so vet it yourself: reread it cold "
                    + "and call clawban_review_plan."
            }
        } else {
            summaryText += "This board has no minion, so vet it yourself: reread it cold as a reviewer and call clawban_review_plan."
        }
        return result(summaryText, Self.missionInfo(store.board(b.id)?.allMissions.first { $0.id == m.id } ?? submitted))
    }

    /// `clawban_stage_proof`: what was shown working in the running app for one stage.
    private func stageProof(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        let b = try missionMate(args, context: context, caller: caller, tool: "clawban_stage_proof")
        let m = try pickMission(args, on: b)
        guard m.phase == .build else {
            throw ToolError("\"\(m.title)\" is in the \(m.phase.label) phase; proof is recorded for a stage while it's in Build.")
        }
        guard let proof = (args["proof"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !proof.isEmpty else {
            throw ToolError("Missing `proof`: the steps run in the running app, what was seen, and a screenshot path.")
        }
        var index: Int?
        if let raw = (args["stage"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            index = m.stages.indices.first { Mission.stageTag($0).lowercased() == raw.lowercased() }
            guard index != nil else { throw ToolError("\"\(m.title)\" has no stage \"\(raw)\"; its stages are S1 to S\(m.stages.count).") }
        } else if let ref = args["card"] as? String, !ref.isEmpty {
            let c = try resolveCard(ref, board: b)
            index = m.stages.firstIndex { $0.cardID == c.id }
            guard index != nil else { throw ToolError("\"\(c.title)\" isn't a stage of \"\(m.title)\".") }
        }
        guard let i = index else { throw ToolError("Which stage? Pass `stage` (S1, S2, ...) or `card`.") }
        store.updateMissions(boardID: b.id) { list in
            guard let k = list.firstIndex(where: { $0.id == m.id }), i < list[k].stages.count else { return }
            list[k].stages[i].proof = String(proof.prefix(4000))
            list[k].stages[i].provedAt = .now
            list[k].stages[i].proofSource = MissionStage.fromMate
            list[k].updatedAt = .now
        }
        let now = store.board(b.id)?.allMissions.first { $0.id == m.id } ?? m
        return result("Recorded proof for \(Mission.stageTag(i)) \"\(now.stages[i].title)\". The user sees it on the Build card.",
                      infoWithBuild(now, board: b))
    }

    /// `missionInfo` with each stage's status and PR, read from its card.
    private func infoWithBuild(_ m: Mission, board: Board) -> [String: Any] {
        let b = store.board(board.id) ?? board
        let cards = store.cards(in: b.id)
        return Self.missionInfo(m, stageStatuses: Missions.statuses(of: m, cards: cards, board: b),
                                prs: m.stages.map { Missions.pullRequest(of: Missions.card(for: $0, in: cards)) })
    }

    /// `clawban_check_result`: the minion (or the mate) runs a closing check, reading with fresh eyes, then records its result.
    private func checkResult(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_check_result")
        let isMinion = caller.role == .minion || (context.t3ThreadID != nil && context.t3ThreadID == b.minion?.threadID)
        if caller.role == .card {
            throw ToolError("clawban_check_result is for \"\(b.name)\"'s minion or mate.")
        }
        if let t3Caller = context.t3ThreadID, !isMinion, t3Caller != b.mate?.threadID {
            throw ToolError("clawban_check_result is for \"\(b.name)\"'s minion or mate.")
        }
        let m = try pickMission(args, on: b)
        guard m.phase == .checks else {
            throw ToolError("\"\(m.title)\" isn't in Checks (phase: \(m.phase.label)); the closing checks run once every stage is merged.")
        }
        let rawCheck = (args["check"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawResult = (args["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (rawCheck ?? "").isEmpty, (rawResult ?? "").isEmpty {
            let cards = store.cards(in: b.id)
            var data = infoWithBuild(m, board: b)
            data["stages"] = m.stages.enumerated().map { i, st -> [String: Any] in
                let card = Missions.card(for: st, in: cards)
                var e: [String: Any] = ["id": Mission.stageTag(i), "title": st.title, "proof": st.proof ?? "missing"]
                if st.proofFromPR { e["proof_source"] = "pr" }
                if let c = card { e["card"] = c.id.uuidString; e["card_title"] = c.title }
                let prs = card?.agent?.pullRequests ?? []
                e["prs"] = prs.map { ["number": $0.number, "url": $0.url, "state": $0.state ?? "unknown"] }
                return e
            }
            data["sweeps"] = MissionCheckKind.allCases.map { ["check": $0.tag, "means": Missions.sweepMeaning($0)] }
            return result("Mission \"\(m.title)\": every stage, PR, proof and decision for the closing checks. Run each sweep, then call "
                          + "clawban_check_result once per check with check, result (pass or fail), summary and findings.", data)
        }
        guard let kind = MissionCheckKind(rawValue: rawCheck ?? "") else { throw ToolError("`check` must be performance or bugs.") }
        guard let outcome = rawResult, ["pass", "fail"].contains(outcome) else { throw ToolError("`result` must be pass or fail.") }
        guard let summary = (args["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            throw ToolError("Missing `summary`: one line on why it passed or failed.")
        }
        let findings = ((args["findings"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(12).map { String($0.prefix(400)) }
        let entry = MissionCheck(kind: kind, state: outcome == "pass" ? .passed : .failed, summary: String(summary.prefix(400)),
                                 findings: findings, by: isMinion ? "minion" : "mate", at: .now)
        guard let recorded = store.recordCheck(m.id, boardID: b.id, entry) else {
            throw ToolError("\"\(m.title)\" isn't in Checks any more.")
        }
        let now = recorded.mission
        var text = "Recorded \(kind.label) \(outcome == "pass" ? "PASS" : "FAIL") on \"\(now.title)\". The user sees it on the Checks card"
        if recorded.finished {
            text += "; both checks passed, so the mission is done."
            if isMinion, let mate = b.mate {
                try? await sendCoordinatorMessage(mate, Missions.doneMessage(now))
                text += " The mate was told."
            } else {
                text += " Tell the user in the chat that it's done, with what each check found."
            }
        } else if isMinion, let mate = b.mate {
            try? await sendCoordinatorMessage(mate, Missions.checkResultMessage(now, entry))
            text += " and the mate was told."
        } else if outcome == "fail" {
            text += ". Tell the user what it found and propose fixes as new cards (`clawban_add_cards`, then `clawban_update_mission` add_cards); never merge."
        } else {
            text += "."
        }
        return result(text, Self.missionInfo(now))
    }

    /// `clawban_review_plan`: the minion (or the mate) reads the plan, then records one verdict.
    private func reviewPlan(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: "clawban_review_plan")
        let isMinion = caller.role == .minion || (context.t3ThreadID != nil && context.t3ThreadID == b.minion?.threadID)
        if caller.role == .card {
            throw ToolError("clawban_review_plan is for \"\(b.name)\"'s minion or mate.")
        }
        if let t3Caller = context.t3ThreadID, !isMinion, t3Caller != b.mate?.threadID {
            throw ToolError("clawban_review_plan is for \"\(b.name)\"'s minion or mate.")
        }
        let m = try pickMission(args, on: b)
        guard m.phase == .approve else {
            throw ToolError("\"\(m.title)\" has no plan waiting for approval (phase: \(m.phase.label)).")
        }
        guard let raw = args["verdict"] as? String else {
            var data = Self.missionInfo(m)
            data["stages"] = m.stages.enumerated().map { i, st in
                ["id": Mission.stageTag(i), "title": st.title, "brief": st.brief]
            }
            return result("The plan for \"\(m.title)\". Vet it, then call clawban_review_plan with a verdict.", data)
        }
        guard let verdict = MissionVerdict(rawValue: raw) else { throw ToolError("verdict must be pass, needs_work or blocked.") }
        guard let summary = (args["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            throw ToolError("Missing `summary`: one line on the verdict's reason.")
        }
        let findings = ((args["findings"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(12).map { String($0.prefix(400)) }
        let review = MissionReview(verdict: verdict, summary: String(summary.prefix(400)), findings: findings,
                                   by: isMinion ? "minion" : "mate")
        store.updateMissions(boardID: b.id) { list in
            if let i = list.firstIndex(where: { $0.id == m.id }) { list[i].review = review; list[i].updatedAt = .now }
        }
        if isMinion, let mate = b.mate {
            try? await sendCoordinatorMessage(mate, Missions.reviewMessage(m, review))
        }
        return result("Recorded \(verdict.label) on \"\(m.title)\". The user sees it on the approve card"
                      + (isMinion ? " and the mate was told." : "."), ["mission": m.title, "verdict": verdict.rawValue])
    }

    /// `clawban_tell_minion` (from the mate).
    private func tellCoordinator(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller, toMinion: Bool) async throws -> ToolResult {
        let b = try callerBoard(args, context: context, caller: caller, tool: toMinion ? "clawban_tell_minion" : "clawban_tell_mate")
        guard let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw ToolError("Missing `message`.")
        }
        let tool = toMinion ? "clawban_tell_minion" : "clawban_tell_mate"
        if toMinion && caller.role == .minion {
            throw ToolError("\(tool) is for the board's mate; the minion cannot call it.")
        }
        guard let target = toMinion ? b.minion : b.mate else {
            throw ToolError(toMinion
                ? "\"\(b.name)\" has no minion: you run the board yourself."
                : "\"\(b.name)\" has no mate. Tell the user with clawban_notify_user instead.")
        }
        if let t3Caller = context.t3ThreadID, t3Caller == target.threadID {
            throw ToolError("\(tool) comes from the other thread; this is the one it goes to.")
        }
        let prefix = toMinion ? "[Mate] " : "[Minion] "
        let hint = toMinion
            ? " (Do it; put only what the user needs in their inbox with clawban_tell_mate.)"
            : " (From the board's minion. Tell the user only what is theirs to know, decide or do; answer it with clawban_tell_minion.)"
        do {
            try await sendCoordinatorMessage(target, prefix + message + hint)
        } catch let e as ToolError {
            throw e
        } catch {
            throw ToolError("Couldn't send to thread \(target.threadID): \(error.localizedDescription).")
        }
        // A mate that answers an item in a plain message ("Re: ib-1a2b3c …") has settled it: clear it too, so the
        // user isn't notified about something already handled.
        if toMinion {
            for id in InboxActions.settledItemIDs(in: message) where store.inboxItem(id)?.board.id == b.id {
                store.resolveInboxItem(id, boardID: b.id, resolution: "Mate: " + InboxActions.cap(InboxActions.flatten(message), 160))
            }
        }
        return result("Sent to the \(toMinion ? "minion" : "mate") of \"\(b.name)\" (thread \(target.threadID)).",
                      ["board": b.id.uuidString, "thread_id": target.threadID])
    }

    private func readAgent(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        let (card, agent) = try agentCard(args, tool: "clawban_read_agent", caller: caller)
        let count = min(max((args["messages"] as? NSNumber)?.intValue ?? 10, 1), 50)
        if agent.effectiveRuntime == .rex {
            let status: AgentStatus
            let needsInput: Bool
            let rawLines: [String]
            if let rexRead {
                let res = try await rexRead(agent, count)
                status = res.status; needsInput = res.needsInput; rawLines = res.lines
            } else if let rt = agents?.runtimes.runtime(for: .rex) as? RexRuntime, let rex = agent.rex {
                let snap = try await rt.snapshot(for: agent)
                let captured = (try? await rt.rexClient.capture(sessionID: rex.sessionID, blockID: rex.blockID)) ?? ""
                status = snap.status
                needsInput = snap.status == .waiting || snap.pendingRequestCount > 0
                if captured.isEmpty {
                    rawLines = []
                } else {
                    // Cap to 64 KB, redact FIRST, then slice to agentMessageLimit so secrets straddling the boundary are never leaked.
                    let bounded = String(decoding: Data(captured.utf8.suffix(64 * 1024)), as: UTF8.self)
                    let redacted = SecretRedactor.shared.redact(bounded)
                    rawLines = [String(redacted.suffix(Self.agentMessageLimit))]
                }
            } else {
                status = agent.status
                needsInput = agent.needsInput
                rawLines = agent.lastMessage.map { [$0] } ?? []
            }
            let nonce = PromptFraming.randomNonce()
            let cut = { (t: String) in
                let clean = SecretRedactor.shared.redact(t)
                return clean.count > Self.agentMessageLimit ? String(clean.prefix(Self.agentMessageLimit)) + "…" : clean
            }
            let framedMessages = rawLines.suffix(count).map { line -> [String: String] in
                ["role": "assistant", "text": PromptFraming.wrap(cut(line), nonce: nonce)]
            }
            var data: [String: Any] = [
                "card": card.title, "card_link": DeepLink.card(card.id).string, "thread_id": agent.threadID,
                "runtime": AgentRuntimeKind.rex.rawValue,
                "status": status.rawValue, "needs_input": needsInput,
                "untrusted_nonce": nonce,
                "pull_requests": agent.pullRequests.map { ["number": $0.number, "url": $0.url, "state": $0.state ?? "unknown"] },
                "messages": framedMessages,
            ]
            if let branch = agent.branch { data["branch"] = branch }
            return result(PromptFraming.instruction(nonce: nonce) + "\nRex agent on \"\(card.title)\": \(status.rawValue)"
                          + "\(needsInput ? ", needs input" : ""), \(framedMessages.count) message(s). \(DeepLink.card(card.id).markdown)", data)
        }
        let convo: (snapshot: T3ThreadSnapshot, messages: [T3Message])
        do {
            convo = try await t3Conversation(agent.threadID, count)
        } catch {
            throw ToolError("Couldn't read thread \(agent.threadID): \(error.localizedDescription). Is T3 Code running?")
        }
        let snap = convo.snapshot
        let cut = { (t: String) in t.count > Self.agentMessageLimit ? String(t.prefix(Self.agentMessageLimit)) + "…" : t }
        let messages = convo.messages.suffix(count).map { ["role": $0.role, "text": cut($0.text)] }
        let needsInput = snap.status == .waiting || snap.pendingRequestCount > 0
        var data: [String: Any] = [
            "card": card.title, "card_link": DeepLink.card(card.id).string, "thread_id": agent.threadID,
            "status": snap.status.rawValue, "needs_input": needsInput,
            "pull_requests": snap.pullRequests.map { ["number": $0.number, "url": $0.url, "state": $0.state ?? "unknown"] },
            "messages": messages,
        ]
        if let branch = snap.branch ?? agent.branch { data["branch"] = branch }
        if let link = snap.link ?? agent.link { data["t3_link"] = link }
        let requests = await t3Requests(agent.threadID) ?? []
        data.merge(Self.requestInfo(requests)) { _, new in new }
        var asks = ""
        if requests.contains(where: { if case .question = $0.form { return true }; return false }) {
            asks = " It asked the user a question (pending_questions): ask them it with your question tool, then pass on "
                + "their answer with clawban_answer_agent."
        }
        return result("Agent on \"\(card.title)\": \(snap.status.rawValue)\(needsInput ? ", needs input" : ""), "
                      + "\(messages.count) message(s).\(asks) \(DeepLink.card(card.id).markdown)", data)
    }

    /// `pending_questions` (each question of every open question request) and `other_requests` (approvals, secrets,
    /// links) for `clawban_read_agent`.
    static func requestInfo(_ requests: [T3PendingRequest]) -> [String: Any] {
        var d: [String: Any] = [:]
        let questions = requests.flatMap { r -> [UserQuestions.Question] in
            if case .question(let q) = r.form { return q.questions }
            return []
        }
        if !questions.isEmpty {
            d["pending_questions"] = questions.map { q -> [String: Any] in
                ["id": q.id, "question": q.text, "multi_select": q.multiSelect,
                 "options": q.options.map { o -> [String: Any] in
                     o.detail.map { ["label": o.label, "description": $0] } ?? ["label": o.label]
                 }]
            }
        }
        let others = requests.filter { if case .question = $0.form { return false }; return true }
        if !others.isEmpty {
            d["other_requests"] = others.map { ["kind": $0.kind.rawValue, "title": $0.title] }
        }
        return d
    }

    private func answerAgent(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) async throws -> ToolResult {
        let (card, agent) = try agentCard(args, tool: "clawban_answer_agent", caller: caller)
        if caller.role == .minion || (context.t3ThreadID != nil && store.board(card.boardID)?.minion?.threadID == context.t3ThreadID) {
            throw ToolError("The minion doesn't answer agents' questions to the user: the mate asks the user and passes "
                            + "their answer on.")
        }
        if agent.effectiveRuntime == .rex {
            throw ToolError("Rex agents are answered directly in Rex, not through clawban_answer_agent.")
        }
        guard let given = args["answers"] as? [String: Any], !given.isEmpty else {
            throw ToolError("Missing `answers`: question id (from clawban_read_agent's pending_questions) to the user's answer.")
        }
        guard let requests = await t3Requests(agent.threadID) else {
            throw ToolError("Couldn't read the agent's questions from T3. Is T3 Code running?")
        }
        let link = DeepLink.card(card.id).markdown
        let asked = requests.compactMap { r -> UserQuestions? in
            if case .question(let q) = r.form { return q }
            return nil
        }
        guard !asked.isEmpty else {
            if let other = requests.first {
                throw ToolError("The agent on \"\(card.title)\" waits on \(other.kind.headline.lowercased()) (\(other.title)), "
                                + "not a question. Only the user can answer that, with the card's Answer button in Clawban. \(link)")
            }
            throw ToolError("The agent on \"\(card.title)\" isn't waiting on a question (it may have been answered already). \(link)")
        }
        let ids = Set(given.keys)
        guard let request = asked.first(where: { ids.isSubset(of: Set($0.questions.map(\.id))) }) else {
            let known = asked.flatMap { $0.questions.map(\.id) }.joined(separator: ", ")
            throw ToolError("Unknown question id(s) \(ids.subtracting(asked.flatMap { $0.questions.map(\.id) }).sorted().joined(separator: ", ")). "
                            + "The agent's questions: \(known). Use the ids from clawban_read_agent's pending_questions.")
        }
        var answers: [String: Any] = [:]
        for q in request.questions {
            let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
            let values: [String]
            if let s = given[q.id] as? String {
                values = trim(s).isEmpty ? [] : [trim(s)]
            } else if let list = given[q.id] as? [Any] {
                values = list.compactMap { ($0 as? String).map(trim) }.filter { !$0.isEmpty }
            } else {
                values = []
            }
            guard !values.isEmpty else {
                throw ToolError("No answer for \(q.id) (\"\(q.text)\"). Ask the user every question of the request, then "
                                + "send all their answers together.")
            }
            answers[q.id] = q.multiSelect ? values : values.joined(separator: ", ")
        }
        do {
            try await t3Answer(agent.threadID, request.requestID, answers)
        } catch {
            throw ToolError("Couldn't send the answer to T3: \(error.localizedDescription). Is T3 Code running?")
        }
        let summary = request.questions.map { q -> String in
            let a = answers[q.id].map { ($0 as? [String])?.joined(separator: ", ") ?? "\($0)" } ?? ""
            return "\(q.text) → \(a)"
        }.joined(separator: "; ")
        return result("Sent the user's answer to the agent on \"\(card.title)\": \(summary). It carries on from here. \(link)",
                      ["card": card.id.uuidString, "request_id": request.requestID, "answers": answers])
    }

    private func detachAgent(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let (card, agent) = try agentCard(args, tool: "clawban_detach_agent", caller: caller)
        if let agents {
            agents.detach(cardID: card.id)
        } else {
            store.setAgent(nil, for: card.id)
        }
        let whereStr = agent.effectiveRuntime == .rex ? "Rex" : "T3 Code"
        return ToolResult(text: "Detached the agent (thread \(agent.threadID)) from \"\(card.title)\". The session stays in \(whereStr); "
                          + "Clawban no longer tracks it. \(DeepLink.card(card.id).markdown)",
                          data: ["card": card.id.uuidString, "detached_thread_id": agent.threadID])
    }

    private func settleThread(_ args: [String: Any], caller: ResolvedCaller) async throws -> ToolResult {
        let (card, agent) = try agentCard(args, tool: "clawban_settle_thread", caller: caller)
        let settle = (args["settled"] as? Bool) ?? true
        if agent.effectiveRuntime == .rex && !settle {
            let errData: [String: Any] = [
                "error": "unsupported_on_rex",
                "hint": "Rex panes cannot be unsettled; start or re-attach a pane instead.",
            ]
            return ToolResult(text: "Rex panes cannot be unsettled; start or re-attach a pane instead.\n\n" + Self.json(errData),
                              isError: true, data: errData)
        }
        if settle, agent.status.isActive {
            throw ToolError("The agent on \"\(card.title)\" is still running; settle it once it has finished. \(DeepLink.card(card.id).markdown)")
        }
        guard let agents else { throw ToolError("Agent control isn't available.") }
        if let error = await agents.setSettled(settle, cardID: card.id,
                                               why: "a clawban_settle_thread tool call unsettled its thread", byUser: false) {
            throw ToolError("Couldn't \(settle ? "settle" : "unsettle") thread \(agent.threadID): \(error)")
        }
        let runtimeLabel = agent.effectiveRuntime == .rex ? "Rex pane" : "T3 thread"
        return ToolResult(text: "\(settle ? "Settled" : "Unsettled") the \(runtimeLabel) for \"\(card.title)\". \(DeepLink.card(card.id).markdown)",
                          data: ["card": card.id.uuidString, "thread_id": agent.threadID, "settled": settle])
    }

    private func createDueTodayBoard(_ args: [String: Any]) async throws -> ToolResult {
        guard let dueToday else { throw ToolError("Due Today isn't available here.") }
        let runtimeRaw = Self.nonEmpty(args["runtime"])?.lowercased()
        if let runtimeRaw, runtimeRaw != "t3" && runtimeRaw != "rex" {
            throw ToolError("`runtime` must be \"t3\" or \"rex\".")
        }
        var rexWorkspace: RexWorkspaceLink?
        if runtimeRaw == "rex" || Self.nonEmpty(args["repo"]) != nil {
            guard isRexEnabled() else {
                throw ToolError("Rex runtime is not enabled. Enable Rex Runtime in Clawban Settings first.")
            }
            guard let rawRepo = Self.nonEmpty(args["repo"]) else {
                throw ToolError("`runtime: \"rex\"` requires `repo` (a registered local repository; see clawban_list_repos).")
            }
            let repo = try resolveLocalRepo(rawRepo)
            let cli = try Self.parseRexCLI(args["cli"])
            let rexModel = try Self.parseRexModel(args["model"])
            var rexModels: BoardRexModels?
            if let cli {
                let choice = RexCLIChoice(cli: cli, model: rexModel)
                rexModels = BoardRexModels(mate: choice, minion: choice, agent: choice)
            } else if let rexModel {
                let choice = RexCLIChoice(cli: CLIModelCatalog.defaultCLI(for: .card), model: rexModel)
                rexModels = BoardRexModels(mate: choice, minion: choice, agent: choice)
            }
            rexWorkspace = RexWorkspaceLink(
                repoPath: repo.repoPath,
                repoTitle: repo.title,
                baseBranch: repo.defaultBranch,
                autoMoveCards: true,
                useClove: repo.isCloveInitialized,
                models: rexModels
            )
        }
        let outcome: DueToday.Outcome
        do {
            outcome = try await dueToday.run(overdue: args["include_overdue"] as? Bool,
                                             instructions: args["instructions"] as? String,
                                             startMateIfNew: args["start_mate"] as? Bool ?? true)
        } catch {
            throw ToolError(error.localizedDescription)
        }
        var b = outcome.board
        if let rexWorkspace {
            b.rex = rexWorkspace
            store.updateBoard(b)
            b = store.board(b.id) ?? b
        }
        let verb = outcome.created ? "Built" : "Updated"
        var text = "\(verb) \"\(b.name)\": \(outcome.total) tickets due, \(outcome.added) added. \(DeepLink.board(b.id).markdown)"
        if let e = dueToday.lastError { text += " Note: \(e)" }
        return result(text, boardInfo(b))
    }

    private func notifyUser(_ args: [String: Any], context: ToolContext, caller: ResolvedCaller) throws -> ToolResult {
        guard let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else { throw ToolError("Pass `message`: what the user should know or answer.") }
        let kind = (args["kind"] as? String) ?? "question"
        guard ["question", "reply_to_agent", "update"].contains(kind) else {
            throw ToolError("`kind` must be question, reply_to_agent or update.")
        }
        if caller.role == .minion {
            throw ToolError("You're the minion: you don't notify the user yourself. Put it in their Inbox with "
                            + "clawban_tell_mate (decisions and actions notify them).")
        }
        var board: Board?
        if let name = args["board"] as? String, !name.isEmpty {
            board = try resolveBoard(name, caller: caller)
            if let b = board { try enforceBoardScope(b, caller: caller, tool: "clawban_notify_user") }
        }
        let cardScope: Board? = board ?? (caller.enforcesStrictAllowlist ? caller.boardID.flatMap { store.board($0) } : nil)
        let card = args["card"] == nil ? nil : try resolveCard(args["card"], board: cardScope)
        if let card { try enforceCardScope(card, caller: caller, tool: "clawban_notify_user") }
        if board == nil, let card { board = store.board(card.boardID) }
        if board == nil, let bid = caller.boardID { board = store.board(bid) }
        if board == nil, let thread = context.t3ThreadID {
            board = store.data.boards.first { $0.isCoordinator(thread) }
        }
        if let thread = context.t3ThreadID, let b = board, b.minion?.threadID == thread {
            throw ToolError("You're the minion: you don't notify the user yourself. Put it in their Inbox with "
                            + "clawban_tell_mate (decisions and actions notify them).")
        }
        let link: DeepLink? = card.map { .card($0.id) } ?? board.map { .mate($0.id) }
        let defaultTitle: String
        switch kind {
        case "reply_to_agent": defaultTitle = "Mate wants your call on an agent"
        case "update": defaultTitle = "Mate update"
        default: defaultTitle = "Mate has a question"
        }
        let given = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = given?.isEmpty == false ? given! : defaultTitle
        let scope = [board?.name, card.map { MateNotifications.cardLabel($0) }].compactMap { $0 }.joined(separator: " · ")
        let body = scope.isEmpty ? message : scope + " — " + message
        notifier(title, body, "mate-\(kind)", link, kind != "update")
        return ToolResult(text: "Notified the user. \(link?.markdown ?? "") "
                          + (kind == "update" ? "" : "Now ask it with your question tool (AskUserQuestion) so they can pick an answer, "
                             + "or else stop and wait for their reply in this thread; don't act on it yet."),
                          data: ["kind": kind])
    }

    private func open(_ args: [String: Any], caller: ResolvedCaller) throws -> ToolResult {
        let link: DeepLink
        if args["card"] != nil {
            let scope = try scopedBoardForCardLookup(args, caller: caller, tool: "clawban_open")
            let card = try resolveCard(args["card"], board: scope)
            try enforceCardScope(card, caller: caller, tool: "clawban_open")
            link = .card(card.id)
        } else if args["board"] != nil {
            let board = try resolveBoard(args["board"], caller: caller)
            try enforceBoardScope(board, caller: caller, tool: "clawban_open")
            link = .board(board.id)
        } else if let cid = caller.cardID {
            link = .card(cid)
        } else if let bid = caller.boardID {
            link = .board(bid)
        } else if let id = store.selectedBoardID {
            link = .board(id)
        } else {
            throw ToolError("Pass `board` or `card`.")
        }
        _ = opener(link)
        return ToolResult(text: "Opened Clawban. \(link.markdown)", data: ["link": link.string])
    }
}


/// What a good card looks like. Each card's notes become the whole prompt for a T3 agent
/// (Start Agent sends the title and notes and nothing else), so cards must be explicit.
enum CardBrief {
    static let sections = "Use these sections: **Goal** (one or two sentences on the outcome). **Context** (why, "
        + "and the relevant links, Linear issues, PRs and prior decisions). **Steps** (numbered, concrete actions "
        + "naming exact files, paths, commands, services and accounts). **Done when** (a checklist of verifiable "
        + "acceptance criteria). **Verify** (the exact commands, tests or checks that prove it). **Out of scope** "
        + "(what not to touch). Name things exactly; don't write 'fix the config' when you mean a specific file."

    /// A mission stage must say how its change gets shown working in the running app before its PR.
    static let proof = "Add a **Proof** section: how to show the change working in the running app (the steps to run in the app, "
        + "what you should see, and a screenshot saved to a path), not just that tests pass. " + proofInPR

    /// Where a mission stage's agent writes its proof: Clawban reads the PR's Proof section and records it for the stage.
    static let proofInPR = "Put the proof in the PR description under a `## Proof` heading (numbered steps, what you saw, "
        + "screenshot or video links)."

    /// `sections` for a mission stage: the same brief plus the Proof section.
    static let missionSections = sections + " " + proof

    /// A **Proof** section: a line that starts with the word Proof (bold, a heading or `Proof:`), with real content
    /// before the next section.
    static func hasProof(_ notes: String) -> Bool {
        guard let head = notes.range(of: #"(?im)^[ \t>#*_-]*proof\b[*_:]*"#, options: .regularExpression) else { return false }
        var rest = String(notes[head.upperBound...])
        if let next = rest.range(of: #"(?im)^[ \t>#*_-]*(goal|context|steps|done when|verify|out of scope)\b"#, options: .regularExpression) {
            rest = String(rest[..<next.lowerBound])
        }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_:#-"))).count >= 20
    }

    static let guidance = "IMPORTANT: a card's notes are the entire prompt an agent gets when someone presses "
        + "Start Agent. That agent does not see this conversation, so write every card so a capable engineer "
        + "with no context could finish it without asking a question. " + sections

    /// Too short, or missing acceptance criteria, to hand to an agent.
    static func isThin(_ notes: String) -> Bool {
        let text = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        let hasCriteria = lower.contains("done when") || lower.contains("acceptance") || lower.contains("- [ ]")
        return text.count < 280 || !hasCriteria
    }
}


/// What a mate needs to know to draw a napkin sketch with `clawban_sketch`.
enum SketchGuide {
    static let description = "Draw a napkin sketch: boxes and arrows, side-by-side options, a checklist, a sticky note. Describe "
        + "WHAT to draw and Clawban draws it by hand-style and shows it in the mate panel's Canvas tab and inline in the chat. "
        + "REACH FOR THIS FIRST: a picture beats a paragraph. Explaining how something fits together, what happens in what "
        + "order, where things stand, or the options in a decision? Sketch it and keep your words to a sentence or two. "
        + "Blocks (up to 8, in order): `flow` {nodes:[{id,label,note?,tone?}], edges:[{from,to,label?,dashed?}], caption?} for "
        + "architectures, pipelines and sequences (nodes are placed left to right by their edges); `compare` "
        + "{columns:[{title,points:[…],verdict?,tone?}]} for options (put your pick's verdict on it, tone good); `steps` "
        + "{items:[{label,status?: todo|doing|done|blocked,note?}]} for plans and progress; `note` {text,tone?} for a sticky "
        + "with the one thing to remember. tone is good, warn, bad or ask. Labels are short (a few words); put detail in `note`. "
        + "Give a new sketch a one-line `description`; leave `favorite` off unless the sketch is the board's main picture."

    /// Read by the mate right before it writes its reply, so it's the strongest place for the word limit.
    static let afterDrawing = "The sketch is shown in the chat, right above your reply. Now reply in one or two plain "
        + "sentences: what it shows and what you need from the user. Don't repeat what the sketch says, and no lists, "
        + "headings or bold. Anything that doesn't fit belongs in the sketch: update it (same id) instead of writing it."

    static let blocksSchema: [String: Any] = [
        "type": "array",
        "description": "The drawing, as blocks: {type: flow|compare|steps|note, …}. See the tool description for each shape.",
        "items": ["type": "object", "additionalProperties": true],
    ]
}

/// What a mate needs to know to draw a canvas; the text of `clawban_canvas_publish`'s description.
enum CanvasGuide {
    static let publishDescription = "Draw or update a canvas: an HTML page Clawban shows inside the app (the mate panel's "
        + "Canvas tab, and inline in this chat). THE CANVAS IS HOW YOU TALK TO THE USER: put status, where things are, what "
        + "is left and what is blocked on it, with diagrams, and keep your chat replies short. Make one canvas per board "
        + "and update it (pass its id) instead of making new ones. Give every new canvas a one-line `description` (what it "
        + "is for), and set `favorite: true` on the one or two canvases that represent the whole project (its plan and "
        + "status page), never on one-off sketches; favorites are listed first. Self-contained HTML only: inline <style> and <script>, "
        + "no network and no external files; images must be data: URLs. The page follows the user's theme, light or "
        + "dark, and is already styled: never hardcode text or background colors (no white or near-white text, no dark "
        + "panels); use the CSS variables below. Use h1/h2, "
        + "p, table, code, and the classes .card .kpi (with .v value and .l label) .grid (auto-fit columns) .row "
        + ".badge (.green .amber .red .blue .purple) .callout (.ok .warn .bad) .bar>i .dim .mono, and CSS variables "
        + "--bg --panel --text --dim --blue --green --amber --red --purple --cyan. "
        + "A `clawban` object is predefined: clawban.board is the LIVE board (id, name, columns[{name,role,count,"
        + "cards[{id,title,identifier,url,link,priority,due,labels,handsOff,agent{status,state,needsInput,working,branch,"
        + "failure,prs[{number,url,state,title,checks,review,draft}]}}]}], counts); clawban.onBoard(fn) runs fn now and on "
        + "every change, so render from it and the page stays current without republishing. clawban.diagram(el, {nodes:"
        + "[{id,label,status: done|running|review|todo|blocked|warn,detail}], edges:[[from,to,label?]], direction:'LR'|'TB'}) "
        + "draws a flow or dependency diagram. clawban.chart.line(el, queryResult, {area}), .bar(el, [{label,value}]), "
        + ".donut(el, [{label,value}], {center}) draw SVG charts. clawban.fmt.num(n). Links to cards (clawban://card/<id>) "
        + "and https URLs open normally. You can also write raw inline <svg> to draw anything. "
        + "Grafana: declare named queries in `data`, then in the page `clawban.query(name, {range:'1h'})` returns a promise "
        + "of {columns, rows, series, kind} and `clawban.live(name, {range, every}, (result, err) => …)` refreshes it. "
        + "Check queries first with clawban_grafana_query. Updating keeps the id and bumps the version."

    static let descriptionArg: [String: Any] = [
        "type": "string",
        "description": "One line on what this canvas is for, shown under its tab (e.g. \"Plan and status of the migration\"). "
            + "Give every new canvas one. Omit on an update to keep the current one.",
    ]

    static let favoriteArg: [String: Any] = [
        "type": "boolean",
        "description": "true for a main canvas that represents the whole project or board (its plan and status page); "
            + "favorites are shown first. Favorite one or two, never one-off sketches. Omit on an update to keep it as is.",
    ]
}
