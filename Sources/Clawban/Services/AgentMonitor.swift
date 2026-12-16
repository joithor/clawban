import AppKit
import Foundation
import Observation
import os
import UserNotifications

/// Starts T3 Code threads for cards and keeps their status current by polling `t3 thread show`.
@MainActor
@Observable
final class AgentMonitor {
    private(set) var t3Reachable: Bool?
    /// Whether Clawban can talk to Rex; stays nil while Rex is disabled and no Rex boards/cards exist.
    private(set) var rexReachable: Bool?
    /// Whether Clawban can change threads (settle, rename, answer). Apart from `t3Reachable`, which only says the CLI
    /// can read them. nil until first checked.
    private(set) var t3Control: T3Server.Connection?
    private(set) var lastError: String?
    private(set) var startingCardIDs: Set<UUID> = []

    @ObservationIgnored let runtimes: RuntimeRegistry
    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var inFlightRefresh: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var refreshGeneration: [UUID: UInt64] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var controlLoop: Task<Void, Never>?
    @ObservationIgnored private var lastSlowPoll: [UUID: Date] = [:]
    @ObservationIgnored private var mateState = MateNotifications()
    /// Mate messages waiting to be batched, per mate thread id.
    @ObservationIgnored private var mateOutbox: [String: [String]] = [:]
    @ObservationIgnored private var mateFlush: Task<Void, Never>?
    /// PRs that were already on cards when the app launched: their first fetch only records a baseline, so a PR that
    /// was green (or red) before Clawban started isn't announced again after every launch.
    @ObservationIgnored private var startupPRs: Set<String> = []
    /// PRs that turned ready, and when. Announced once they have stayed ready for `readySettle` and their card's
    /// agent has stopped: right after a push GitHub briefly reports only the first checks (all green) before the
    /// rest register, and an agent that is still working may push more.
    @ObservationIgnored private var readySince: [String: Date] = [:]
    /// When each PR's GitHub details last changed, for watched PRs' settle time (`PRWatches.isDue`).
    @ObservationIgnored private var prChangedAt: [String: Date] = [:]
    /// Watched-PR sends in flight, and when one last failed, by "thread|url".
    @ObservationIgnored private var watchSending: Set<String> = []
    @ObservationIgnored private var watchFailedAt: [String: Date] = [:]
    /// Thread id → the id of the latest message the user typed into it, as last seen (`reportUserMessages`).
    @ObservationIgnored private var seenUserMessage: [String: String] = [:]
    /// When a thread's agent last had its question answered: that answer is told as `.answered`, not again as a message.
    @ObservationIgnored private var answeredAt: [String: Date] = [:]
    /// Mission build notes being sent right now, so a slow send isn't repeated by the next poll.
    @ObservationIgnored private var missionNotesSending: Set<String> = []
    /// The latest message the user typed into each thread themselves; replaced in tests.
    @ObservationIgnored var userMessages: @Sendable (_ threadIDs: [String]) -> [String: T3UserMessages.Message] = {
        T3UserMessages.latest(threadIDs: $0)
    }
    @ObservationIgnored var readySettle: TimeInterval = 120
    @ObservationIgnored var mateBatchDelay: Duration = .seconds(5)
    /// Sends a message to a T3 thread; replaced in tests.
    @ObservationIgnored var sendToThread: @Sendable (_ threadID: String, _ message: String) async throws -> Void = {
        try await T3Client.send(threadID: $0, message: $1)
    }
    /// Starts a T3 thread; replaced in tests.
    @ObservationIgnored var startThread: @Sendable (_ request: StartRequest) async throws -> (id: String, link: String?) = { r in
        try await T3Client.startThread(projectID: r.projectID, title: r.title, prompt: r.prompt,
                                       baseBranch: r.baseBranch, branch: r.branch, model: r.model)
    }
    /// Reads a thread's state; replaced in tests.
    @ObservationIgnored var showThread: @Sendable (_ threadID: String) async throws -> T3ThreadSnapshot = {
        try await T3ThreadReader.shared.read(threadID: $0)
    }
    /// Requests the thread is blocked on that T3's count misses; replaced in tests.
    @ObservationIgnored var waitingRequests: @Sendable (_ threadID: String) -> T3WaitingRequests.Waiting? = {
        T3WaitingRequests.waiting(threadID: $0)
    }
    /// What the thread still waits on after its run ended (a PR watch, a background task); replaced in tests.
    @ObservationIgnored var backgroundWork: @Sendable (_ threadID: String) -> String? = {
        T3BackgroundWork.label(threadID: $0)
    }
    /// When each recently finished thread's run ended and when the user last opened it; replaced in tests.
    @ObservationIgnored var visits: @Sendable () -> [String: T3Visits.Visit] = { T3Visits.recent() }
    /// The user's latest message in a thread (their answer to a question); replaced in tests.
    @ObservationIgnored var lastUserReply: @Sendable (_ threadID: String) async -> String? = {
        (try? await T3Client.conversation(threadID: $0, messages: 4))?.messages.last { $0.isUser }?.text
    }
    /// Why the thread's latest run failed (T3's error turn item); replaced in tests.
    @ObservationIgnored var failureDetail: @Sendable (_ threadID: String) -> T3Failures.Failure? = {
        T3Failures.latest(threadID: $0)
    }
    /// Threads the user unsettled in T3; replaced in tests.
    @ObservationIgnored var unsettledThreads: @Sendable () -> Set<String> = { T3Unsettled.threadIDs() }
    /// Shows a macOS notification; replaced in tests.
    @ObservationIgnored var postNotification: @MainActor (_ title: String, _ body: String, _ id: String, _ cardID: UUID, _ t3Link: String?) -> Void = {
        AgentMonitor.deliverNotification(title: $0, body: $1, id: $2, link: .card($3), urgent: false, t3Link: $4)
    }
    /// Shows a macOS notification for a Rex card needing input, attaching `rexSession`/`rexBlock` to `userInfo`.
    @ObservationIgnored var postRexNotification: @MainActor (_ title: String, _ body: String, _ id: String, _ cardID: UUID, _ rexSession: String, _ rexBlock: String) -> Void = {
        AgentMonitor.deliverNotification(title: $0, body: $1, id: $2, link: .card($3), urgent: false,
                                         rexSession: $4, rexBlock: $5)
    }
    /// Last GitHub PR discovery run per repo root (30 s per-repo throttle for Rex boards).
    @ObservationIgnored private var lastRexPRDiscovery: [String: Date] = [:]
    nonisolated static let rexPRDiscoveryInterval: TimeInterval = 30
    /// Renames a thread or asks T3 to generate its title (over T3's WebSocket); replaced in tests.
    @ObservationIgnored var retitleThread: @Sendable (_ threadID: String, _ update: TitleUpdate) async throws -> Void = { id, update in
        switch update {
        case .set(let title): try await T3Server.setTitle(title, threadID: id)
        case .regenerate: try await T3Server.regenerateTitle(threadID: id)
        }
    }
    /// A thread's current title in T3, read from its database; replaced in tests.
    @ObservationIgnored var threadTitle: @Sendable (_ threadID: String) -> String? = { T3ThreadState.snapshot(threadID: $0)?.title }
    /// Whether Clawban can rename threads (it has a T3 token); replaced in tests.
    @ObservationIgnored var canRetitle: () -> Bool = { T3Server.hasToken }
    @ObservationIgnored var now: () -> Date = { .now }
    @ObservationIgnored private var lastRetitleAttempt: [UUID: Date] = [:]
    @ObservationIgnored private var lastMateTitleCheck: Date?
    @ObservationIgnored private var mateTitleAttempts: [String: Date] = [:]
    nonisolated static let mateTitleCheckInterval: TimeInterval = 60
    /// Whether Clawban can message T3 threads now; replaced in tests.
    @ObservationIgnored var canMessageThreads: () -> Bool = { T3Client.isInstalled && !ClawbanApp.isDemo }
    @ObservationIgnored private var lastInstructionCheck: Date?
    @ObservationIgnored private var instructionAttempts: [String: Date] = [:]
    nonisolated static let instructionCheckInterval: TimeInterval = 60
    /// After a failed send, a thread's instruction update is retried no sooner than this.
    nonisolated static let instructionRetry: TimeInterval = 5 * 60
    /// A mate thread's latest run, for the inbox digest's lull; replaced in tests.
    @ObservationIgnored var latestRun: @Sendable (_ threadID: String) -> InboxActions.LatestRun? = {
        InboxActions.latestRun(threadID: $0)
    }
    @ObservationIgnored private var lastDigestCheck: Date?
    /// When each board's mate last got (or was sent and failed to get) an inbox digest.
    @ObservationIgnored private var digestAttempts: [UUID: Date] = [:]
    nonisolated static let digestCheckInterval: TimeInterval = 15
    /// A rename T3 undoes (it regenerates titles) isn't fought over more often than this.
    nonisolated static let mateTitleRetry: TimeInterval = 10 * 60
    nonisolated private static let log = Logger(subsystem: "Clawban", category: "AgentMonitor")

    struct StartRequest: Equatable, Sendable {
        var projectID: String
        var title: String?
        var prompt: String
        var baseBranch: String?
        var branch: String?
        /// nil is automatic: T3's project default, else the model last used there.
        var model: T3ModelChoice? = nil
    }

    enum TitleUpdate: Equatable, Sendable {
        case set(String)
        case regenerate
    }
    /// gh details (title, checks, review) for every PR the board's agents opened.
    let prs: PullRequestCache
    /// Adds GitHub labels (the card's own, else the board's) to new agent PRs.
    let labeler: PRLabeler

    init(store: AppStore, runtimes: RuntimeRegistry = RuntimeRegistry()) {
        self.store = store
        self.runtimes = runtimes
        let prs = PullRequestCache()
        self.prs = prs
        labeler = PRLabeler(store: store, prs: prs)
        if ClawbanApp.isDemo { prs.seed(DemoData.pullRequestDetails) }
        prs.onDetailsChanged = { [weak self] old, new in self?.prDetailsChanged(old: old, new: new) }
    }

    @discardableResult
    func bumpRefreshGeneration(for cardID: UUID) -> UInt64 {
        let next = (refreshGeneration[cardID] ?? 0) &+ 1
        refreshGeneration[cardID] = next
        return next
    }

    func currentRefreshGeneration(for cardID: UUID) -> UInt64 {
        refreshGeneration[cardID] ?? 0
    }

    /// Apply a Rex `child_exited` event immediately, bumping `refreshGeneration` and making `.completed`/`.failed` sticky.
    func applyRexTerminalEvent(cardID: UUID, blockID: String, exitCode: Int32, failure: String? = nil) {
        guard let card = store.card(cardID), var agent = card.agent,
              agent.effectiveRuntime == .rex, !agent.isSettled,
              agent.rex?.blockID == nil || agent.rex?.blockID == blockID else { return }
        bumpRefreshGeneration(for: cardID)
        let old = agent
        if exitCode == 0 {
            agent.status = .completed
            agent.pendingRequestCount = 0
            agent.waitingRequest = nil
            agent.waitingKind = nil
            agent.backgroundWork = nil
            agent.failure = nil
            agent.failedAt = nil
            if old.status != .completed { agent.lastFinishedAt = now() }
        } else {
            agent.status = .failed
            agent.pendingRequestCount = 0
            agent.waitingRequest = nil
            agent.waitingKind = nil
            agent.backgroundWork = nil
            agent.failure = failure ?? "Rex agent exited with status \(exitCode)."
            agent.failedAt = now()
        }
        store.setAgent(agent, for: cardID)
        transitions(card: card, old: old, new: agent)
        notifyChanges(card: store.card(cardID) ?? card, agent: agent, newFailure: exitCode != 0 && old.status != .failed)
    }

    /// Apply a Rex `block-close` event: terminal states stay sticky across post-exit auto-close;
    /// only non-terminal live states (`isActive` or `.waiting`) transition to `.missing` while preserving `CardAgent`.
    func applyRexBlockClosed(cardID: UUID, blockID: String) {
        guard var agent = store.card(cardID)?.agent,
              agent.effectiveRuntime == .rex, !agent.isSettled,
              agent.rex?.blockID == nil || agent.rex?.blockID == blockID else { return }
        bumpRefreshGeneration(for: cardID)
        guard agent.status.isActive || agent.status == .waiting else { return }
        agent.status = .missing
        agent.pendingRequestCount = 0
        agent.waitingRequest = nil
        agent.waitingKind = nil
        agent.backgroundWork = nil
        store.setAgent(agent, for: cardID)
    }

    func start() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            guard !granted else { return }
            let reason = error?.localizedDescription ?? "denied or not yet decided"
            AgentMonitor.log.notice("Notifications not allowed: \(reason, privacy: .public)")
            // Say so where it's seen: without permission every alert is silently dropped.
            Task { @MainActor in
                self?.lastError = "macOS notifications are off for Clawban. Turn them on in System Settings → Notifications → Clawban."
            }
        }
        startupPRs = Set(store.cardsWithAgents.flatMap { $0.agent?.pullRequests.map(\.url) ?? [] })
        syncRexEventStreamState()
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        controlLoop?.cancel()
        controlLoop = Task { [weak self] in
            var last = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                // Right away when the token came or went (a form can connect by itself), else once a minute.
                let tokenChanged = self.canSettle() == (self.t3Control == .notConnected)
                if tokenChanged || Date.now.timeIntervalSince(last) >= 60 {
                    last = .now
                    await self.refreshT3Control()
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        prs.start(urls: { [store] in
                      // Open PRs first, so after a launch the ones on screen fill in before old merged ones.
                      let refs = store.cardsWithAgents.flatMap { $0.agent?.pullRequests ?? [] }
                      let isOpen = { (r: PullRequestRef) in r.state != "merged" && r.state != "closed" }
                      return refs.filter(isOpen).map(\.url)
                          + store.boards.filter { !$0.isCompleted }.flatMap { $0.prWatches.map(\.url) }
                          + refs.filter { !isOpen($0) }.map(\.url)
                  },
                  working: { [store] in
                      Set(store.cardsWithAgents.filter { $0.agent?.status.isActive == true }
                          .flatMap { $0.agent?.pullRequests.map(\.url) ?? [] })
                  })
    }

    // MARK: T3 connection

    /// Asks T3 whether Clawban's token works, and gets a new one; replaced in tests.
    @ObservationIgnored var checkT3Control: @Sendable () async -> T3Server.Connection = { await T3Server.checkConnection() }
    @ObservationIgnored var issueT3Token: @Sendable () async throws -> Void = { try await T3Server.connect() }

    func refreshT3Control() async {
        if ClawbanApp.isDemo {
            // `-demo -demo-t3-disconnected` shows the setup state.
            if t3Control == nil {
                t3Control = ProcessInfo.processInfo.arguments.contains("-demo-t3-disconnected") ? .notConnected : .connected
            }
            return
        }
        let connection = await checkT3Control()
        if connection != t3Control { t3Control = connection }
    }

    /// Gives Clawban its T3 session (a new one replaces a rejected one). Returns an error message, or nil on success.
    @discardableResult
    func connectT3() async -> String? {
        if ClawbanApp.isDemo { t3Control = .connected; return nil }
        do { try await issueT3Token() } catch { return error.localizedDescription }
        await refreshT3Control()
        // What failed for want of a connection is no longer worth a banner.
        if t3Control == .connected { lastError = nil }
        return nil
    }

    /// The user asked for something that changes a thread: connect first if Clawban never was.
    private func connectIfNeeded() async -> String? {
        canSettle() ? nil : await connectT3()
    }

    // MARK: Starting work

    static func branchName(for card: Card) -> String {
        let slug = card.title.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            .prefix(40)
        // Linear links a branch to its issue when the branch name contains the identifier.
        if let id = card.linearIssue?.identifier { return "clawban/\(id.lowercased())-\(slug)" }
        return "clawban/\(slug)-\(card.id.uuidString.prefix(4).lowercased())"
    }

    /// The branch to try on the nth attempt: `branch` itself, then `branch-2`, `branch-3`…
    nonisolated static func branchName(_ branch: String, attempt: Int) -> String {
        guard attempt > 1 else { return branch }
        // The title is cut at 40 characters, which can leave a trailing dash.
        return branch.trimmingCharacters(in: CharacterSet(charactersIn: "-")) + "-\(attempt)"
    }

    /// T3 refused to start a thread because this branch is taken, e.g.
    /// `Branch "clawban/x" already exists in project "web-app". No thread was created. …`
    nonisolated static func isBranchTaken(_ error: Error, branch: String) -> Bool {
        error.localizedDescription.localizedCaseInsensitiveContains("branch \"\(branch)\" already exists")
    }

    nonisolated static let maxBranchAttempts = 20

    /// Starts the thread. A card only starts an agent when it has no thread to go on with, so a branch left by an
    /// earlier one (e.g. its thread was deleted in T3) is kept as it is and the new thread gets the next free name.
    private func startThreadOnFreeBranch(_ request: StartRequest) async throws -> (id: String, link: String?) {
        guard let branch = request.branch else { return try await startThread(request) }
        var request = request
        var attempt = 1
        while true {
            let name = Self.branchName(branch, attempt: attempt)
            request.branch = name
            do {
                return try await startThread(request)
            } catch where attempt < Self.maxBranchAttempts && Self.isBranchTaken(error, branch: name) {
                Self.log.info("Branch \(name, privacy: .public) is taken; trying the next name")
                attempt += 1
            }
        }
    }

    static func prompt(for card: Card, board: Board, extra: String) -> String {
        // Gate `/` slash-command passthrough strictly on `card.allowSlashPassthrough == true`
        // (set only by local QuickTaskSheet creation and cleared on any MCP `notes` edit).
        let notes = card.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if card.allowSlashPassthrough == true, notes.hasPrefix("/") {
            let more = extra.trimmingCharacters(in: .whitespacesAndNewlines)
            return more.isEmpty ? notes : notes + "\n\n" + more
        }
        let isRex = card.effectiveRuntime == .rex || board.effectiveRuntime == .rex
        if isRex {
            let nonce = PromptFraming.randomNonce()
            var p = PromptFraming.instruction(nonce: nonce) + "\n\n"
            p += "# " + PromptFraming.wrap(card.title, nonce: nonce) + "\n\n"
            if let l = card.linearIssue { p += "Linear issue: \(l.identifier) (\(l.url))\n\n" }
            if !card.notes.isEmpty { p += PromptFraming.wrap(card.notes, nonce: nonce) + "\n\n" }
            if !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p += extra + "\n\n" }
            return p + BoardCanvasPrompt.section(board) + promptFooter(identifier: card.linearIssue?.identifier)
        }
        var p = "# \(card.title)\n\n"
        if let l = card.linearIssue { p += "Linear issue: \(l.identifier) (\(l.url))\n\n" }
        if !card.notes.isEmpty { p += card.notes + "\n\n" }
        if !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p += extra + "\n\n" }
        // A mission stage's proof is read from its PR (`PRProof`), so its agent must write it there.
        if card.missionID != nil { p += CardBrief.proofInPR + "\n\n" }
        return p + BoardCanvasPrompt.section(board) + promptFooter(identifier: card.linearIssue?.identifier)
    }

    /// How many of the ticket's latest comments `ticketPrompt` includes.
    static let ticketPromptComments = 8

    /// An agent prompt built from a freshly fetched Linear ticket: its title, link, description, latest comments,
    /// then any extra instructions and the standard footer.
    static func ticketPrompt(_ issue: LinearIssueDetail, extra: String, board: Board? = nil) -> String {
        let isRex = board?.effectiveRuntime == .rex
        if isRex {
            let nonce = PromptFraming.randomNonce()
            var p = PromptFraming.instruction(nonce: nonce) + "\n\n"
            p += "# \(issue.identifier) " + PromptFraming.wrap(issue.title, nonce: nonce) + "\n\n\(issue.url)\n\n"
            let description = (issue.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty { p += PromptFraming.wrap(description, nonce: nonce) + "\n\n" }
            let comments = (issue.comments?.nodes ?? [])
                .filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.createdAt < $1.createdAt }
                .suffix(ticketPromptComments)
            if !comments.isEmpty {
                p += "## Comments\n\n"
                for c in comments {
                    let date = LinearDates.parse(c.createdAt) != nil ? String(c.createdAt.prefix(10)) : nil
                    let byline = [c.user?.name, date].compactMap { $0 }.joined(separator: ", ")
                    p += (byline.isEmpty ? "" : "**\(byline)**:\n")
                        + PromptFraming.wrap(c.body.trimmingCharacters(in: .whitespacesAndNewlines), nonce: nonce) + "\n\n"
                }
            }
            if !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p += extra + "\n\n" }
            return p + BoardCanvasPrompt.section(board) + promptFooter(identifier: issue.identifier)
        }
        var p = "# \(issue.identifier) \(issue.title)\n\n\(issue.url)\n\n"
        let description = (issue.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty { p += description + "\n\n" }
        let comments = (issue.comments?.nodes ?? [])
            .filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.createdAt < $1.createdAt }
            .suffix(ticketPromptComments)
        if !comments.isEmpty {
            p += "## Comments\n\n"
            for c in comments {
                // createdAt is ISO 8601; its first ten characters are the (UTC) day.
                let date = LinearDates.parse(c.createdAt) != nil ? String(c.createdAt.prefix(10)) : nil
                let byline = [c.user?.name, date].compactMap { $0 }.joined(separator: ", ")
                p += (byline.isEmpty ? "" : "**\(byline)**:\n") + c.body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
            }
        }
        if !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p += extra + "\n\n" }
        return p + BoardCanvasPrompt.section(board) + promptFooter(identifier: issue.identifier)
    }

    /// The instructions every agent prompt ends with.
    static func promptFooter(identifier: String?) -> String {
        """
        ---
        You are working in your own git worktree on a fresh branch. Make the change, run the relevant \
        checks, commit, push the branch and open a pull request\
        \(identifier.map { " whose title or description mentions \($0)" } ?? ""). \
        If something is ambiguous, ask before guessing.
        """
    }

    /// The card's new title when it follows its thread and T3 renamed the thread, else nil. A card the user
    /// renamed (its title no longer matches the thread's last title) stops following.
    nonisolated static func followedTitle(cardTitle: String, lastThreadTitle: String?, threadTitle: String?) -> String? {
        // Compare unmarked titles: adding the `[🦞 board]` mark is neither a rename by T3 nor by the user.
        let lastThreadTitle = lastThreadTitle.map(ThreadTitle.stripped)
        guard let new = threadTitle.map(ThreadTitle.stripped), !new.isEmpty,
              new != lastThreadTitle, new != cardTitle else { return nil }
        guard lastThreadTitle == nil || cardTitle == lastThreadTitle else { return nil }
        return new
    }

    /// Why a new agent can't start on the card now, or nil: its agent is still running, waiting or needs input,
    /// or a start is already in flight. A second thread would compete for the same branch.
    func startRefusal(cardID: UUID) -> String? {
        let card = store.card(cardID)
        let board = card.flatMap { store.board($0.boardID) }
        let isRex = (card?.effectiveRuntime ?? board?.effectiveRuntime) == .rex
        let target = isRex ? "Rex" : "T3"
        if startingCardIDs.contains(cardID) { return "This card's agent is already starting; open it in \(target) once it's up." }
        if card?.agent?.isLive == true { return "This card's agent is already running; open it in \(target)." }
        return nil
    }

    /// Starts the card's agent. `promptOverride` replaces the prompt built from the card (e.g. a fetched ticket).
    /// The thread is titled `[🦞 board] …`: a card's own title, or for a New T3 Session (a card that follows its
    /// thread) T3's generated title once it arrives (see `retitleIfDue`), else the prompt's first line.
    /// `model` replaces the one from Board Settings or Settings, for this start only.
    /// Whether a new agent gets its own worktree: the start's choice, else the board's; never for a folder that isn't
    /// a git repo (T3 refuses those, so the agent works in the folder itself).
    nonisolated static func usesWorktree(requested: Bool?, link: T3Link, isRepo: (String) -> Bool) -> Bool {
        (requested ?? link.usesWorktrees) && isRepo(link.workspaceRoot)
    }

    /// Replaced in tests.
    @ObservationIgnored var isGitRepo: @Sendable (String) -> Bool = { Git.isRepo($0) }

    /// Refused (returns why) while the card's agent is live or already starting; nil once started or on other errors
    /// (see `lastError`).
    @discardableResult
    func startAgent(cardID: UUID, extraInstructions: String = "", useWorktree: Bool? = nil,
                    promptOverride: String? = nil, model: T3ModelChoice? = nil,
                    rexCLI: RexCLIProvider? = nil, rexModel: String? = nil) async -> String? {
        if let refusal = startRefusal(cardID: cardID) {
            lastError = refusal
            return refusal
        }
        guard let card = store.card(cardID), let board = store.board(card.boardID) else { return nil }
        let targetRuntime = card.effectiveRuntime ?? board.effectiveRuntime
        if targetRuntime == .rex, let rexWorkspace = AppStore.effectiveRex(card, board) {
            guard let runtime = runtimes.runtime(for: .rex) else {
                let message = "Rex runtime is not enabled."
                lastError = message
                return message
            }
            startingCardIDs.insert(cardID)
            defer { startingCardIDs.remove(cardID) }
            bumpRefreshGeneration(for: cardID)
            let worktree = (useWorktree ?? rexWorkspace.usesWorktrees) && isGitRepo(rexWorkspace.repoPath)
            let req = AgentStartRequest(
                cardID: cardID,
                boardID: board.id,
                boardName: board.name,
                title: card.title,
                prompt: promptOverride ?? Self.prompt(for: card, board: board, extra: extraInstructions),
                baseBranch: worktree ? rexWorkspace.baseBranch : nil,
                branch: worktree ? Self.branchName(for: card) : nil,
                useWorktree: worktree,
                rexWorkspace: rexWorkspace,
                rexCLI: rexCLI ?? rexWorkspace.models?.agent?.cli,
                rexModel: rexModel ?? rexWorkspace.models?.agent?.model,
                allowSlashPassthrough: card.allowSlashPassthrough == true
            )
            let previousRex = card.agent?.effectiveRuntime == .rex ? card.agent?.rex : nil
            let previousPRs = card.agent?.pullRequests ?? []
            do {
                let result = try await runtime.start(req)
                if let previousRex, let rexRT = runtime as? RexRuntime {
                    rexRT.tokenStore.revokeToken(agentID: previousRex.agentID)
                    CLIModelCatalog.deletePromptFile(agentID: previousRex.agentID, promptsDirectory: rexRT.promptsDirectory)
                    rexRT.telemetry.deleteStateFiles(agentID: previousRex.agentID)
                    rexRT.telemetry.clearRecordedExit(for: previousRex.blockID)
                }
                var agent = CardAgent(threadID: result.threadID, link: result.link, status: .starting,
                                      branch: result.branch, worktreePath: result.worktreePath,
                                      pullRequests: previousPRs, runtime: .rex, rex: result.rex)
                agent.startedAt = now()
                store.setAgent(agent, for: cardID)
                mateState.setBaseline(cardID: cardID, agent: agent)
                lastError = nil
                if rexWorkspace.autoMoveCards { advance(cardID, to: .inProgress, why: "its agent started") }
                await refresh(cardID: cardID)
            } catch {
                lastError = error.localizedDescription
            }
            return nil
        }

        guard let t3 = AppStore.effectiveT3(card, board) else { return nil }
        startingCardIDs.insert(cardID)
        defer { startingCardIDs.remove(cardID) }
        bumpRefreshGeneration(for: cardID)
        let follows = card.titleFollowsThread == true
        let generate = follows && canRetitle()
        let base = follows ? card.title : (card.linearIssue.map { "\($0.identifier) " } ?? "") + card.title
        // git runs off the main thread (it's a process; a slow or hung one would freeze the app).
        let isGitRepo = isGitRepo
        let isRepo = await Task.detached { isGitRepo(t3.workspaceRoot) }.value
        let worktree = Self.usesWorktree(requested: useWorktree, link: t3, isRepo: { _ in isRepo })
        let request = StartRequest(
            projectID: t3.projectID, title: generate ? nil : ThreadTitle.prefixed(base, board: board.name),
            prompt: promptOverride ?? Self.prompt(for: card, board: board, extra: extraInstructions),
            baseBranch: worktree ? t3.baseBranch : nil,
            branch: worktree ? Self.branchName(for: card) : nil,
            model: model ?? T3Client.configuredModel(for: .agent, board: board))
        do {
            let result = try await startThreadOnFreeBranch(request)
            var agent = CardAgent(threadID: result.id, link: result.link, status: .starting)
            agent.startedAt = now()
            agent.titlePrefixed = generate ? false : true
            store.setAgent(agent, for: cardID)
            mateState.setBaseline(cardID: cardID, agent: agent)
            lastError = nil
            if t3.autoMoveCards { advance(cardID, to: .inProgress, why: "its agent started") }
            // The first look records the first-line title; only then ask T3 for a generated one.
            await refresh(cardID: cardID)
            if generate {
                do {
                    try await retitleThread(result.id, .regenerate)
                } catch {
                    Self.log.error("Couldn't ask T3 to title thread \(result.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
        return nil
    }

    func send(cardID: UUID, message: String) async {
        guard let initialAgent = store.card(cardID)?.agent else { return }
        bumpRefreshGeneration(for: cardID)
        if initialAgent.effectiveRuntime == .rex {
            guard let runtime = runtimes.runtime(for: .rex) else {
                lastError = "Rex runtime is not enabled."
                return
            }
            do {
                try await runtime.send(to: initialAgent, message: message, automated: false)
                bumpRefreshGeneration(for: cardID)
                if var updated = store.card(cardID)?.agent, updated.threadID == initialAgent.threadID {
                    updated.status = .running
                    updated.pendingRequestCount = 0
                    updated.waitingRequest = nil
                    updated.waitingKind = nil
                    updated.turnDismissed = nil
                    updated.updatedAt = now()
                    store.setAgent(updated, for: cardID)
                }
                lastError = nil
                if let card = store.card(cardID), let agent = card.agent,
                   let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent) {
                    queueForMate(mate, MateNotifications.line(for: card, .userMessaged(message, via: "Clawban, on the card")))
                }
            } catch {
                lastError = error.localizedDescription
            }
            return
        }
        let threadID = initialAgent.threadID
        do {
            try await T3Client.send(threadID: threadID, message: message)
            bumpRefreshGeneration(for: cardID)
            lastError = nil
            if let card = store.card(cardID), let agent = card.agent,
               let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent) {
                queueForMate(mate, MateNotifications.line(for: card, .userMessaged(message, via: "Clawban, on the card")))
            }
            await refresh(cardID: cardID)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Settles or unsettles the card's T3 thread; replaced in tests.
    @ObservationIgnored var settleThread: @Sendable (_ threadID: String, _ settled: Bool) async throws -> Void = {
        try await T3Server.setSettled($1, threadID: $0)
    }

    /// Cards Clawban is unsettling right now: `setSettled` moves them, so the poll doesn't.
    @ObservationIgnored private var unsettlingCardIDs: Set<UUID> = []

    /// Settle (file away as done) or unsettle the card's T3 thread. Returns an error message, or nil on success.
    /// Unsettling a settled thread moves the card back to In Progress (like an unsettle in T3); `why` is the move's
    /// reason. When the user asks, Clawban connects to T3 first if it isn't; for an agent (`byUser` false) it doesn't.
    /// Active Rex runtime when enabled, nil when Rex is disabled (`D1`).
    var rexRuntime: RexRuntime? {
        runtimes.runtime(for: .rex) as? RexRuntime
    }

    /// Read-only (`--autostart=false`) Rex reachability probe for `IntegrationsFooter` so Rex status resolves
    /// even when there are 0 active Rex cards. Strict D1 no-op when Rex is disabled.
    func refreshRexReachability() async {
        guard !ClawbanApp.isDemo, !ClawbanApp.isTesting, let rexRT = rexRuntime else {
            if !RuntimeRegistry.rexEnabled() { rexReachable = nil }
            return
        }
        do {
            _ = try await rexRT.rexClient.listSessions()
            if rexReachable == false { lastError = nil }
            rexReachable = true
        } catch {
            rexReachable = false
        }
    }

    @discardableResult
    func setSettled(_ settled: Bool, cardID: UUID, why: String = "you unsettled its thread", byUser: Bool = true,
                    removeWorktree: Bool = false, keepForks: Bool = false) async -> String? {
        guard let old = store.card(cardID)?.agent else { return "This card has no agent thread." }
        bumpRefreshGeneration(for: cardID)
        if old.effectiveRuntime == .rex {
            if !settled {
                let message = "Rex panes cannot be unsettled; start or re-attach a pane instead."
                lastError = message
                return message
            }
            guard let runtime = runtimes.runtime(for: .rex) else {
                let message = "Rex runtime is not enabled."
                lastError = message
                return message
            }
            let threadID = old.threadID
            let approveCloveSteps: Bool = {
                guard let card = store.card(cardID), let board = store.board(card.boardID) else { return false }
                return AppStore.effectiveRex(card, board)?.approvesCloveSteps ?? false
            }()
            do {
                if let rexRT = runtime as? RexRuntime {
                    try await rexRT.settle(agent: old, settled: true, removeWorktree: removeWorktree,
                                           keepForks: keepForks, approveCloveSteps: approveCloveSteps)
                } else {
                    try await runtime.settle(agent: old, settled: true, removeWorktree: removeWorktree)
                }
                bumpRefreshGeneration(for: cardID)
                if var agent = store.card(cardID)?.agent, agent.threadID == threadID {
                    agent.settled = true
                    store.setAgent(agent, for: cardID)
                }
                lastError = nil
                return nil
            } catch {
                lastError = error.localizedDescription
                return error.localizedDescription
            }
        }
        if byUser, let error = await connectIfNeeded() {
            lastError = error
            return error
        }
        let threadID = old.threadID
        if !settled { unsettlingCardIDs.insert(cardID) }
        defer { if !settled { unsettlingCardIDs.remove(cardID) } }
        do {
            try await settleThread(threadID, settled)
            bumpRefreshGeneration(for: cardID)
            // Finished cards are polled rarely (merged-PR cards never), so record it here.
            if var agent = store.card(cardID)?.agent, agent.threadID == threadID {
                agent.settled = settled ? true : nil
                store.setAgent(agent, for: cardID)
                if !settled, old.isSettled, let card = store.card(cardID), store.t3(for: card)?.autoMoveCards == true {
                    reopen(cardID, why: why)
                }
            }
            lastError = nil
            return nil
        } catch {
            lastError = error.localizedDescription
            return error.localizedDescription
        }
    }

    // MARK: Complete board

    /// Complete Board: marks the board completed (so its mate and minion hear nothing more), then settles its
    /// mate, minion and the finished card threads `BoardCompletion.plan` picks. Returns an error message when a
    /// thread couldn't be settled; the board stays completed either way.
    @discardableResult
    func completeBoard(_ boardID: UUID) async -> String? {
        guard let board = store.board(boardID) else { return "No such board." }
        let plan = BoardCompletion.plan(board: board, cards: store.cards(in: boardID))
        store.setCompleted(true, boardID: boardID)
        for thread in plan.coordinatorThreads { mateOutbox[thread] = nil }
        let t3Coordinators = [board.mate, board.minion].compactMap { $0 }.filter { $0.effectiveRuntime == .t3 }.map(\.threadID)
        let hasT3Cards = plan.cardIDs.contains { store.card($0)?.agent?.effectiveRuntime == .t3 }
        if (!t3Coordinators.isEmpty || hasT3Cards), let error = await connectIfNeeded() {
            return finish([error], verb: "settle", count: plan.coordinatorThreads.count + plan.cardIDs.count)
        }
        var failures: [String] = []
        for thread in t3Coordinators {
            do { try await settleThread(thread, true) } catch { failures.append(error.localizedDescription) }
        }
        for cardID in plan.cardIDs {
            if let error = await setSettled(true, cardID: cardID, byUser: false) { failures.append(error) }
        }
        return finish(failures, verb: "settle")
    }

    /// Reopen Board: clears the completed mark and unsettles the mate and minion. Card threads stay as they are.
    @discardableResult
    func reopenBoard(_ boardID: UUID) async -> String? {
        guard let board = store.board(boardID) else { return "No such board." }
        store.setCompleted(false, boardID: boardID)
        let t3Coordinators = [board.mate, board.minion].compactMap { $0 }.filter { $0.effectiveRuntime == .t3 }.map(\.threadID)
        if !t3Coordinators.isEmpty, let error = await connectIfNeeded() {
            return finish([error], verb: "unsettle", count: t3Coordinators.count)
        }
        var failures: [String] = []
        for thread in t3Coordinators {
            do { try await settleThread(thread, false) } catch { failures.append(error.localizedDescription) }
        }
        return finish(failures, verb: "unsettle")
    }

    private func finish(_ failures: [String], verb: String, count: Int? = nil) -> String? {
        guard let first = failures.first else { return nil }
        let message = "Couldn't \(verb) \(count ?? failures.count) thread(s): \(first)"
        lastError = message
        return message
    }

    // MARK: Settle on Done

    /// Whether Clawban can settle threads (it has a T3 token); replaced in tests.
    @ObservationIgnored var canSettle: () -> Bool = { T3Server.hasToken }
    /// Failed automatic settles this session, per card: how many and when the last one ran.
    @ObservationIgnored private var autoSettleAttempts: [UUID: (count: Int, last: Date)] = [:]
    nonisolated static let autoSettleRetryInterval: TimeInterval = 180
    nonisolated static let autoSettleMaxAttempts = 3

    /// Settle the T3 thread of every card sitting in a Done column, once per stay there, however it got there
    /// (auto-move, drag, menu, MCP, Linear pull), including cards already in Done when this first runs. Skips
    /// mate threads, agents still working (settled once they stop), boards with the setting off, and runs while
    /// T3 isn't connected. Leaving Done never unsettles; it only re-arms the card for its next time in Done.
    /// Failures retry every few minutes and stop after a few attempts until the next launch.
    func settleDoneCards() async {
        let boards = store.boards
        let mates = Set(boards.flatMap { [$0.mate?.threadID, $0.minion?.threadID].compactMap { $0 } })
        var connected: Bool?
        for card in store.cardsWithAgents {
            guard let agent = card.agent, let board = boards.first(where: { $0.id == card.boardID }) else { continue }
            let inDone = board.columns.first { $0.id == card.columnID }?.role == .done
            guard inDone else {
                autoSettleAttempts[card.id] = nil
                if agent.doneSettleHandled == true {
                    var cleared = agent
                    cleared.doneSettleHandled = nil
                    store.setAgent(cleared, for: card.id)
                }
                continue
            }
            guard agent.doneSettleHandled != true, !mates.contains(agent.threadID),
                  board.settlesThreadsOnDone else { continue }
            if agent.isSettled {
                var handled = agent
                handled.doneSettleHandled = true
                store.setAgent(handled, for: card.id)
                continue
            }
            // Nothing left on the agent: not running, no background work, not waiting on the user.
            guard !agent.isWorking, !agent.needsInput, agent.status != .missing else { continue }
            if agent.effectiveRuntime == .rex {
                // Never silently auto-settle multi-pane Rex windows (REQ-10).
                if (agent.rex?.paneCount ?? 1) > 1 { continue }
                guard let runtime = runtimes.runtime(for: .rex) else { continue }
                if let a = autoSettleAttempts[card.id],
                   a.count >= Self.autoSettleMaxAttempts || now().timeIntervalSince(a.last) < Self.autoSettleRetryInterval { continue }
                let attempt = (autoSettleAttempts[card.id]?.count ?? 0) + 1
                autoSettleAttempts[card.id] = (attempt, now())
                do {
                    let removeWorktree = AppStore.effectiveRex(card, board)?.autoRemovesCleanWorktree == true
                    try await runtime.settle(agent: agent, settled: true, removeWorktree: removeWorktree)
                    autoSettleAttempts[card.id] = nil
                    bumpRefreshGeneration(for: card.id)
                    guard var latest = store.card(card.id)?.agent, latest.threadID == agent.threadID else { continue }
                    latest.settled = true
                    latest.doneSettleHandled = true
                    store.setAgent(latest, for: card.id)
                } catch {
                    let last = attempt >= Self.autoSettleMaxAttempts ? "; giving up until next launch" : ""
                    Self.log.error("Couldn't settle Rex pane \(agent.threadID, privacy: .public) (attempt \(attempt)\(last, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                }
                continue
            }
            if connected == nil { connected = canSettle() }
            guard connected == true else { continue }
            if let a = autoSettleAttempts[card.id],
               a.count >= Self.autoSettleMaxAttempts || now().timeIntervalSince(a.last) < Self.autoSettleRetryInterval { continue }
            let attempt = (autoSettleAttempts[card.id]?.count ?? 0) + 1
            autoSettleAttempts[card.id] = (attempt, now())
            do {
                try await settleThread(agent.threadID, true)
                autoSettleAttempts[card.id] = nil
                guard var latest = store.card(card.id)?.agent, latest.threadID == agent.threadID else { continue }
                latest.settled = true
                latest.doneSettleHandled = true
                store.setAgent(latest, for: card.id)
            } catch {
                let last = attempt >= Self.autoSettleMaxAttempts ? "; giving up until next launch" : ""
                Self.log.error("Couldn't settle thread \(agent.threadID, privacy: .public) (attempt \(attempt)\(last, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Point the card at another of its T3 threads ("Switch Thread…"). The old one is kept in the card's past
    /// threads. What the new thread already did isn't told again: it becomes the notification baseline.
    func switchThread(cardID: UUID, to thread: T3ThreadSummary) async {
        guard let card = store.card(cardID), card.agent.map({ T3Import.key($0.threadID) }) != T3Import.key(thread.id)
        else { return }
        bumpRefreshGeneration(for: cardID)
        let agent = ThreadSwitch.agent(switchingTo: thread, from: card.agent)
        store.setAgent(agent, for: cardID)
        mateState.setBaseline(cardID: cardID, agent: agent)
        lastRefreshAt[cardID] = nil
        await refresh(cardID: cardID)
    }

    func detach(cardID: UUID) {
        bumpRefreshGeneration(for: cardID)
        if let agent = store.card(cardID)?.agent, agent.effectiveRuntime == .rex,
           let rexRT = runtimes.runtime(for: .rex) as? RexRuntime {
            rexRT.detachCleanup(agent: agent)
        }
        store.setAgent(nil, for: cardID)
        mateState.forget(cardID: cardID)
    }

    // MARK: Polling

    func shouldPoll(_ agent: CardAgent, cardID: UUID, unsettled: Set<String>) -> Bool {
        if agent.effectiveRuntime == .rex && agent.isSettled { return false }
        if agent.status.isActive || agent.needsInput || agent.isBackgroundWorking || agent.hasFailed
            || agent.status == .unknown { return true }
        if agent.status == .missing { return false }
        // Merged cards: a settled thread only when T3 shows it unsettled; otherwise now and then, in case the
        // thread ran again and opened another PR.
        if agent.allPRsDone {
            if agent.isSettled { return agent.effectiveRuntime == .t3 && unsettled.contains(agent.threadID) }
            return Self.recheckMerged(lastRefresh: lastRefreshAt[cardID], finishedAt: agent.lastFinishedAt, now: now())
        }
        // Finished threads: check now and then for a PR being opened or merged, or a follow-up run.
        let last = lastSlowPoll[cardID] ?? .distantPast
        guard Date.now.timeIntervalSince(last) > 60 else { return false }
        lastSlowPoll[cardID] = .now
        return true
    }

    @ObservationIgnored var runSignatures: @Sendable () -> [String: String] = { T3RunSignatures.latest() }
    @ObservationIgnored var isAppActive: () -> Bool = { NSApplication.shared.isActive }
    @ObservationIgnored private var lastSignature: [String: String] = [:]
    nonisolated static let liveRefreshInterval: TimeInterval = 5
    nonisolated static let backgroundRefreshInterval: TimeInterval = 20

    /// When the last refresh of each card started. In memory: after a launch every merged card is checked once.
    @ObservationIgnored private var lastRefreshAt: [UUID: Date] = [:]
    /// The backstop for merged cards whose thread ran again without T3 telling us when it finished.
    nonisolated static let mergedRecheckInterval: TimeInterval = 10 * 60

    /// Re-check a merged, unsettled card: once after launch, when its thread finished a run since the last check,
    /// or every `mergedRecheckInterval`.
    nonisolated static func recheckMerged(lastRefresh: Date?, finishedAt: Date?, now: Date) -> Bool {
        guard let lastRefresh else { return true }
        if let finishedAt, finishedAt > lastRefresh { return true }
        return now.timeIntervalSince(lastRefresh) >= mergedRecheckInterval
    }

    /// Lazily starts or stops the Tier 2 `rex events` stream as `rexEnabled` toggles at runtime,
    /// ensuring zero background spawns when Rex is off (D1) and immediate activation without restart when enabled.
    func syncRexEventStreamState() {
        guard !ClawbanApp.isTesting, !ClawbanApp.isDemo else { return }
        if let rexRT = runtimes.runtime(for: .rex) as? RexRuntime {
            if !rexRT.telemetry.isEventStreamRunning {
                rexRT.telemetry.pruneStaleStateFiles()
                rexRT.telemetry.startEventStream(
                    onEvent: { [weak self] event in
                        Task { @MainActor [weak self] in
                            self?.handleRexStreamEvent(event)
                        }
                    },
                    onReconcile: { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.pollOnce()
                        }
                    }
                )
            }
        } else if let rawRex = runtimes.registeredRuntimeIgnoringGate(for: .rex) as? RexRuntime,
                  rawRex.telemetry.isEventStreamRunning {
            rawRex.telemetry.stopEventStream()
        }
    }

    func stopRexEventStream() {
        if let rawRex = runtimes.registeredRuntimeIgnoringGate(for: .rex) as? RexRuntime {
            rawRex.telemetry.stopEventStream()
        }
    }

    func pollOnce() async {
        HangWatchdog.mark("AgentMonitor.pollOnce")
        syncRexEventStreamState()
        let allWithAgents = store.cardsWithAgents
        let t3Cards = allWithAgents.filter { $0.agent?.effectiveRuntime == .t3 }
        let rexCards = allWithAgents.filter { $0.agent?.effectiveRuntime == .rex }

        let settledMerged = t3Cards.contains { $0.agent.map { $0.isSettled && $0.allPRsDone } ?? false }
        let unsettledThreads = unsettledThreads
        let unsettled = settledMerged ? await Task.detached { unsettledThreads() }.value : []
        let t3Targets = t3Cards.filter { c in c.agent.map { shouldPoll($0, cardID: c.id, unsettled: unsettled) } ?? false }
        // A refresh reads T3's database (cheap); the CLI (a whole Electron process) only backs it up now and then, see
        // `T3ThreadReader`. Live cards are refreshed when their latest run changed, or every `liveRefreshInterval`
        // (longer while the app is in the background).
        let signatures = t3Targets.isEmpty ? [:] : await Task.detached { [runSignatures] in runSignatures() }.value
        let interval = isAppActive() ? Self.liveRefreshInterval : Self.backgroundRefreshInterval
        for card in t3Targets {
            guard let threadID = card.agent?.threadID else { continue }
            let signature = signatures[threadID]
            guard T3RunSignatures.needsRefresh(lastRefresh: lastRefreshAt[card.id], now: now(), signature: signature,
                                               lastSignature: lastSignature[threadID], interval: interval) else { continue }
            lastSignature[threadID] = signature
            await refresh(cardID: card.id)
        }
        if !t3Cards.isEmpty {
            let visits = visits
            store.applyT3Visits(await Task.detached { visits() }.value)
        }

        // Rex cards poll independently in bounded parallel chunks and commit inside `store.batch` without touching T3 SQLite.
        let rexTargets = rexCards.filter { c in
            guard let agent = c.agent, shouldPoll(agent, cardID: c.id, unsettled: []) else { return false }
            guard let last = lastRefreshAt[c.id] else { return true }
            return now().timeIntervalSince(last) >= interval
        }
        if !rexTargets.isEmpty {
            await pollRexTargets(rexTargets)
            await discoverRexPRsIfDue(for: rexCards)
        }

        labeler.retryDue()
        announceSettledReady()
        await deliverWatchedPRs()
        await deliverMissionBuildNotes()
        await reportUserMessages()
        await reconcileMateTitles()
        await sendInstructionUpdates()
        await sendInboxDigests()
        await settleDoneCards()
        if t3Targets.isEmpty, t3Reachable == nil, T3Client.isInstalled {
            t3Reachable = FileManager.default.fileExists(atPath: T3Client.stateDBPath)
        }
    }

    /// Mates must be titled `[⚓ mate]: …` in T3. One adopted from an existing thread, or one T3 renamed, gets the
    /// mark added, keeping its name. Checked every minute from T3's database; a rename is retried at most every
    /// `mateTitleRetry`, and only when Clawban can rename threads. Completed boards are left alone.
    func reconcileMateTitles() async {
        let t = now()
        if let last = lastMateTitleCheck, t.timeIntervalSince(last) < Self.mateTitleCheckInterval { return }
        lastMateTitleCheck = t
        guard canRetitle() else { return }
        let read = threadTitle
        for board in store.boards where !board.isCompleted {
            guard let mate = board.mate, mate.effectiveRuntime == .t3 else { continue }
            let threadID = mate.threadID
            if let last = mateTitleAttempts[threadID], t.timeIntervalSince(last) < Self.mateTitleRetry { continue }
            let current = await Task.detached { read(threadID) }.value
            // No title read means T3 doesn't know the thread (yet): nothing to fix.
            guard let current, let fixed = MateTitle.reconciled(current: current, board: board) else {
                mateTitleAttempts[threadID] = nil
                continue
            }
            mateTitleAttempts[threadID] = t
            do {
                try await retitleThread(threadID, .set(fixed))
            } catch {
                Self.log.error("Couldn't retitle mate thread \(threadID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Mates and minions started before the instructions last changed get one `[Clawban]` message with what changed
    /// for their role (`MateUpdates`); then their link records the new version, so it's never sent twice. Checked at
    /// most every minute; a failed send is retried after `instructionRetry`. A thread nothing applies to is just
    /// marked current. Completed boards are skipped until they're reopened.
    func sendInstructionUpdates() async {
        let t = now()
        if let last = lastInstructionCheck, t.timeIntervalSince(last) < Self.instructionCheckInterval { return }
        lastInstructionCheck = t
        guard canMessageThreads(), t3Reachable != false else { return }
        let current = MateUpdates.currentVersion
        var due: [(boardID: UUID, threadID: String, message: String)] = []
        for board in store.boards where !board.isCompleted {
            for link in [board.mate, board.minion].compactMap({ $0 }) where link.effectiveRuntime == .t3 && (link.instructionsVersion ?? 0) < current {
                guard let role = MateUpdates.role(of: link.threadID, on: board) else { continue }
                guard let message = MateUpdates.message(since: link.instructionsVersion, board: board, role: role) else {
                    store.setInstructionsVersion(current, threadID: link.threadID, boardID: board.id)
                    continue
                }
                if let last = instructionAttempts[link.threadID], t.timeIntervalSince(last) < Self.instructionRetry { continue }
                instructionAttempts[link.threadID] = t
                due.append((board.id, link.threadID, message))
            }
        }
        guard !due.isEmpty else { return }
        let send = sendToThread
        let sent = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, item) in due.enumerated() {
                group.addTask {
                    do {
                        try await send(item.threadID, item.message)
                        return (i, true)
                    } catch {
                        Self.log.error("Couldn't send updated instructions to \(item.threadID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        return (i, false)
                    }
                }
            }
            var ok: Set<Int> = []
            for await (i, success) in group where success { ok.insert(i) }
            return ok
        }
        for i in sent.sorted() {
            store.setInstructionsVersion(current, threadID: due[i].threadID, boardID: due[i].boardID)
            instructionAttempts[due[i].threadID] = nil
        }
    }

    /// A board's mate hears about inbox items it hasn't yet in one `[Clawban] Inbox while it was quiet` message, sent
    /// only during a lull (`InboxActions.isLull`) and at most every `InboxActions.digestSpacing` per board, failed
    /// sends included. Items are marked digested only when the send worked. Only boards with a minion that aren't
    /// completed; checked at most every minute.
    /// Posts the notification for open decisions and actions the mate had its chance at and didn't settle.
    @ObservationIgnored var inboxNotifier: @MainActor (_ title: String, _ body: String, _ id: String, _ link: DeepLink) -> Void = {
        AgentMonitor.deliverNotification(title: $0, body: $1, id: $2, link: $3, urgent: true)
    }

    /// What the mate chat's "copy debug info" button reports about digests.
    func digestDebug(boardID: UUID) -> (check: Date?, attempt: Date?) { (lastDigestCheck, digestAttempts[boardID]) }

    func notifyUnsettledInbox(at t: Date) {
        for board in store.boards where !board.isCompleted {
            let due = board.openInbox.filter { InboxActions.shouldNotify($0, now: t) }
            guard !due.isEmpty else { continue }
            for item in due {
                let card = item.linkedCardID.flatMap { store.card($0) }
                let scope = [board.name, card.map { MateNotifications.cardLabel($0) }].compactMap { $0 }.joined(separator: " · ")
                inboxNotifier(item.kind == .decision ? "Decision needed" : "Action needed",
                              scope + " — " + item.displaySummary, "inbox-\(item.id)", .inbox(board.id))
            }
            store.markInboxNotified(Set(due.map(\.id)), boardID: board.id, at: t)
        }
    }

    /// Handles a Tier 2 `rex --autostart=false events --all --json` stream event immediately on the MainActor.
    func handleRexStreamEvent(_ event: RexTelemetry.StreamEvent) {
        switch event {
        case .childExited(_, let blockID, let exitCode):
            for card in store.cardsWithAgents where card.agent?.rex?.blockID == blockID {
                applyRexTerminalEvent(cardID: card.id, blockID: blockID, exitCode: exitCode)
            }
        case .blockClosed(_, let blockID):
            for card in store.cardsWithAgents where card.agent?.rex?.blockID == blockID {
                applyRexBlockClosed(cardID: card.id, blockID: blockID)
            }
        }
    }

    func sendInboxDigests() async {
        let t = now()
        if let last = lastDigestCheck, t.timeIntervalSince(last) < Self.digestCheckInterval { return }
        lastDigestCheck = t
        notifyUnsettledInbox(at: t)
        let read = latestRun
        let rexRuntime = runtimes.runtime(for: .rex) as? RexRuntime
        var dueT3: [(boardID: UUID, threadID: String, itemIDs: Set<String>, message: String)] = []
        var dueRex: [(boardID: UUID, mate: MateLink, itemIDs: Set<String>, message: String)] = []
        for board in store.boards where !board.isCompleted && board.minion != nil {
            guard let mateLink = board.mate else { continue }
            let items = board.openInbox.filter { $0.digestedAt == nil }
            guard !items.isEmpty else { continue }
            if let last = digestAttempts[board.id], t.timeIntervalSince(last) < InboxActions.digestSpacing { continue }

            if mateLink.effectiveRuntime == .rex {
                guard let rexRuntime, let run = rexRuntime.telemetry.latestRun(for: mateLink),
                      InboxActions.isLull(run, now: t) else { continue }
                digestAttempts[board.id] = t
                let message = InboxActions.digestMessage(items, boardID: board.id, cards: store.cards(in: board.id))
                dueRex.append((board.id, mateLink, Set(items.map(\.id)), message))
            } else {
                guard canMessageThreads(), t3Reachable != false else { continue }
                let mate = mateLink.threadID
                guard let run = await Task.detached(operation: { read(mate) }).value,
                      InboxActions.isLull(run, now: t) else { continue }
                digestAttempts[board.id] = t
                let message = InboxActions.digestMessage(items, boardID: board.id, cards: store.cards(in: board.id))
                dueT3.append((board.id, mate, Set(items.map(\.id)), message))
            }
        }
        if !dueT3.isEmpty {
            let send = sendToThread
            let sent = await withTaskGroup(of: (Int, Bool).self) { group in
                for (i, item) in dueT3.enumerated() {
                    group.addTask {
                        do {
                            try await send(item.threadID, item.message)
                            return (i, true)
                        } catch {
                            Self.log.error("Couldn't send the inbox digest to \(item.threadID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                            return (i, false)
                        }
                    }
                }
                var ok: Set<Int> = []
                for await (i, success) in group where success { ok.insert(i) }
                return ok
            }
            for i in sent.sorted() {
                store.markInboxDigested(dueT3[i].itemIDs, boardID: dueT3[i].boardID, at: now())
            }
        }
        if !dueRex.isEmpty, let rexRuntime {
            for item in dueRex {
                let nonce = PromptFraming.randomNonce()
                let framed = PromptFraming.instruction(nonce: nonce) + "\n" + PromptFraming.wrap(item.message, nonce: nonce)
                do {
                    try await rexRuntime.sendToCoordinator(item.mate, message: framed, automated: true)
                    store.markInboxDigested(item.itemIDs, boardID: item.boardID, at: now())
                } catch {
                    Self.log.error("Deferred/blocked Rex inbox digest for board \(item.boardID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    @ObservationIgnored private var lastActivationRefresh: Date?
    @ObservationIgnored private var activationRefreshing = false

    /// The app came back to the front: re-read the board's agent threads and re-fetch their live PRs now.
    /// At most every `ActivationRefresh.minInterval`, and not while one is still running.
    func refreshOnActivation(boardID: UUID?) async {
        guard let boardID, ActivationRefresh.shouldRun(now: now(), last: lastActivationRefresh, inFlight: activationRefreshing) else { return }
        lastActivationRefresh = now()
        activationRefreshing = true
        defer { activationRefreshing = false }
        let cards = store.cards(in: boardID)
        for chunk in ActivationRefresh.chunks(ActivationRefresh.agentTargets(cards)) {
            await withTaskGroup(of: Void.self) { group in
                for id in chunk { group.addTask { @MainActor [self] in await refresh(cardID: id) } }
            }
        }
        // Read the cards again: the refresh may have found new PRs.
        let urls = ActivationRefresh.prTargets(store.cards(in: boardID)) { [prs] in prs.details($0) }
        await prs.refresh(urls, force: true)
    }

    func refresh(cardID: UUID) async {
        // `-demo` cards have made-up threads: asking T3 about them would find them missing and drop the agents.
        guard !ClawbanApp.isDemo else { return }
        // Single-flight serialization per card (TLC invariant `SingleFlightMutex`).
        while let existing = inFlightRefresh[cardID] {
            await existing.task.value
        }
        guard let initialCard = store.card(cardID), let initialOld = initialCard.agent else { return }
        // Settled Rex cards never poll or regress (TLC invariant `NoRegressSettled`).
        if initialOld.effectiveRuntime == .rex && initialOld.isSettled { return }

        let gen = bumpRefreshGeneration(for: cardID)
        let token = UUID()
        let task = Task { @MainActor [self] in
            defer {
                if self.inFlightRefresh[cardID]?.token == token {
                    self.inFlightRefresh[cardID] = nil
                }
            }
            await self.performRefresh(cardID: cardID, expectedGeneration: gen)
        }
        inFlightRefresh[cardID] = (token, task)
        await task.value
    }

    private func performRefresh(cardID: UUID, expectedGeneration: UInt64) async {
        guard let card = store.card(cardID), let old = card.agent else { return }
        HangWatchdog.mark("AgentMonitor.refresh(card)")
        lastRefreshAt[cardID] = now()

        if old.effectiveRuntime == .rex {
            await performRexRefresh(card: card, old: old, expectedGeneration: expectedGeneration)
            return
        }

        let snap: T3ThreadSnapshot
        do {
            snap = try await showThread(old.threadID)
            t3Reachable = true
        } catch {
            t3Reachable = false
            lastError = error.localizedDescription
            return
        }
        guard refreshGeneration[cardID] == expectedGeneration else { return }
        // The thread was deleted in T3: drop the stale link instead of failing on it every poll.
        if snap.status == .missing {
            if store.card(cardID)?.agent?.threadID == old.threadID { store.setAgent(nil, for: cardID) }
            lastError = nil
            return
        }
        guard var agent = store.card(cardID)?.agent, agent.threadID == old.threadID else { return }
        agent.status = snap.status
        agent.pendingRequestCount = snap.pendingRequestCount
        let waitingRequests = waitingRequests
        let waiting = await Task.detached { waitingRequests(old.threadID) }.value
        guard refreshGeneration[cardID] == expectedGeneration else { return }
        agent.waitingRequest = (waiting?.count ?? 0) > 0 ? (waiting?.title ?? "Needs your input") : nil
        agent.waitingKind = agent.waitingRequest == nil ? nil : waiting?.kind
        // T3 only holds a thread for background work once its run has ended.
        if snap.status.isActive {
            agent.backgroundWork = nil
        } else {
            let backgroundWork = backgroundWork
            agent.backgroundWork = await Task.detached { backgroundWork(old.threadID) }.value
            guard refreshGeneration[cardID] == expectedGeneration else { return }
        }
        agent.link = snap.link ?? agent.link
        agent.branch = snap.branch ?? agent.branch
        agent.worktreePath = snap.worktreePath ?? agent.worktreePath
        agent.pullRequests = snap.pullRequests
        agent.lastMessage = snap.lastAssistantMessage ?? agent.lastMessage
        agent.updatedAt = snap.updatedAt
        if let settled = snap.settled { agent.settled = settled ? true : nil }
        if let title = snap.title {
            agent.threadTitle = title
            if agent.titlePrefixed == false {
                if agent.titleBaseline == nil { agent.titleBaseline = ThreadTitle.stripped(title) }
                // Marked already (e.g. renamed in T3 by hand with the mark): nothing left to do.
                if ThreadTitle.isPrefixed(title) { agent.titlePrefixed = true }
            }
        }
        if agent.isWorking || agent.needsInput { agent.turnDismissed = nil }
        let newFailure = await recordFailure(&agent, old: old, snap: snap)
        guard refreshGeneration[cardID] == expectedGeneration else { return }
        // A running thread's update time moves on every poll; that alone isn't worth rewriting the store (and
        // redrawing everything that reads it) every few seconds.
        if agent != old && !Self.onlyUpdateTimeDrifted(agent, old) { store.setAgent(agent, for: cardID) }
        if var c = store.card(cardID), c.titleFollowsThread == true,
           let title = Self.followedTitle(cardTitle: c.title, lastThreadTitle: old.threadTitle, threadTitle: snap.title) {
            c.title = title
            store.updateCard(c)
        }
        let newPRs = agent.pullRequests.filter { !old.pullRequests.contains($0) }.map(\.url)
        if !newPRs.isEmpty {
            let prs = prs
            Task { await prs.refresh(newPRs, force: true) }
            labeler.labelNew(cardID: cardID, urls: newPRs)
        }
        transitions(card: card, old: old, new: agent)
        notifyChanges(card: store.card(cardID) ?? card, agent: agent, newFailure: newFailure)
        await retitleIfDue(cardID: cardID)
    }

    private func pollRexTargets(_ targets: [Card]) async {
        guard let runtime = runtimes.runtime(for: .rex) else { return }
        for chunk in ActivationRefresh.chunks(targets) {
            var eligible: [(card: Card, old: CardAgent, gen: UInt64, token: UUID)] = []
            for card in chunk {
                if inFlightRefresh[card.id] != nil { continue }
                guard let current = store.card(card.id), let old = current.agent,
                      old.effectiveRuntime == .rex, !old.isSettled else { continue }
                lastRefreshAt[card.id] = now()
                let gen = bumpRefreshGeneration(for: card.id)
                let token = UUID()
                eligible.append((current, old, gen, token))
            }
            guard !eligible.isEmpty else { continue }
            // Register a shared batch task in `inFlightRefresh` for every eligible card so concurrent
            // `ActivationRefresh` / `refresh(cardID:)` calls serialize strictly (`SingleFlightMutex`).
            let batchTask = Task { @MainActor [self] in
                defer {
                    for item in eligible where self.inFlightRefresh[item.card.id]?.token == item.token {
                        self.inFlightRefresh[item.card.id] = nil
                    }
                }
                let fetched: [(card: Card, old: CardAgent, gen: UInt64, result: Result<AgentSnapshot, Error>)] =
                    await withTaskGroup(of: (Card, CardAgent, UInt64, Result<AgentSnapshot, Error>).self) { group in
                        for item in eligible {
                            group.addTask {
                                do {
                                    let snap = try await runtime.snapshot(for: item.old)
                                    return (item.card, item.old, item.gen, .success(snap))
                                } catch {
                                    return (item.card, item.old, item.gen, .failure(error))
                                }
                            }
                        }
                        var results: [(Card, CardAgent, UInt64, Result<AgentSnapshot, Error>)] = []
                        for await r in group { results.append(r) }
                        return results
                    }
                var postActions: [(card: Card, old: CardAgent, agent: CardAgent, newPRs: [String], newFailure: Bool)] = []
                store.batch {
                    for item in fetched {
                        switch item.result {
                        case .failure(let error):
                            rexReachable = false
                            lastError = error.localizedDescription
                        case .success(let snap):
                            if rexReachable == false { lastError = nil }
                            rexReachable = true
                            if let outcome = commitRexSnapshot(card: item.card, old: item.old, snap: snap,
                                                               expectedGeneration: item.gen) {
                                postActions.append(outcome)
                            }
                        }
                    }
                }
                for action in postActions {
                    if !action.newPRs.isEmpty {
                        let prs = prs
                        let urls = action.newPRs
                        Task { await prs.refresh(urls, force: true) }
                        labeler.labelNew(cardID: action.card.id, urls: urls)
                    }
                    transitions(card: action.card, old: action.old, new: action.agent)
                    notifyChanges(card: store.card(action.card.id) ?? action.card, agent: action.agent,
                                  newFailure: action.newFailure)
                }
            }
            for item in eligible {
                inFlightRefresh[item.card.id] = (item.token, batchTask)
            }
            await batchTask.value
        }
    }

    private func commitRexSnapshot(
        card: Card,
        old: CardAgent,
        snap: AgentSnapshot,
        expectedGeneration: UInt64
    ) -> (card: Card, old: CardAgent, agent: CardAgent, newPRs: [String], newFailure: Bool)? {
        guard refreshGeneration[card.id] == expectedGeneration else { return nil }
        guard var agent = store.card(card.id)?.agent, agent.threadID == old.threadID else { return nil }
        if agent.isSettled { return nil }

        let sameBlock = (snap.rex?.blockID == nil) || (snap.rex?.blockID == agent.rex?.blockID)
        let hasRecordedExit: Bool = {
            guard let blockID = agent.rex?.blockID,
                  let rexRT = runtimes.runtime(for: .rex) as? RexRuntime else { return false }
            return rexRT.telemetry.recordedExit(for: blockID) != nil
        }()
        // Allow live in-process multi-turn transitions (Turn 1 Stop -> Turn 2 running/waiting) ONLY when the CLI process
        // has NOT exited and the new hook snapshot is strictly newer than `lastFinishedAt`.
        let isLiveNextTurn: Bool = !hasRecordedExit
            && agent.status == .completed
            && (snap.status == .running || snap.status == .waiting)
            && snap.updatedAt.flatMap { snapAt in agent.lastFinishedAt.map { snapAt > $0 } } == true

        // Ignore a pre-send stale `.completed` hook snapshot while optimistically `.running` after `send(cardID:message:)`.
        let isStalePreSendCompleted: Bool = sameBlock && !hasRecordedExit
            && agent.status == .running && snap.status == .completed
            && snap.updatedAt.flatMap { snapAt in agent.updatedAt.map { snapAt <= $0 } } == true

        let keepSticky: Bool = sameBlock && !isLiveNextTurn && (
            (agent.status == .failed && snap.status != .failed)
                || (agent.status == .completed && snap.status != .completed && snap.status != .failed)
                || isStalePreSendCompleted
        )
        var newFailure = false

        if keepSticky {
            // TLC sticky terminal invariants: post-exit auto-close or stale pre-crash hook files (including prior-turn
            // `.completed` or `.idle` over `.failed`) never clobber sticky terminal states on the same block.
        } else if snap.status == .missing {
            // Manual pane close on a non-terminal Rex agent preserves `CardAgent` (branch, worktreePath, pullRequests, rex).
            agent.status = .missing
            agent.pendingRequestCount = 0
            agent.waitingRequest = nil
            agent.waitingKind = nil
            agent.backgroundWork = nil
        } else {
            agent.status = snap.status
            agent.pendingRequestCount = snap.pendingRequestCount
            agent.waitingRequest = snap.waitingRequest
            agent.waitingKind = snap.waitingKind
            agent.backgroundWork = snap.status.isActive ? nil : snap.backgroundWork
            if snap.status == .completed && old.status != .completed {
                agent.lastFinishedAt = snap.lastFinishedAt ?? now()
            }
            if snap.status == .failed {
                let rawFailure = snap.failure ?? agent.failure ?? "Rex agent failed."
                agent.failure = SecretRedactor.shared.redact(rawFailure)
                agent.failedAt = snap.failedAt ?? old.failedAt ?? snap.updatedAt ?? now()
                newFailure = old.status != .failed || (old.failure == nil && agent.failure != nil)
                    || agent.failedAt != old.failedAt
            } else {
                agent.failure = nil
                agent.failedAt = nil
            }
        }

        agent.link = snap.link ?? agent.link
        agent.branch = snap.branch ?? agent.branch
        agent.worktreePath = snap.worktreePath ?? agent.worktreePath
        // Optional `pullRequests`: nil means the status probe did not query GitHub, so preserve existing PRs.
        if let snapPRs = snap.pullRequests {
            agent.pullRequests = snapPRs
        }
        agent.lastMessage = snap.lastAssistantMessage.map { SecretRedactor.shared.redact($0) } ?? agent.lastMessage
        agent.updatedAt = snap.updatedAt ?? agent.updatedAt
        if let settled = snap.settled { agent.settled = settled ? true : nil }
        if let rex = snap.rex { agent.rex = rex }
        if agent.isWorking || agent.needsInput { agent.turnDismissed = nil }

        if agent != old && !Self.onlyUpdateTimeDrifted(agent, old) {
            store.setAgent(agent, for: card.id)
        }
        let newPRs = agent.pullRequests.filter { !old.pullRequests.contains($0) }.map(\.url)
        return (card, old, agent, newPRs, newFailure)
    }

    /// Batched per-repo GraphQL PR discovery for Rex cards (at most once per 30 s per repo; skipped when Rex is off).
    private func discoverRexPRsIfDue(for rexCards: [Card]) async {
        guard !ClawbanApp.isTesting, !ClawbanApp.isDemo, !rexCards.isEmpty,
              runtimes.runtime(for: .rex) != nil else { return }
        let t = now()
        var branchesByRepo: [String: [(cardID: UUID, branch: String)]] = [:]
        for card in rexCards {
            guard let agent = card.agent, !agent.isSettled,
                  let branch = agent.branch, !branch.isEmpty,
                  let board = store.board(card.boardID),
                  let repoPath = AppStore.effectiveRex(card, board)?.repoPath else { continue }
            branchesByRepo[repoPath, default: []].append((card.id, branch))
        }
        for (repoPath, items) in branchesByRepo {
            if let last = lastRexPRDiscovery[repoPath], t.timeIntervalSince(last) < Self.rexPRDiscoveryInterval {
                continue
            }
            lastRexPRDiscovery[repoPath] = t
            let branches = Array(Set(items.map(\.branch))).sorted()
            guard let slug = await GitHubPRDiscovery.originSlug(repoRoot: repoPath),
                  let discovered = await GitHubPRDiscovery.discover(
                repo: slug,
                branches: branches,
                cache: prs
            ), !discovered.isEmpty else { continue }
            applyDiscoveredRexPRs(discovered, items: items)
        }
    }

    /// Merges newly discovered GitHub PRs onto matching Rex cards, triggering PR refresh, labelling, and transitions.
    func applyDiscoveredRexPRs(_ discovered: [String: [PullRequestRef]], items: [(cardID: UUID, branch: String)]) {
        var newlyFound: [(card: Card, old: CardAgent, agent: CardAgent, urls: [String])] = []
        store.batch {
            for item in items {
                guard let found = discovered[item.branch], !found.isEmpty,
                      let card = store.card(item.cardID), let old = card.agent,
                      old.effectiveRuntime == .rex else { continue }
                let existing = Set(old.pullRequests.map(\.url))
                let added = found.filter { !existing.contains($0.url) }
                guard !added.isEmpty else { continue }
                var updated = old
                updated.pullRequests.append(contentsOf: added)
                store.setAgent(updated, for: item.cardID)
                newlyFound.append((card, old, updated, added.map(\.url)))
            }
        }
        for item in newlyFound {
            let prs = prs
            Task { await prs.refresh(item.urls, force: true) }
            labeler.labelNew(cardID: item.card.id, urls: item.urls)
            transitions(card: item.card, old: item.old, new: item.agent)
            notifyChanges(card: store.card(item.card.id) ?? item.card, agent: item.agent)
        }
    }

    private func performRexRefresh(card: Card, old: CardAgent, expectedGeneration: UInt64) async {
        guard let runtime = runtimes.runtime(for: .rex) else { return }
        let snap: AgentSnapshot
        do {
            snap = try await runtime.snapshot(for: old)
            if rexReachable == false { lastError = nil }
            rexReachable = true
        } catch {
            rexReachable = false
            lastError = error.localizedDescription
            return
        }
        guard let outcome = commitRexSnapshot(card: card, old: old, snap: snap,
                                              expectedGeneration: expectedGeneration) else { return }
        if !outcome.newPRs.isEmpty {
            let prs = prs
            Task { await prs.refresh(outcome.newPRs, force: true) }
            labeler.labelNew(cardID: card.id, urls: outcome.newPRs)
        }
        transitions(card: outcome.card, old: outcome.old, new: outcome.agent)
        notifyChanges(card: store.card(card.id) ?? outcome.card, agent: outcome.agent,
                      newFailure: outcome.newFailure)
    }

    /// How far a thread's update time may move with nothing else changing before it's stored.
    nonisolated static let updateTimeSlack: TimeInterval = 60

    /// `new` differs from `old` only by a slightly later update time.
    nonisolated static func onlyUpdateTimeDrifted(_ new: CardAgent, _ old: CardAgent) -> Bool {
        guard let n = new.updatedAt, let o = old.updatedAt, abs(n.timeIntervalSince(o)) < updateTimeSlack else { return false }
        var same = new
        same.updatedAt = old.updatedAt
        return same == old
    }

    /// Keep the agent's failure (T3's error and when) while its status is failed; clear it otherwise. Returns
    /// whether this is a new failure to tell: none recorded before, or a later one (`failedAt` changed). A stored
    /// failed status without a failure (from before Clawban recorded them) is recorded silently.
    private func recordFailure(_ agent: inout CardAgent, old: CardAgent, snap: T3ThreadSnapshot) async -> Bool {
        guard agent.status == .failed else {
            agent.failure = nil
            agent.failedAt = nil
            return false
        }
        let failureDetail = failureDetail
        let threadID = old.threadID
        let detail = await Task.detached { failureDetail(threadID) }.value
        agent.failure = T3Failures.describe(detail)
        agent.failedAt = detail?.failedAt ?? old.failedAt ?? snap.updatedAt ?? now()
        if old.status == .failed && old.failure == nil { return false }
        return old.failure == nil || agent.failedAt != old.failedAt
    }

    // MARK: Thread titles

    /// How long a New T3 Session waits for T3's generated title before marking whatever title it has.
    nonisolated static let generatedTitleTimeout: TimeInterval = 240

    /// The marked title to rename a pending thread to, or nil to keep waiting: T3's generated title once it
    /// differs from the first-line one, else the current title after the timeout or once the run has ended.
    nonisolated static func pendingTitle(threadTitle: String?, baseline: String?, startedAt: Date, now: Date,
                                         active: Bool, board: String) -> String? {
        guard let raw = threadTitle else { return nil }
        let current = ThreadTitle.stripped(raw)
        guard !current.isEmpty else { return nil }
        let generated = baseline != nil && current != baseline
        let elapsed = now.timeIntervalSince(startedAt)
        let giveUp = elapsed >= generatedTitleTimeout || (!active && elapsed >= 20)
        guard generated || giveUp else { return nil }
        return ThreadTitle.prefixed(current, board: board)
    }

    /// Rename a New T3 Session's thread to `[🦞 board] <title>` once, when its title is ready.
    func retitleIfDue(cardID: UUID) async {
        guard let card = store.card(cardID), let agent = card.agent, agent.titlePrefixed == false,
              let board = store.board(card.boardID),
              let title = Self.pendingTitle(threadTitle: agent.threadTitle, baseline: agent.titleBaseline,
                                            startedAt: agent.startedAt, now: now(), active: agent.status.isActive,
                                            board: board.name) else { return }
        if let last = lastRetitleAttempt[cardID], now().timeIntervalSince(last) < 60 { return }
        guard canRetitle() else {
            // Disconnected from T3 since the start: nothing can rename it, so stop trying.
            var done = agent
            done.titlePrefixed = true
            store.setAgent(done, for: cardID)
            return
        }
        lastRetitleAttempt[cardID] = now()
        do {
            try await retitleThread(agent.threadID, .set(title))
            guard var latest = store.card(cardID)?.agent, latest.threadID == agent.threadID else { return }
            latest.titlePrefixed = true
            latest.threadTitle = title
            store.setAgent(latest, for: cardID)
            lastRetitleAttempt[cardID] = nil
        } catch {
            Self.log.error("Couldn't rename thread \(agent.threadID, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Notifications

    /// Tell the user (macOS notifications) and the board's mate about this card's new transitions. Every refresh
    /// feeds the state, so the first one after launch is only the baseline: nothing that happened before is told.
    /// Hands-off cards keep the mate out, but the user is still notified.
    /// A new failure (`newFailure`, see `recordFailure`) is told once, with T3's error and a suggested fix.
    private func notifyChanges(card: Card, agent: CardAgent, newFailure: Bool = false) {
        var events = mateState.observe(cardID: card.id, agent: agent)
        if newFailure {
            let message = agent.failure ?? T3Failures.genericMessage
            events.append(.failed(message: message, fix: T3Failures.suggestedFix(message, branch: agent.branch)))
        }
        for n in MateNotifications.userNotifications(for: events, agent: agent) {
            let body = MateNotifications.cardLabel(card) + (n.detail.map { " — \($0)" } ?? "")
            if agent.effectiveRuntime == .rex, n.id == "input", let rex = agent.rex {
                postRexNotification(n.title, body, "\(n.id)-\(card.id)", card.id, rex.sessionID, rex.blockID)
            } else {
                notify(title: n.title, body: body, id: "\(n.id)-\(card.id)", cardID: card.id,
                       t3Link: n.id == "done" && agent.finishedAwaitingUser ? agent.link : nil)
            }
        }
        guard !events.isEmpty,
              let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent) else { return }
        var lines: [String] = []
        for event in events {
            if case .answered = event {
                answeredAt[agent.threadID] = now()
                if agent.effectiveRuntime == .t3 {
                    // The reply is read from the thread, so it reaches the mate a moment later.
                    let read = lastUserReply, threadID = agent.threadID
                    Task { [weak self] in
                        let reply = await read(threadID)
                        self?.queueForMate(mate, MateNotifications.line(for: card, .answered(reply)))
                    }
                } else {
                    lines.append(MateNotifications.line(for: card, .answered(nil)))
                }
            } else if case .prMerged(let pr) = event, isWatched(pr.url, by: mate) {
                continue
            } else if case .needsInput = event, let talker = store.board(card.boardID)?.mate?.threadID, talker != mate {
                // The agent's question goes to the thread that talks with the user (the mate, not the minion): it
                // asks the user and passes their answer on.
                mateOutbox[talker, default: []].append(MateNotifications.line(for: card, event))
            } else {
                lines.append(MateNotifications.line(for: card, event))
            }
        }
        if !lines.isEmpty { mateOutbox[mate, default: []] += lines }
        scheduleMateFlush()
    }

    /// GitHub's view of a PR changed: sync authoritative PR state back onto Rex `CardAgent.pullRequests`,
    /// tell the user when it turns green and ready for review, and the mate when it does or when its checks start failing.
    /// Hands-off cards keep the mate out, but the user is still told.
    func prDetailsChanged(old: PRDetails?, new: PRDetails) {
        HangWatchdog.mark("AgentMonitor.prDetailsChanged")
        prChangedAt[new.url] = now()
        if !PRTransition.isReady(new) { readySince[new.url] = nil }
        reportPRChanges(old: old, new: new)
        syncRexPRState(from: new)
        guard let transition = PRTransition.between(old: old, new: new, baseline: startupPRs.contains(new.url)),
              let card = store.cardWithPR(new.url),
              let agent = card.agent else { return }
        let ref = agent.pullRequests.first { $0.url == new.url } ?? PullRequestRef(number: new.number, url: new.url)
        let event: MateEvent
        switch transition {
        case .ready:
            if readySince[new.url] == nil { readySince[new.url] = now() }
            return
        case .checksFailing:
            event = .prChecksFailing(ref, title: new.title)
        }
        guard let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent),
              !isWatched(new.url, by: mate) else { return }
        queueForMate(mate, MateNotifications.line(for: card, event))
    }

    /// Syncs authoritative GitHub `PRDetails.state` (`open`/`merged`/`closed`) onto Rex `CardAgent.pullRequests`
    /// so `allPRsDone` and auto-move to Done fire immediately on PR merge (REQ-9). T3 cards are untouched (D1).
    private func syncRexPRState(from details: PRDetails) {
        let normalized = details.state.lowercased()
        guard normalized == "open" || normalized == "merged" || normalized == "closed" else { return }
        for card in store.cardsWithAgents {
            guard var agent = card.agent, agent.effectiveRuntime == .rex else { continue }
            var changed = false
            for idx in agent.pullRequests.indices where agent.pullRequests[idx].url == details.url {
                if agent.pullRequests[idx].state?.lowercased() != normalized {
                    agent.pullRequests[idx].state = normalized
                    changed = true
                }
            }
            guard changed else { continue }
            let old = card.agent!
            store.setAgent(agent, for: card.id)
            transitions(card: card, old: old, new: agent)
            notifyChanges(card: store.card(card.id) ?? card, agent: agent)
        }
    }

    /// Whether `thread` watches this PR itself (`clawban_watch_pr`): then it hears about it from the watch, not twice.
    func isWatched(_ url: String, by thread: String) -> Bool {
        store.boards.contains { $0.prWatches.contains { $0.url == url && $0.threadID == thread } }
    }

    /// Review, queue, merge and close changes GitHub reports go to the board's minion (or mate) when the card's
    /// agent isn't watching the PR; a watching agent sees them itself and its finish is told as usual. A merge is
    /// told whether or not it watches, once, whichever of GitHub and T3 reports it first.
    private func reportPRChanges(old: PRDetails?, new: PRDetails) {
        let set = PRChange.between(old: old, new: new)
        guard set.merged || !set.changes.isEmpty,
              let card = store.cardWithPR(new.url),
              let agent = card.agent,
              let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent),
              !isWatched(new.url, by: mate) else { return }
        let ref = agent.pullRequests.first { $0.url == new.url } ?? PullRequestRef(number: new.number, url: new.url)
        if set.merged {
            if mateState.claimMerged(cardID: card.id, threadID: agent.threadID, number: ref.number) {
                queueForMate(mate, MateNotifications.line(for: card, .prMerged(ref)))
            }
            return
        }
        guard !PRChange.isWatched(ref.number, by: agent) else { return }
        for change in set.changes {
            queueForMate(mate, MateNotifications.line(for: card, .prChanged(ref, title: new.title, change)))
        }
    }

    /// Messages the user typed to a card's agent themselves (in T3, not through the mate or minion) go to the board's
    /// minion (or mate), so it isn't working blind around them. Answers to an agent's question are told as `.answered`.
    func reportUserMessages() async {
        var targets: [String: (card: Card, mate: String)] = [:]
        for card in store.cardsWithAgents {
            guard let agent = card.agent, agent.effectiveRuntime == .t3,
                  let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent) else { continue }
            targets[agent.threadID] = (card, mate)
        }
        guard !targets.isEmpty else { return }
        let read = userMessages, ids = Array(targets.keys)
        let latest = await Task.detached { read(ids) }.value
        let fresh = T3UserMessages.newMessages(latest: latest, seen: &seenUserMessage)
        let at = now()
        for (thread, message) in fresh.sorted(by: { $0.key < $1.key }) {
            guard let target = targets[thread] else { continue }
            if let answered = answeredAt[thread], at.timeIntervalSince(answered) < 120 { continue }
            queueForMate(target.mate, MateNotifications.line(for: target.card, .userMessaged(message.text, via: "T3")))
        }
    }

    private func announceReady(card: Card, ref: PullRequestRef, details: PRDetails) -> MateEvent {
        let n = MateNotifications.readyNotification(card: card, pr: ref, title: details.title)
        notify(title: n.title, body: n.body, id: "ready-\(card.id)", cardID: card.id)
        return .prReady(ref, title: details.title)
    }

    /// Announce the PRs that have stayed ready long enough, once their agent has stopped working. Run every poll.
    func announceSettledReady() {
        guard !readySince.isEmpty else { return }
        let at = now()
        for (url, since) in readySince where at.timeIntervalSince(since) >= readySettle {
            guard let card = store.cardWithPR(url),
                  let agent = card.agent else { readySince[url] = nil; continue }
            guard !agent.isWorking else { continue }
            readySince[url] = nil
            guard let d = prs.details(url), PRTransition.isReady(d) else { continue }
            let ref = agent.pullRequests.first { $0.url == url } ?? PullRequestRef(number: d.number, url: url)
            let event = announceReady(card: card, ref: ref, details: d)
            if let mate = MateNotifications.mateThread(for: card, board: store.board(card.boardID), agent: agent),
               !isWatched(url, by: mate) {
                queueForMate(mate, MateNotifications.line(for: card, event))
            }
        }
    }

    /// Tell each watcher what changed on the PRs it watches (`clawban_watch_pr`), once the change has settled and,
    /// for the board's mate, its chat is quiet (`PRWatches.isDue`). One message per thread. Watches end when their PR
    /// merges or closes (once told), expire after `PRWatches.expiry`, and drop when their thread is no longer the
    /// board's mate or minion. A state that isn't news (a review going back to pending) is recorded silently.
    func deliverWatchedPRs() async {
        let t = now()
        var due: [String: [(boardID: UUID, watch: PRWatch, snapshot: PRWatchSnapshot, line: String)]] = [:]
        var lullCache: [String: Bool] = [:]
        let read = latestRun
        for board in store.boards where !board.prWatches.isEmpty {
            let stale = board.prWatches.filter {
                board.isCompleted || !board.isCoordinator($0.threadID) || t.timeIntervalSince($0.since) > PRWatches.expiry
            }
            if !stale.isEmpty {
                store.updatePRWatches(boardID: board.id) { list in list.removeAll { w in stale.contains { $0.url == w.url && $0.threadID == w.threadID } } }
            }
            for watch in board.prWatches where !stale.contains(watch) {
                let key = watch.threadID + "|" + watch.url
                guard !watchSending.contains(key), let d = prs.details(watch.url) else { continue }
                if let f = watchFailedAt[key], t.timeIntervalSince(f) < PRWatches.retry { continue }
                let snap = PRWatchSnapshot(d)
                guard snap != watch.lastReported else { continue }
                let changes = PRWatches.changes(from: watch.lastReported, to: snap)
                guard !changes.isEmpty else {
                    store.updatePRWatches(boardID: board.id) { list in
                        if let i = list.firstIndex(where: { $0.url == watch.url && $0.threadID == watch.threadID }) { list[i].lastReported = snap }
                    }
                    continue
                }
                let toMate = board.mate?.threadID == watch.threadID
                let isRexWatcher = rexCoordinator(for: watch.threadID) != nil
                var lull = true
                if toMate && !isRexWatcher {
                    if let cached = lullCache[watch.threadID] { lull = cached } else {
                        let thread = watch.threadID
                        let run = await Task.detached { read(thread) }.value
                        lull = run.map { InboxActions.isLull($0, now: t) } ?? true
                        lullCache[watch.threadID] = lull
                    }
                }
                guard PRWatches.isDue(final: snap.isFinal, changedAt: prChangedAt[watch.url], now: t, toMate: toMate, lull: lull) else { continue }
                due[watch.threadID, default: []].append((board.id, watch, snap,
                                                         PRWatches.line(watch, title: d.title, changes: changes, now: snap)))
            }
        }
        guard !due.isEmpty else { return }
        let send = sendToThread
        let rexRuntime = runtimes.runtime(for: .rex) as? RexRuntime
        for (thread, items) in due.sorted(by: { $0.key < $1.key }) {
            let keys = items.map { thread + "|" + $0.watch.url }
            watchSending.formUnion(keys)
            let toMate = store.boards.contains { $0.mate?.threadID == thread }
            let message = PRWatches.message(lines: items.map(\.line), toMate: toMate, anyFinal: items.contains { $0.snapshot.isFinal })
            let ok: Bool
            if let rexLink = rexCoordinator(for: thread) {
                if let rexRuntime {
                    let nonce = PromptFraming.randomNonce()
                    let framed = PromptFraming.instruction(nonce: nonce) + "\n" + PromptFraming.wrap(message, nonce: nonce)
                    do {
                        try await rexRuntime.sendToCoordinator(rexLink, message: framed, automated: true)
                        ok = true
                    } catch {
                        Self.log.error("Deferred/blocked Rex watched-PR update for \(thread, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        ok = false
                    }
                } else {
                    ok = false
                }
            } else {
                guard canMessageThreads() else {
                    watchSending.subtract(keys)
                    continue
                }
                do {
                    try await send(thread, message)
                    ok = true
                } catch {
                    Self.log.error("Couldn't tell \(thread, privacy: .public) about watched PRs: \(error.localizedDescription, privacy: .public)")
                    ok = false
                }
            }
            watchSending.subtract(keys)
            for (item, key) in zip(items, keys) {
                guard ok else { watchFailedAt[key] = now(); continue }
                watchFailedAt[key] = nil
                store.updatePRWatches(boardID: item.boardID) { list in
                    guard let i = list.firstIndex(where: { $0.url == item.watch.url && $0.threadID == thread }) else { return }
                    if item.snapshot.isFinal { list.remove(at: i) } else { list[i].lastReported = item.snapshot }
                }
            }
        }
    }

    /// Missions in Build: tell the board's mate once when a stage's PR is up (a checkpoint), once when a stage has merged and
    /// the next can start, and once when every stage has merged (the mission moves to Checks). Reads the cards' own agent and column
    /// state, so it needs no GitHub calls of its own. A send that fails is tried again on the next poll. First, a stage's proof is
    /// taken from its PR description's Proof section when the poll has read one (`AppStore.captureStageProofs`).
    func deliverMissionBuildNotes() async {
        for snapshot in store.boards where !snapshot.isCompleted && snapshot.allMissions.contains(where: { $0.phase == .build }) {
            store.captureStageProofs(boardID: snapshot.id, details: { [prs] in prs.details($0) }, now: now())
            let board = store.board(snapshot.id) ?? snapshot
            guard let mate = board.mate?.threadID else { continue }
            for note in Missions.buildNotes(board: board, cards: store.cards(in: board.id)) {
                let key = "\(note.missionID)|\(note.kind)"
                guard missionNotesSending.insert(key).inserted else { continue }
                defer { missionNotesSending.remove(key) }
                do { try await sendToThread(mate, note.message) } catch {
                    Self.log.error("Couldn't tell the mate about a mission stage: \(error.localizedDescription, privacy: .public)")
                    continue
                }
                store.updateMissions(boardID: board.id) { list in
                    guard let i = list.firstIndex(where: { $0.id == note.missionID }) else { return }
                    switch note.kind {
                    case .checkpoint(let stageID):
                        if let k = list[i].stages.firstIndex(where: { $0.id == stageID }) { list[i].stages[k].checkpointAt = now() }
                    case .merged(let stageID):
                        if let k = list[i].stages.firstIndex(where: { $0.id == stageID }) {
                            list[i].stages[k].mergedNoteAt = now()
                            list[i].stages[k].checkpointAt = list[i].stages[k].checkpointAt ?? now()
                        }
                    case .allMerged:
                        list[i].phase = .checks
                        list[i].checks = MissionCheckKind.allCases.map { MissionCheck(kind: $0) }
                        list[i].checkRequestedAt = nil
                    }
                    list[i].updatedAt = now()
                }
            }
        }
        await deliverMissionChecks()
    }

    /// Missions in Checks whose request hasn't gone out: ask the board's minion (else the mate) once to run both closing checks,
    /// and mark them running. A send that fails is tried again on the next poll, so the request is never sent twice.
    func deliverMissionChecks() async {
        for board in store.boards where !board.isCompleted && board.allMissions.contains(where: { $0.phase == .checks && $0.checkRequestedAt == nil }) {
            let toMinion = board.minion != nil
            guard let thread = board.minion?.threadID ?? board.mate?.threadID else { continue }
            for m in board.allMissions where m.phase == .checks && m.checkRequestedAt == nil {
                let key = "\(m.id)|checks"
                guard missionNotesSending.insert(key).inserted else { continue }
                defer { missionNotesSending.remove(key) }
                let text = Missions.checkRequest(m, cards: store.cards(in: board.id), toMinion: toMinion)
                do { try await sendToThread(thread, text) } catch {
                    Self.log.error("Couldn't ask for the closing checks: \(error.localizedDescription, privacy: .public)")
                    continue
                }
                store.updateMissions(boardID: board.id) { list in
                    guard let i = list.firstIndex(where: { $0.id == m.id }), list[i].phase == .checks else { return }
                    list[i].ensureChecks()
                    // Only checks still waiting: a result recorded while the send was in flight stays.
                    for k in list[i].checks.indices where list[i].checks[k].state == .pending {
                        list[i].checks[k] = MissionCheck(kind: list[i].checks[k].kind, state: .running, by: toMinion ? "minion" : "mate")
                    }
                    list[i].checkRequestedAt = now()
                    list[i].updatedAt = now()
                }
            }
        }
    }

    private func queueForMate(_ mate: String, _ line: String) {
        mateOutbox[mate, default: []].append(line)
        scheduleMateFlush()
    }

    private func scheduleMateFlush() {
        guard mateFlush == nil, !mateOutbox.isEmpty else { return }
        let delay = mateBatchDelay
        mateFlush = Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.flushMateOutbox()
        }
    }

    /// Resolves a board's Rex coordinator (`MateLink`) for a given `threadID`, if any.
    private func rexCoordinator(for threadID: String) -> MateLink? {
        for board in store.boards {
            if let m = board.mate, m.threadID == threadID, m.effectiveRuntime == .rex { return m }
            if let m = board.minion, m.threadID == threadID, m.effectiveRuntime == .rex { return m }
        }
        return nil
    }

    /// Send what's queued, one message per mate thread. Sends run on their own so polling never waits on them.
    /// Rex coordinator sends route through `RexRuntime.sendToCoordinator(..., automated: true)` which fails closed
    /// unless a present, fresh Tier 1 hook confirms `state != .waiting` (and `.completed` on `agy`).
    func flushMateOutbox() {
        mateFlush = nil
        let outbox = mateOutbox
        mateOutbox = [:]
        let send = sendToThread
        let rexRuntime = runtimes.runtime(for: .rex) as? RexRuntime
        for (thread, lines) in outbox where !lines.isEmpty {
            let message = MateNotifications.message(lines: lines)
            if let rexLink = rexCoordinator(for: thread) {
                guard let rexRuntime else { continue }
                let nonce = PromptFraming.randomNonce()
                let framed = PromptFraming.instruction(nonce: nonce) + "\n" + PromptFraming.wrap(message, nonce: nonce)
                Task.detached {
                    do {
                        try await rexRuntime.sendToCoordinator(rexLink, message: framed, automated: true)
                    } catch {
                        Self.log.error("Deferred/blocked Rex mate update for \(thread, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            } else {
                Task.detached {
                    do {
                        try await send(thread, message)
                    } catch {
                        Self.log.error("Couldn't notify mate thread \(thread, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
    }

    /// Auto-move as the agent progresses. (Notifications are `notifyChanges`.)
    private func transitions(card: Card, old: CardAgent, new: CardAgent) {
        guard store.effectiveAutoMoveCards(for: card) else { return }
        if new.status.isActive, !old.status.isActive { advance(card.id, to: .inProgress, why: "its agent started running") }
        if old.isSettled, !new.isSettled, !unsettlingCardIDs.contains(card.id) {
            reopen(card.id, why: "its thread was unsettled in T3")
        }
        // Its work had merged, and the thread has since opened another PR: out of Done, back to review.
        if old.allPRsDone, new.hasOpenPR { returnToReview(card.id) }
        // The agent isn't done yet (running, or e.g. watching its PR's checks): the card stays where it is,
        // and moves on once the work ends.
        if new.isWorking { return }
        let released = old.isWorking
        if new.allPRsDone && (!old.allPRsDone || released) {
            advance(card.id, to: .done, why: "all its PRs merged or closed")
        } else if new.hasOpenPR && (!old.hasOpenPR || released) {
            advance(card.id, to: .review, why: "its agent opened a PR")
        } else if released, new.pullRequests.isEmpty, !new.needsInput,
                  new.status == .completed || new.status == .idle,
                  store.effectiveMovesToReviewOnFinish(for: card) {
            advance(card.id, to: .review, why: "its agent finished")
        }
    }

    private static let roleRank: [ColumnRole: Int] = [
        .triage: 0, .backlog: 1, .todo: 2, .inProgress: 3, .review: 4, .done: 5, .canceled: 6,
    ]

    /// Move a card forward only: never pull a card back out of a column the user put it in. Never moves a card
    /// whose auto-move the user turned off.
    private func advance(_ cardID: UUID, to role: ColumnRole, why: String) {
        guard let card = store.card(cardID), card.movesWithAgent, let board = store.board(card.boardID),
              let current = board.columns.first(where: { $0.id == card.columnID }),
              (Self.roleRank[current.role] ?? 0) < (Self.roleRank[role] ?? 0) else { return }
        // Boards without a review column go straight on to the next one that exists.
        if board.column(for: role) == nil, role == .review { return }
        store.moveCard(cardID, toRole: role, by: "auto-move: \(why)")
    }

    /// Move a card in Done back to Review (In Progress on boards without one) when a new PR opens after its work
    /// merged. Honors the card's auto-move, and leaves it on: the card goes back to Done when that PR merges.
    private func returnToReview(_ cardID: UUID) {
        guard let card = store.card(cardID), card.movesWithAgent, let board = store.board(card.boardID),
              board.columns.first(where: { $0.id == card.columnID })?.role == .done else { return }
        let role: ColumnRole = board.column(for: .review) == nil ? .inProgress : .review
        store.moveCard(cardID, toRole: role, by: "auto-move: its agent opened another PR after its work merged")
    }

    /// Move a card back to In Progress from any other column (the only backward auto-move). An unsettle is the
    /// user's own signal, so it reopens the card even when the card's auto-move is off (the board's switch still gates it).
    private func reopen(_ cardID: UUID, why: String) {
        guard let card = store.card(cardID), let board = store.board(card.boardID),
              board.columns.first(where: { $0.id == card.columnID })?.role != .inProgress else { return }
        store.moveCard(cardID, toRole: .inProgress, by: "auto-move: \(why)")
        // Reopened work goes back to Done only by hand, like a card the user dragged out of Done.
        store.stopAutoMoveAfterReopen(cardID: cardID)
    }

    /// `t3Link`: clicking goes straight to the T3 session instead of the card (for "Your turn").
    private func notify(title: String, body: String, id: String, cardID: UUID, t3Link: String? = nil) {
        postNotification(title, body, id, cardID, t3Link)
    }

    /// Posts a macOS notification. With a card, clicking it opens the card; without one (Settings' test
    /// notification) it just brings the app forward.
    static func deliverNotification(title: String, body: String, id: String, cardID: UUID?) {
        deliverNotification(title: title, body: body, id: id, link: cardID.map { .card($0) }, urgent: false)
    }

    /// Builds the `UNMutableNotificationContent` (pure helper for unit tests verifying `userInfo`).
    static func notificationContent(
        title: String,
        body: String,
        link: DeepLink?,
        urgent: Bool,
        t3Link: String? = nil,
        rexSession: String? = nil,
        rexBlock: String? = nil
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        if let link { content.userInfo = ["url": link.string] }
        if let t3Link { content.userInfo["t3url"] = t3Link }
        if let rexSession, let rexBlock {
            content.userInfo["rexSession"] = rexSession
            content.userInfo["rexBlock"] = rexBlock
        }
        content.title = title
        content.body = body
        content.sound = .default
        if urgent { content.interruptionLevel = .timeSensitive }
        return content
    }

    /// Posts a macOS notification that opens `link` when clicked. `urgent` ones (the mate needs the user) are
    /// time-sensitive, so they break through Focus. If macOS won't show the alert (permission off, or alert style
    /// "None"), the Dock icon bounces and a sound plays so it isn't lost silently.
    static func deliverNotification(title: String, body: String, id: String, link: DeepLink?, urgent: Bool,
                                    t3Link: String? = nil, rexSession: String? = nil, rexBlock: String? = nil) {
        let content = notificationContent(title: title, body: body, link: link, urgent: urgent,
                                          t3Link: t3Link, rexSession: rexSession, rexBlock: rexBlock)
        let center = UNUserNotificationCenter.current()
        center.add(UNNotificationRequest(identifier: id + "-\(Date.now.timeIntervalSince1970)",
                                         content: content, trigger: nil)) { error in
            if let error { AgentMonitor.log.error("Couldn't post notification: \(error.localizedDescription, privacy: .public)") }
        }
        Task {
            let settings = await center.notificationSettings()
            let shown = (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
                && settings.alertSetting != .disabled && settings.alertStyle != .none
            guard !shown else { return }
            AgentMonitor.log.notice("macOS won't show alerts for Clawban; bouncing the Dock icon instead")
            await MainActor.run {
                NSSound.beep()
                NSApp.requestUserAttention(urgent ? .criticalRequest : .informationalRequest)
            }
        }
    }
}
