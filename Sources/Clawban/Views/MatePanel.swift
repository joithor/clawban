import SwiftUI
import UniformTypeIdentifiers

/// Live state of one mate thread, shared by the chat panel and the status chip.
///
/// The transcript comes from T3's turn items (see `MateTranscript`), read incrementally; the thread's link
/// and PRs come from `t3 thread show`.
@MainActor
@Observable
final class MateChat {
    private static var cache: [String: MateChat] = [:]

    static func forThread(_ id: String) -> MateChat {
        forAgent(id, runtime: .t3)
    }

    static func forAgent(
        _ id: String,
        runtime: AgentRuntimeKind,
        rex: RexAgentRef? = nil,
        workspaceRoot: String? = nil,
        rexRuntime: RexRuntime? = nil,
        transcriptSource: (any MateTranscriptSource)? = nil,
        rexSender: (@Sendable (String) async throws -> Void)? = nil
    ) -> MateChat {
        let key = "\(runtime.rawValue):\(id)"
        if let existing = cache[key] {
            if runtime == .rex {
                existing.updateRexContext(rex: rex, workspaceRoot: workspaceRoot, rexRuntime: rexRuntime)
            }
            return existing
        }
        let chat = MateChat(
            threadID: id,
            runtime: runtime,
            rex: rex,
            workspaceRoot: workspaceRoot,
            rexRuntime: rexRuntime,
            transcriptSource: transcriptSource,
            rexSender: rexSender
        )
        cache[key] = chat
        return chat
    }

    struct PendingSend: Equatable, Identifiable {
        var id = UUID()
        var text: String
        var images: [ComposerImage]
        /// Highest ordinal before sending; the send is shown until a newer user message appears.
        var afterOrdinal: Int
        /// True once T3 accepted it. A busy thread keeps it as its next turn, so it stays listed as queued until the
        /// agent records it as a user message (T3 never interrupts the running turn).
        var delivered = false
    }

    let threadID: String
    let runtime: AgentRuntimeKind
    @ObservationIgnored private var rexRef: RexAgentRef?
    @ObservationIgnored private var rexWorkspaceRoot: String?
    @ObservationIgnored private var rexRuntime: RexRuntime?
    @ObservationIgnored private var rexTranscriptSource: (any MateTranscriptSource)?
    @ObservationIgnored private var rexSender: (@Sendable (String) async throws -> Void)?
    private struct ConfirmedRexSend {
        var item: TranscriptItem
        var afterOrdinal: Int
        var captureTextAtSend: String?
    }
    @ObservationIgnored private var confirmedRexSends: [ConfirmedRexSend] = []
    @ObservationIgnored private var lastRexSourceItems: [TranscriptItem] = []
    private(set) var snapshot: T3ThreadSnapshot?
    private(set) var rexStatus: AgentStatus?
    private(set) var items: [TranscriptItem] = []
    private(set) var runState: MateRunState = .idle
    private(set) var error: String?
    private(set) var loaded = false
    /// Messages being sent or waiting for the agent's next turn, shown as optimistic bubbles in send order.
    private(set) var queue: [PendingSend] = []
    /// Half-typed composer draft, kept on the cached thread model so switching tabs doesn't need hidden chat views alive.
    var draft = ""
    var draftImages: [ComposerImage] = []
    /// The request set aside with "Write a message instead"; a new request shows its form again.
    var setAsideRequestID: String?
    @ObservationIgnored private var sendChain: Task<Void, Never>?
    var isSending: Bool { queue.contains { !$0.delivered } }
    /// Set when T3's state database can't be read; the transcript then falls back to `t3 thread show` text.
    private(set) var usingCLIFallback = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var polling = false
    @ObservationIgnored private lazy var reader = T3TurnItemReader(threadID: threadID)

    init(
        threadID: String,
        items: [TranscriptItem] = [],
        runtime: AgentRuntimeKind = .t3,
        rex: RexAgentRef? = nil,
        workspaceRoot: String? = nil,
        rexRuntime: RexRuntime? = nil,
        transcriptSource: (any MateTranscriptSource)? = nil,
        rexSender: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.threadID = threadID
        self.items = items
        self.runtime = runtime
        self.rexRef = rex
        self.rexWorkspaceRoot = workspaceRoot
        self.rexRuntime = rexRuntime
        self.rexTranscriptSource = transcriptSource
        self.rexSender = rexSender
        if runtime == .rex, self.rexTranscriptSource == nil {
            self.rexTranscriptSource = Self.makeRexTranscriptSource(rex: rex, workspaceRoot: workspaceRoot, rexRuntime: rexRuntime)
        }
    }

    /// Shows `items` without reading T3 (tests).
    func load(_ items: [TranscriptItem]) {
        self.items = items
        loaded = true
    }

    private func updateRexContext(rex: RexAgentRef?, workspaceRoot: String?, rexRuntime: RexRuntime?) {
        var changed = false
        if let rex, rex != self.rexRef { self.rexRef = rex; changed = true }
        if let workspaceRoot, workspaceRoot != self.rexWorkspaceRoot { self.rexWorkspaceRoot = workspaceRoot; changed = true }
        if self.rexRuntime !== rexRuntime { self.rexRuntime = rexRuntime; changed = true }
        if changed || self.rexTranscriptSource == nil {
            self.rexTranscriptSource = Self.makeRexTranscriptSource(rex: self.rexRef, workspaceRoot: self.rexWorkspaceRoot, rexRuntime: self.rexRuntime)
        }
    }

    private static func makeRexTranscriptSource(
        rex: RexAgentRef?,
        workspaceRoot: String?,
        rexRuntime: RexRuntime?
    ) -> (any MateTranscriptSource)? {
        guard let rex else { return nil }
        let root = workspaceRoot ?? FileManager.default.homeDirectoryForCurrentUser.path
        let telemetry = rexRuntime?.telemetry
        let client = rexRuntime?.rexClient ?? RexClient()
        let agentID = rex.agentID
        let blockID = rex.blockID
        return RexTranscriptReader(
            workspaceRoot: root,
            sessionID: rex.sessionID,
            blockID: blockID,
            cli: rex.cli,
            transcriptPathProvider: {
                telemetry?.readHookSnapshot(agentID: agentID, blockID: blockID)?.transcriptPath
            },
            captureProvider: { sid, bid in
                try await client.capture(sessionID: sid, blockID: bid)
            }
        )
    }

    var status: AgentStatus? { runtime == .rex ? rexStatus : snapshot?.status }
    var isActive: Bool { runState.isActive || status?.isActive == true || isSending }
    var needsInput: Bool {
        if runtime == .rex {
            return runState == .waitingForInput || rexStatus == .waiting
        }
        return runState == .waitingForInput || snapshot.map { $0.status == .waiting || $0.pendingRequestCount > 0 } ?? false
    }

    /// Refreshes the thread's (or Rex pane's) state. Also loads the transcript the first time.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        if runtime == .rex {
            await refreshRex()
            if !loaded { await pollTranscript() }
            return
        }
        do {
            let r = try await T3Client.conversation(threadID: threadID, messages: usingCLIFallback ? 30 : 0)
            snapshot = r.snapshot
            if usingCLIFallback { applyCLIMessages(r.messages) }
            if error?.hasPrefix("T3:") == true || !usingCLIFallback { error = nil }
        } catch {
            self.error = error.localizedDescription
        }
        if !loaded { await pollTranscript() }
    }

    private func refreshRex() async {
        guard let rex = rexRef else { return }
        if ClawbanApp.isDemoRex && rex.sessionID.hasPrefix("session:de") {
            rexStatus = .completed
            runState = .done
            error = nil
            return
        }
        guard let rexRuntime else {
            self.error = "Rex runtime is disabled in Settings."
            return
        }
        let synthetic = CardAgent(threadID: threadID, status: rexStatus ?? .running,
                                  worktreePath: rexWorkspaceRoot, runtime: .rex, rex: rex)
        do {
            let snap = try await rexRuntime.snapshot(for: synthetic)
            rexStatus = snap.status
            let mapped: MateRunState = switch snap.status {
            case .running, .starting: .running
            case .waiting: .waitingForInput
            case .failed: .failed(snap.failure)
            case .interrupted, .cancelled: .interrupted
            case .completed: .done
            default: .idle
            }
            if mapped != runState { runState = mapped }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Reads turn items changed since the last poll and merges them in place.
    func pollTranscript() async {
        if runtime == .rex {
            guard !polling else { return }
            polling = true
            defer { polling = false }
            if ClawbanApp.isDemoRex, rexRef?.sessionID.hasPrefix("session:de") == true {
                if lastRexSourceItems.isEmpty {
                    lastRexSourceItems = [
                        TranscriptItem(id: "demo-rex-1", ordinal: 1, status: .completed, streaming: false, updatedAt: "",
                                       kind: .message(isUser: false, text: "Watching 7 Rex cards across demo-rex-repo. 1 card is waiting for your approval in Rex, and PR #101 is approved and ready to merge.", images: [], fromAgent: true))
                    ]
                    applyRexTranscript(sourceItems: lastRexSourceItems)
                }
                loaded = true
                return
            }
            if let source = rexTranscriptSource {
                let updated = await source.readUpdates()
                if !updated.isEmpty {
                    lastRexSourceItems = updated
                }
                applyRexTranscript(sourceItems: lastRexSourceItems)
            }
            loaded = true
            return
        }
        guard !polling, !usingCLIFallback else { return }
        polling = true
        defer { polling = false }
        do {
            let batch = try await reader.read()
            var copy = items
            if MateTranscript.merge(batch.rows, into: &copy) { items = copy }
            let state = MateTranscript.runState(latestRunStatus: batch.latestRunStatus, items: items)
            if state != runState { runState = state }
            dropRecorded()
        } catch {
            usingCLIFallback = true
            let r = try? await T3Client.conversation(threadID: threadID, messages: 30)
            if let r { snapshot = r.snapshot; applyCLIMessages(r.messages) }
        }
        loaded = true
    }

    private func applyRexTranscript(sourceItems: [TranscriptItem]) {
        // Drop confirmed optimistic sends once either:
        // (a) a capture item (`rex-capture-*`) changed since send (and contains the sent text or reflects a newer capture), or
        // (b) a JSONL item with `ordinal > afterOrdinal` contains the sent text (works even when capped at 300 items).
        confirmedRexSends.removeAll { pending in
            guard case .message(_, let sentText, _, _) = pending.item.kind, !sentText.isEmpty else {
                return true
            }
            if let captureItem = sourceItems.first(where: { $0.id.hasPrefix("rex-capture-") }),
               case .message(_, let captureText, _, _) = captureItem.kind {
                if captureText != pending.captureTextAtSend && captureText.contains(sentText) {
                    return true
                }
            }
            return sourceItems.contains { item in
                guard item.ordinal > pending.afterOrdinal, !item.id.hasPrefix("rex-capture-") else { return false }
                if case .message(_, let txt, _, _) = item.kind {
                    return txt.contains(sentText)
                }
                return false
            }
        }
        var merged = sourceItems
        var nextOrd = (merged.last?.ordinal ?? 0) + 1
        for pending in confirmedRexSends {
            var copy = pending.item
            copy.ordinal = nextOrd
            nextOrd += 1
            merged.append(copy)
        }
        if merged != items {
            items = merged
        }
    }

    private func applyCLIMessages(_ messages: [T3Message]) {
        let mapped = messages.enumerated().map { i, m in
            let (text, images) = m.isUser ? MateTranscript.extractPathImages(m.text) : (m.text, [])
            return TranscriptItem(id: "cli:\(i)", ordinal: i, status: .completed, streaming: false, updatedAt: "",
                                  kind: .message(isUser: m.isUser, text: text, images: images, fromAgent: false))
        }
        if mapped != items { items = mapped }
        runState = snapshot.map { s in
            s.status.isActive ? .running : s.status == .waiting ? .waitingForInput
                : s.status == .failed ? .failed(nil) : s.status == .completed ? .done : .idle
        } ?? .idle
        loaded = true
    }

    /// Removes queued messages the agent has recorded: the n-th new user message belongs to the n-th queued send.
    private func dropRecorded() {
        guard let base = queue.first?.afterOrdinal else { return }
        let recorded = items.filter { $0.ordinal > base && $0.isUserMessage }
        let n = min(recorded.count, queue.prefix { $0.delivered }.count)
        guard n > 0 else { return }
        queue.removeFirst(n)
        // The rest only wait for user messages after the ones just matched.
        for i in queue.indices { queue[i].afterOrdinal = recorded[n - 1].ordinal }
    }

    /// Takes a queued message back before the agent gets to it. Unsupported on Rex (no T3Server call).
    func cancelQueued(_ entry: PendingSend) async {
        guard runtime == .t3 else { return }
        let delivered = queue.filter(\.delivered)
        guard entry.delivered, let index = delivered.firstIndex(where: { $0.id == entry.id }) else { return }
        let thread = threadID
        let runs = await Task.detached { T3QueuedRuns.queued(threadID: thread) }.value
        guard let runID = T3QueuedRuns.match(index: index, sentTexts: delivered.map(\.text), runs: runs) else {
            // T3 has nothing queued for it: the turn already started (or the message was taken back in T3).
            error = "That message isn't queued any more: the agent has already picked it up."
            return
        }
        do {
            if !T3Server.hasToken { try await T3Server.connect() }
            try await T3Server.cancelQueued(runID: runID, threadID: threadID)
            queue.removeAll { $0.id == entry.id }
            error = nil
        } catch {
            self.error = "Couldn't remove the queued message: \(error.localizedDescription)"
        }
    }

    /// The question, approval or secret request the agent is blocked on, if it can be answered here.
    var pendingRequest: T3PendingRequest? {
        guard runtime == .t3 else { return nil }
        return MateTranscript.pendingRequest(items)
    }

    /// Answers the pending request, connecting Clawban to T3 first if it isn't. Returns once T3 records the answer.
    func respond(_ request: T3PendingRequest, _ response: T3RequestResponse) async throws {
        guard runtime == .t3 else { return }
        try await T3RequestResponder.current.send(response, to: request, threadID: threadID)
        for _ in 0..<20 where pendingRequest?.id == request.id {
            await pollTranscript()
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Sends a message. On Rex, exit 0 confirms immediately without leaving a T3 queued entry.
    /// On T3, queues as the next turn while busy. Returns false on failure so the caller restores the draft.
    @discardableResult
    func send(_ text: String, images: [ComposerImage], note: String = "") async -> Bool {
        let typed = MateAttachments.messageText(text, images: images)
        guard !typed.isEmpty else { return false }
        let message = typed + note
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = PendingSend(text: trimmed, images: images,
                                afterOrdinal: queue.first?.afterOrdinal ?? items.last?.ordinal ?? -1)
        queue.append(entry)

        if runtime == .rex {
            let previous = sendChain
            let task = Task { @MainActor () -> Bool in
                await previous?.value
                do {
                    if let customSender = rexSender {
                        try await customSender(message)
                    } else {
                        guard let rex = rexRef, let rexRuntime else {
                            throw T3Error(message: "Rex runtime is disabled in Settings.")
                        }
                        let link = MateLink(threadID: threadID, link: nil, startedAt: .now, runtime: .rex, rex: rex)
                        try await rexRuntime.sendToCoordinator(link, message: message, automated: false)
                    }
                    // Confirm immediately on exit 0 (never leave a T3-style queued item, and preserve across
                    // transcript polls until JSONL / capture catches up).
                    error = nil
                    queue.removeAll { $0.id == entry.id }
                    let nextOrd = (items.last?.ordinal ?? 0) + 1
                    let sentImages = images.map {
                        TranscriptImage(id: $0.id.uuidString, name: $0.url.lastPathComponent, url: $0.url, sentAsPath: true)
                    }
                    let sentItem = TranscriptItem(
                        id: "rex-sent:\(entry.id.uuidString)",
                        ordinal: nextOrd,
                        status: .completed,
                        streaming: false,
                        updatedAt: "",
                        kind: .message(isUser: true, text: trimmed, images: sentImages, fromAgent: false)
                    )
                    let maxSourceOrdinal = lastRexSourceItems.map(\.ordinal).max() ?? 0
                    let captureText: String? = lastRexSourceItems.first(where: { $0.id.hasPrefix("rex-capture-") }).flatMap { item in
                        if case .message(_, let txt, _, _) = item.kind { return txt }
                        return nil
                    }
                    confirmedRexSends.append(ConfirmedRexSend(
                        item: sentItem,
                        afterOrdinal: maxSourceOrdinal,
                        captureTextAtSend: captureText
                    ))
                    applyRexTranscript(sourceItems: lastRexSourceItems)
                    return true
                } catch {
                    self.error = error.localizedDescription
                    queue.removeAll { $0.id == entry.id }
                    return false
                }
            }
            sendChain = Task { _ = await task.value }
            let ok = await task.value
            if ok { await pollTranscript() }
            return ok
        }

        // One CLI call at a time, so quick successive messages keep their order.
        let previous = sendChain
        let task = Task { @MainActor () -> Bool in
            await previous?.value
            do {
                try await T3Client.send(threadID: threadID, message: message)
                error = nil
                if let i = queue.firstIndex(where: { $0.id == entry.id }) { queue[i].delivered = true }
                return true
            } catch {
                self.error = error.localizedDescription
                queue.removeAll { $0.id == entry.id }
                return false
            }
        }
        sendChain = Task { _ = await task.value }
        let ok = await task.value
        guard ok else { return false }
        // Poll quickly until T3 records the message so the optimistic bubble hands over cleanly.
        for _ in 0..<20 where queue.contains(where: { $0.id == entry.id }) {
            await pollTranscript()
            if usingCLIFallback { await refresh(); break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return true
    }
}

extension AppStore {
    /// Picking a mission's tab (or its row in the full view) makes it the board's live one and tells the mate, so it
    /// saves where the old one stands and reads the new one. The board's general chat (nil) changes nothing for the
    /// mate. A board filter follows the pick (the Board chat clears it).
    func switchMission(_ id: UUID?, board: Board, chat: MateChat) {
        updateMatePanel(for: board.id) { $0.select(missionID: id) }
        guard let id, id != board.liveMissionID, let m = board.allMissions.first(where: { $0.id == id }) else { return }
        let old = board.allMissions.first { $0.id == board.liveMissionID }
        setLiveMission(id, boardID: board.id)
        Task { _ = await chat.send(Missions.focusMessage(m, from: old), images: []) }
    }
}

extension TranscriptItem {
    var isUserMessage: Bool {
        if case .message(true, _, _, _) = kind { return true }
        return false
    }
}

/// The toolbar's Mate button: names the panel it opens and says what the mate is doing.
struct MateToolbarLabel: View {
    @Environment(AgentMonitor.self) private var agents
    var board: Board

    var body: some View {
        let chat = board.mate.map { m in
            MateChat.forAgent(m.threadID, runtime: m.effectiveRuntime, rex: m.rex,
                              workspaceRoot: board.rex?.repoPath, rexRuntime: agents.rexRuntime)
        }
        let needsInput = chat?.needsInput == true
        Label {
            Text(needsInput ? "Mate needs you" : "Mate")
        } icon: {
            if chat?.isActive == true, !needsInput {
                Spinner(color: Theme.amber, size: 12)
            } else {
                Image(systemName: board.mate == nil ? "sailboat" : "sailboat.fill")
            }
        }
        .labelStyle(.titleAndIcon)
        // nil keeps the toolbar's own color, which dims with the window and changes when the panel is open.
        .foregroundColor(needsInput ? Theme.amber : nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(needsInput ? "Mate, needs you" : chat?.isActive == true ? "Mate, working" : "Mate")
    }
}

/// Slow background check of the mate's thread for the toolbar button; the open panel polls faster.
struct MateStatusPolling: ViewModifier {
    @Environment(AgentMonitor.self) private var agents
    var mateLink: MateLink?
    var workspaceRoot: String?

    init(mateLink: MateLink?, workspaceRoot: String? = nil) {
        self.mateLink = mateLink
        self.workspaceRoot = workspaceRoot
    }

    init(threadID: String?) {
        self.mateLink = threadID.map { MateLink(threadID: $0) }
        self.workspaceRoot = nil
    }

    func body(content: Content) -> some View {
        let pollID = mateLink.map { "\($0.effectiveRuntime.rawValue):\($0.threadID)" }
        content.task(id: pollID) {
            guard let mateLink else { return }
            let chat = MateChat.forAgent(mateLink.threadID, runtime: mateLink.effectiveRuntime, rex: mateLink.rex,
                                         workspaceRoot: workspaceRoot, rexRuntime: agents.rexRuntime)
            while !Task.isCancelled {
                await chat.refresh()
                await chat.pollTranscript()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }
}

/// The mate panel with its leading divider, which drags to resize it. Its own view, so a drag
/// re-evaluates only this (and the board's room for it), not the board's canvas. The width is the board's own.
struct MatePanelColumn: View {
    @Environment(AppStore.self) private var store
    var board: Board
    @Binding var editingBoard: Board?
    var layout: CardPanelLayout

    private static let size = PanelWidth.mate
    /// The width while the divider is dragged; saved as the board's width when the drag ends.
    @State private var liveWidth: CGFloat?
    @State private var dragStartWidth: CGFloat?
    /// Tracks the resize cursor so it is pushed and popped exactly once, hover or drag.
    @State private var hovering = false
    @State private var cursorPushed = false

    /// Capped by the board area (canvas plus this panel), so a width saved in a bigger window still fits.
    private var width: CGFloat {
        liveWidth ?? Self.size.clamp(store.matePanelWidth(for: board.id), available: layout.safe.width)
    }

    var body: some View {
        // The `GeometryReader` keeps the panel's contents out of the board's layout: the board's overlay asks for this
        // column's size to place it, and through a plain stack that measured the whole chat transcript each time.
        GeometryReader { geo in
            HStack(spacing: 0) {
                Rectangle().fill(Theme.hairlineStrong).frame(width: 1)
                MatePanel(board: board, editingBoard: $editingBoard)
                    .id(board.id)
                    .frame(width: width)
            }
            .frame(height: geo.size.height)
        }
        .frame(width: width + 1)
        .overlay(alignment: .leading) { resizeHandle }
    }

    /// A hit area a few points wider than the 1-pt divider, straddling it.
    private var resizeHandle: some View {
        Color.clear
            .frame(width: 9)
            .contentShape(Rectangle())
            .offset(x: -4)
            .onHover { inside in
                hovering = inside
                syncCursor()
            }
            .onDisappear {
                hovering = false
                dragStartWidth = nil
                syncCursor()
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? width
                        if dragStartWidth == nil { dragStartWidth = start; syncCursor() }
                        liveWidth = Self.size.dragged(from: start, translation: value.translation.width,
                                                      available: layout.safe.width)
                    }
                    .onEnded { _ in
                        if let w = liveWidth { store.setMatePanelWidth(w, for: board.id) }
                        liveWidth = nil
                        dragStartWidth = nil
                        syncCursor()
                    })
    }

    /// The left-right resize cursor shows while the pointer is over the divider or a drag is under way.
    private func syncCursor() {
        let want = hovering || dragStartWidth != nil
        if want && !cursorPushed { NSCursor.resizeLeftRight.push(); cursorPushed = true }
        else if !want && cursorPushed { NSCursor.pop(); cursorPushed = false }
    }
}

struct MatePanel: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board
    @Binding var editingBoard: Board?
    @State private var starting = false
    @State private var startError: String?
    @State private var pickingThread = false
    @State private var startingMinion = false
    /// The board's saved tab; Minion reads as Chat while the board has no minion.
    private var tab: Tab {
        let saved = store.matePanel(for: board.id).tab
        return saved == .minion && board.minion == nil ? .chat : saved
    }
    private var tabBinding: Binding<Tab> {
        Binding(get: { tab }, set: { t in store.updateMatePanel(for: board.id) { $0.tab = t } })
    }
    private var tabs: [Tab] { board.minion == nil ? [.chat, .canvas] : [.chat, .minion, .canvas] }

    typealias Tab = MatePanelTab

    /// The mission the chat is on: the one the user picked, while it is still open.
    private var selectedMission: Mission? {
        guard let id = store.matePanel(for: board.id).missionID else { return nil }
        return board.allMissions.first { $0.id == id && $0.isOpen && $0.phase != .proposed }
    }

    private func switchMission(_ id: UUID?, chat: MateChat) { store.switchMission(id, board: board, chat: chat) }

    private func showCanvas() {
        withAnimation(Theme.snappy) { store.updateMatePanel(for: board.id) { $0.tab = .canvas } }
    }

    private func chat(for link: MateLink) -> MateChat {
        MateChat.forAgent(link.threadID, runtime: link.effectiveRuntime, rex: link.rex,
                          workspaceRoot: board.rex?.repoPath, rexRuntime: agents.rexRuntime)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if board.mate != nil {
                Picker("", selection: tabBinding) {
                    ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented)
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let m = board.mate {
                // Only mount the active tab: keeping hidden conversations and their web views alive in a ZStack
                // doubles layout churn when Settings or themes update.
                // Draft text/images live on `MateChat`, so half-typed messages still survive tab switches.
                switch tab {
                case .chat:
                    let c = chat(for: m)
                    MissionTabs(board: board, selected: selectedMission?.id, select: { switchMission($0, chat: c) })
                    MissionTray(board: board, mission: selectedMission) { text in Task { _ = await c.send(text, images: []) } }
                    MateConversation(board: board, chat: c, openCanvas: showCanvas)
                        .id(m.threadID)
                case .minion:
                    if let minion = board.minion {
                        MateConversation(board: board, chat: chat(for: minion),
                                         openCanvas: showCanvas,
                                         who: "minion")
                            .id(minion.threadID)
                    }
                case .canvas:
                    let opened = store.matePanel(for: board.id).canvasID
                    MateCanvasSurface(board: board, preferredID: opened).id(opened ?? "").background(Theme.column)
                }
            } else {
                emptyState
            }
        }
        .background(Theme.column)
        .modifier(MateThreadPolling(boardID: board.id, mateLink: board.mate, workspaceRoot: board.rex?.repoPath, updateMateLink: true))
        .modifier(MateThreadPolling(boardID: board.id, mateLink: board.minion, workspaceRoot: board.rex?.repoPath, updateMateLink: false))
        .sheet(isPresented: $pickingThread) {
            if board.rex != nil || board.mate?.effectiveRuntime == .rex {
                RexMatePicker(board: board) { link in
                    if let oldMate = store.board(board.id)?.mate, oldMate.effectiveRuntime == .rex {
                        agents.rexRuntime?.revokeCoordinator(oldMate)
                    }
                    store.setMate(link, for: board.id)
                }
            } else {
                ThreadPicker(board: board) { t in
                    store.setMate(MateLink(threadID: t.id, link: t.link, startedAt: .now), for: board.id)
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sailboat.fill").foregroundStyle(Theme.textDim)
            Text("Mate").uiFont(size: 13, weight: .semibold).foregroundStyle(Theme.text)
            if let m = board.mate {
                MateStatusChip(chat: chat(for: m))
            }
            if let minion = board.minion {
                HStack(spacing: 4) {
                    Text("🤖").uiFont(size: 10)
                    MateStatusChip(chat: chat(for: minion))
                }
                .help("The minion runs the board day to day and gets every board event")
            }
            Spacer()
            if let m = board.mate {
                Button {
                    withAnimation(Theme.snappy) { store.updateMatePanel(for: board.id) { $0.fullView = true } }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").uiFont(size: 11, weight: .semibold)
                        .foregroundStyle(Theme.textDim)
                }
                .buttonStyle(.plain)
                .help("Full view: the mate takes the window, with every mission listed (Esc returns to the board)")
                .accessibilityLabel("Full view")
                let c = chat(for: m)
                Button(AgentOpener.openLabel(for: m.effectiveRuntime)) {
                    let fallback = c.snapshot?.link
                    Task { @MainActor in _ = await AgentOpener.open(mate: m, fallbackLink: fallback, store: store) }
                }
                .buttonStyle(CardButtonStyle())
                .lineLimit(1)
                .fixedSize()
                .disabled(!AgentOpener.canOpen(mate: m, fallbackLink: c.snapshot?.link))
                Menu {
                    Button((board.rex != nil || m.effectiveRuntime == .rex) ? "Use Another Rex Pane…" : "Use Another Thread…") {
                        pickingThread = true
                    }
                    Button("Start New Mate Session") { Task { await startMate() } }
                        .disabled(!board.hasAgentWorkspace)
                    Divider()
                    if board.minion == nil {
                        Button("Start Minion (runs the board for the mate)") { Task { await startMinion() } }
                            .disabled(!board.hasAgentWorkspace || startingMinion)
                    } else if let minion = board.minion {
                        Button(minion.effectiveRuntime == .rex ? "Open Minion in Rex" : "Open Minion in T3") {
                            let mc = chat(for: minion)
                            let fallback = mc.snapshot?.link
                            Task { @MainActor in _ = await AgentOpener.open(mate: minion, fallbackLink: fallback, store: store) }
                        }
                        Button("Remove Minion") {
                            if minion.effectiveRuntime == .rex {
                                agents.rexRuntime?.revokeCoordinator(minion)
                            }
                            store.setMinion(nil, for: board.id)
                            store.updateMatePanel(for: board.id) { if $0.tab == .minion { $0.tab = .chat } }
                        }
                    }
                    Divider()
                    Button("Copy Board Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(DeepLink.board(board.id).string, forType: .string)
                    }
                    Divider()
                    Button("Remove Mate", role: .destructive) {
                        if m.effectiveRuntime == .rex {
                            agents.rexRuntime?.revokeCoordinator(m)
                        }
                        store.setMate(nil, for: board.id)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(Theme.textDim)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            Button { withAnimation(Theme.springy) { store.updateMatePanel(for: board.id) { $0.isOpen = false } } } label: {
                Image(systemName: "xmark").uiFont(size: 10, weight: .bold).foregroundStyle(Theme.textDim)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: No mate yet

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "sailboat").uiFont(size: 30).foregroundStyle(Theme.amber.opacity(0.8))
            Text("No mate for this board").uiFont(size: 14, weight: .semibold).foregroundStyle(Theme.text)
            if !board.hasAgentWorkspace {
                Text(RuntimeRegistry.rexEnabled()
                     ? "A mate is a Rex pane or T3 Code thread that plans and coordinates this board through Clawban's MCP tools. "
                       + "Link the board to a repository or T3 project first."
                     : "A mate is a T3 Code thread that plans and coordinates this board through Clawban's MCP tools. "
                       + "Link the board to a T3 Code project first.")
                    .multilineTextAlignment(.center).uiFont(.callout).foregroundStyle(Theme.textDim)
                Button("Board Settings…") { editingBoard = board }
                    .buttonStyle(CardButtonStyle(prominent: true))
            } else if let rex = board.rex {
                Text("Start two Rex panes in \(rex.repoTitle): a mate you talk to, and a minion that "
                     + "runs the board (plans work into cards, keeps Linear in sync, starts and steers agents) and "
                     + "brings the mate only what needs you.")
                    .multilineTextAlignment(.center).uiFont(.callout).foregroundStyle(Theme.textDim)
                Button {
                    Task { await startMate() }
                } label: {
                    HStack(spacing: 6) {
                        if starting { Spinner(color: Theme.onColor(Theme.amber), size: 10) } else { Image(systemName: "sparkles") }
                        Text(starting ? "Starting…" : "Start mate session")
                    }
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .disabled(starting)
                .shimmer(starting, cornerRadius: 6)
                Button("Use existing Rex pane…") { pickingThread = true }
                    .buttonStyle(CardButtonStyle())
            } else if let t3 = board.t3 {
                Text("Start two T3 Code threads in \(t3.projectTitle): a mate you talk to, and a minion that "
                     + "runs the board (plans work into cards, keeps Linear in sync, starts and steers agents) and "
                     + "brings the mate only what needs you.")
                    .multilineTextAlignment(.center).font(.callout).foregroundStyle(Theme.textDim)
                Button {
                    Task { await startMate() }
                } label: {
                    HStack(spacing: 6) {
                        if starting { Spinner(color: Theme.onColor(Theme.amber), size: 10) } else { Image(systemName: "sparkles") }
                        Text(starting ? "Starting…" : "Start mate session")
                    }
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .disabled(starting)
                .shimmer(starting, cornerRadius: 6)
                Button("Use existing thread…") { pickingThread = true }
                    .buttonStyle(CardButtonStyle())
            }
            if let startError {
                Label(startError, systemImage: "exclamationmark.octagon.fill")
                    .uiFont(.caption).foregroundStyle(Theme.red).multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func startMinion() async {
        startingMinion = true
        startError = nil
        defer { startingMinion = false }
        do {
            _ = try await MateSession.startMinion(boardID: board.id, store: store, rexRuntime: agents.rexRuntime)
        } catch {
            store.notice = "Couldn't start the minion: " + error.localizedDescription
        }
    }

    private func startMate() async {
        starting = true
        startError = nil
        defer { starting = false }
        do {
            let started = try await MateSession.startWithMinion(boardID: board.id, store: store, rexRuntime: agents.rexRuntime)
            if let e = started.minionError {
                store.notice = "Started the mate without a minion. Couldn't start the minion: " + e.localizedDescription
            }
        } catch {
            startError = error.localizedDescription
        }
    }
}

struct MateStatusChip: View {
    var chat: MateChat

    var body: some View {
        HStack(spacing: 4) {
            if chat.needsInput {
                PulseDot(color: Theme.amber, size: 6)
                Text("needs you").foregroundStyle(Theme.amber)
            } else if chat.isActive {
                Spinner(color: Theme.blue, size: 9)
                Text(chat.isSending ? "sending" : "working").foregroundStyle(Theme.blue)
            } else if let s = chat.status {
                if s.isFinishedBadly { Circle().fill(Theme.red).frame(width: 6, height: 6) }
                Text(s == .unknown ? "…" : s.rawValue.replacingOccurrences(of: "_", with: " ")).foregroundStyle(Theme.textDim)
            }
        }
        .uiFont(size: 11, weight: .medium)
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: Thread Polling

/// Keeps a mate or minion thread's transcript and header status chip updated while the panel is open,
/// independent of which tab is currently mounted.
struct MateThreadPolling: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var boardID: UUID
    var mateLink: MateLink?
    var workspaceRoot: String?
    var updateMateLink: Bool

    func body(content: Content) -> some View {
        let pollID = mateLink.map { "\($0.effectiveRuntime.rawValue):\($0.threadID)" }
        content
            // Transcript: fast while a run is active, slow when idle.
            .task(id: pollID) {
                guard let mateLink else { return }
                let chat = MateChat.forAgent(mateLink.threadID, runtime: mateLink.effectiveRuntime, rex: mateLink.rex,
                                             workspaceRoot: workspaceRoot, rexRuntime: agents.rexRuntime)
                while !Task.isCancelled {
                    await chat.pollTranscript()
                    let fast = chat.isActive || chat.needsInput
                    try? await Task.sleep(for: .milliseconds(fast ? 400 : 3000))
                }
            }
            // Thread/pane state through CLI, less often.
            .task(id: pollID.map { "cli-\($0)" }) {
                guard let mateLink else { return }
                let chat = MateChat.forAgent(mateLink.threadID, runtime: mateLink.effectiveRuntime, rex: mateLink.rex,
                                             workspaceRoot: workspaceRoot, rexRuntime: agents.rexRuntime)
                while !Task.isCancelled {
                    await chat.refresh()
                    if updateMateLink, mateLink.effectiveRuntime == .t3, let link = chat.snapshot?.link,
                       let m = store.board(boardID)?.mate, m.threadID == chat.threadID, m.link != link {
                        store.setMate(MateLink(threadID: m.threadID, link: link, startedAt: m.startedAt), for: boardID)
                    }
                    try? await Task.sleep(for: .seconds(chat.isActive ? 5 : 15))
                }
            }
    }
}

// MARK: Scroll Pinning

/// Non-observable coalescer so scheduling a deferred `scrollTo` never mutates view `@State`.
@MainActor
private final class ScrollToBottomCoalescer {
    private var task: Task<Void, Never>?

    func schedule(_ action: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            await Task.yield()
            self?.task = nil
            guard !Task.isCancelled else { return }
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

// MARK: Conversation

/// How tall the parts docked under the transcript may get, so that all of them fit in the panel together.
enum ChatDockHeights {
    /// What the form needs besides its question list (header, buttons, padding), plus the tray's collapsed bar.
    static let formChrome: CGFloat = 130

    static func tray(panel: CGFloat, hasForm: Bool) -> CGFloat {
        hasForm ? max(panel - formChrome, 0) * 0.3 : panel * 0.45
    }

    static func form(panel: CGFloat) -> CGFloat { max(panel - formChrome, 0) * 0.6 }
}

struct MateConversation: View {
    var board: Board
    var chat: MateChat
    /// Shows the panel's Canvas tab.
    var openCanvas: () -> Void = {}
    /// Who the composer talks to ("mate" or "minion").
    var who = "mate"
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @State private var copiedDebug = false
    // `@` completion: cards by identifier, title, PR or branch
    @State private var mention: CardMentions.Token?
    @State private var mentionMatches: [CardMentions.Match] = []
    @State private var mentionHighlight = 0
    @State private var dismissedMentionAt: Int?
    /// The composer's last cursor (markdown offset): where a ⌘-clicked card goes.
    @State private var lastCursor: Int?
    @State private var cursorRequest: ComposerTextView.CursorRequest?
    @State private var composerHeight: CGFloat = ComposerTextView.minHeight
    @State private var composerFocused = false
    @State private var focusRequest = 0
    @State private var pinnedToBottom = true
    @State private var window = TranscriptWindow()
    @State private var scrollCoalescer = ScrollToBottomCoalescer()
    @State private var preview: PreviewTarget?
    @State private var dropTargeted = false
    @State private var panelHeight: CGFloat = 600

    private var targetMate: MateLink? {
        who == "minion" ? board.minion : board.mate
    }

    private var threadLink: String? {
        chat.snapshot?.link ?? targetMate?.link
    }

    private var openInRuntime: (() -> Void)? {
        guard let target = targetMate, AgentOpener.canOpen(mate: target, fallbackLink: threadLink) else { return nil }
        let fallback = threadLink
        let store = store
        return {
            Task { @MainActor in _ = await AgentOpener.open(mate: target, fallbackLink: fallback, store: store) }
        }
    }

    var body: some View {
        let pending = chat.pendingRequest
        let form = pending?.id == chat.setAsideRequestID ? nil : pending
        VStack(spacing: 0) {
            transcript
                .modifier(ChatLinkScope(boardID: board.id))
            if let e = chat.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .uiFont(.caption).foregroundStyle(Theme.amber).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.amber.opacity(0.08))
            }
            // The form has its own header, so the bar would only repeat it.
            if form == nil {
                RunStateBar(state: chat.runState, sending: chat.isSending, queued: chat.runtime == .rex ? 0 : chat.queue.filter(\.delivered).count,
                            answerLabel: pending != nil ? "Answer" : (chat.runtime == .rex ? "Open in Rex" : "Answer in T3"),
                            onAnswer: pending != nil ? { chat.setAsideRequestID = nil } : openInRuntime)
            }
            if who == "mate" {
                BoardInboxTray(board: board, maxHeight: ChatDockHeights.tray(panel: panelHeight, hasForm: form != nil))
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let form {
                RequestForm(request: form, who: who, maxHeight: ChatDockHeights.form(panel: panelHeight),
                            send: { try await chat.respond(form, $0) }, openInT3: openInRuntime,
                            writeMessage: { chat.setAsideRequestID = form.id; focusRequest += 1 })
                    .id(form.id)
            } else {
                // In the layout, above the input, so it pushes the transcript up instead of covering the field.
                if mentionOpen { mentionList.padding(.top, 6) }
                composer
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Theme.accent.opacity(0.06))
                    .overlay(Label("Drop images to attach", systemImage: "photo.on.rectangle").foregroundStyle(Theme.accent))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.image, .fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        // Measure the height the panel gives, not what the content takes: the docked parts are sized from it, so
        // content that overflows would raise its own limit and push the form's buttons off the window.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        .sheet(item: $preview) { p in ImagePreviewSheet(url: p.url, name: p.name) }
        .onDisappear {
            scrollCoalescer.cancel()
        }
        .onChange(of: store.mateMentionRequest, initial: true) { _, request in insertClickedCard(request) }
    }

    // MARK: Transcript

    private func setPinned(_ pinned: Bool) {
        pinnedToBottom = pinned
        if pinned {
            window.release()
        } else {
            window.hold(in: chat.items)
            scrollCoalescer.cancel()
        }
    }

    /// Builds earlier items above the ones shown, keeping the item that was first where the user is reading.
    private func showEarlier(_ proxy: ScrollViewProxy) {
        setPinned(false)
        guard let first = window.showEarlier(in: chat.items) else { return }
        scrollCoalescer.schedule { proxy.scrollTo(first, anchor: .top) }
    }

    private func scheduleScrollToBottom(_ proxy: ScrollViewProxy) {
        scrollCoalescer.schedule {
            guard pinnedToBottom else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    /// A plain stack over a window of the items, never a `LazyVStack`: with short tool rows next to tall web cards,
    /// the lazy stack's prefetch kept re-arming its own layout transaction and held the main thread at 100% CPU.
    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !chat.loaded {
                        ForEach(0..<3, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 10).fill(Theme.card)
                                .frame(width: [220, 280, 160][i], height: 44)
                                .frame(maxWidth: .infinity, alignment: i == 1 ? .trailing : .leading)
                                .shimmer()
                        }
                    } else if chat.items.isEmpty && chat.queue.isEmpty {
                        Text(chat.status == .missing
                             ? (chat.runtime == .rex ? "Rex can't find this pane any more." : "T3 can't find this thread any more.")
                             : "No messages yet.")
                            .uiFont(.callout).foregroundStyle(Theme.textDim)
                            .frame(maxWidth: .infinity).padding(.top, 30)
                    }
                    let items = chat.items
                    let hidden = window.start(in: items)
                    // Over all items: an older call must not show the canvas just because the latest one is hidden.
                    let inline = MateTranscript.inlineCanvases(items)
                    if hidden > 0 {
                        Button { showEarlier(proxy) } label: {
                            Label("Show earlier messages (\(hidden) hidden)", systemImage: "chevron.up")
                                .uiFont(size: 11, weight: .medium).foregroundStyle(Theme.textDim)
                                .frame(maxWidth: .infinity).padding(.vertical, 5)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(items[hidden...]) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            TranscriptRow(item: item, onOpenImage: { img in preview = PreviewTarget(url: img.url, name: img.name) })
                                .equatable()
                            if case .tool(let t) = item.kind, let page = t.page {
                                InlineHTMLCard(page: page)
                            }
                            if let canvasID = inline[item.id], board.boardCanvases.contains(where: { $0.id == canvasID }) {
                                InlineCanvasCard(board: board, canvasID: canvasID, openCanvas: openCanvas)
                            }
                        }
                    }
                    ForEach(chat.queue) { p in
                        VStack(alignment: .trailing, spacing: 3) {
                            MessageBubble(text: p.text, isUser: true,
                                          images: p.images.map { TranscriptImage(id: $0.id.uuidString, name: $0.url.lastPathComponent,
                                                                                 url: $0.url, sentAsPath: true) })
                                .shimmer(!p.delivered).opacity(0.8)
                            if p.delivered && chat.runtime == .t3 {
                                HStack(spacing: 6) {
                                    Label(chat.needsInput ? "Queued, waits until you've answered the \(who)"
                                          : "Queued, sends when the agent finishes this turn", systemImage: "clock")
                                        .uiFont(.caption2).foregroundStyle(Theme.textFaint)
                                    Button {
                                        Task { await chat.cancelQueued(p) }
                                    } label: {
                                        Label("Remove", systemImage: "xmark.circle").uiFont(.caption2)
                                    }
                                    .buttonStyle(.plain).foregroundStyle(Theme.textDim)
                                    .help("Take this message back before the \(who) gets to it")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(12)
                // On the padded stack, so scrolling to its bottom edge reaches the real end of the content.
                .id("bottom")
            }
            // Opens at the bottom, and a short chat sits there. Growth is followed below, not by a `.sizeChanges` anchor.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .onScrollGeometryChange(for: TranscriptScrollPin.Sample.self) { g in
                .init(offset: g.contentOffset.y, content: g.contentSize.height, container: g.containerSize.height)
            } action: { old, new in
                switch TranscriptScrollPin.change(pinned: pinnedToBottom, from: old, to: new) {
                case .none: break
                case .pin: setPinned(true)
                case .unpin: setPinned(false)
                case .follow: scheduleScrollToBottom(proxy)
                }
            }
            .onChange(of: chat.items.last) { _, _ in
                if pinnedToBottom { scheduleScrollToBottom(proxy) }
            }
            .onChange(of: chat.queue.count) { old, new in
                if new > old { setPinned(true); withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            .onChange(of: chat.threadID) {
                window = TranscriptWindow()
                pinnedToBottom = true
                scheduleScrollToBottom(proxy)
            }
            .overlay(alignment: .bottomTrailing) {
                if !pinnedToBottom && chat.loaded {
                    Button {
                        setPinned(true)
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").uiFont(size: 11, weight: .bold)
                            .foregroundStyle(Theme.text)
                            .frame(width: 26, height: 26)
                            .background(Theme.cardHover, in: Circle())
                            .overlay(Circle().strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .help("Jump to latest")
                    .padding(10)
                }
            }
        }
    }

    // MARK: Composer

    private var canSend: Bool {
        (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.draftImages.isEmpty)
    }

    private func copyDebug() {
        let board = board, items = chat.items
        let mateID = board.mate?.effectiveRuntime == .t3 ? board.mate?.threadID : nil
        let minionID = board.minion?.effectiveRuntime == .t3 ? board.minion?.threadID : nil
        let digest = agents.digestDebug(boardID: board.id)
        let reachable = agents.t3Reachable, rexReachable = agents.rexReachable, can = agents.canMessageThreads()
        let ghPausedUntil = agents.prs.pausedUntil
        let isRexBoard = board.rex != nil || board.mate?.effectiveRuntime == .rex
        let rexMate = board.mate?.rex
        let rexTelemetry = agents.rexRuntime?.telemetry
        Task {
            let (m, n, codexTrust, hookSnap) = await Task.detached {
                let m = mateID.flatMap { InboxActions.latestRun(threadID: $0) }
                let n = minionID.flatMap { InboxActions.latestRun(threadID: $0) }
                let trust: RexHookInstaller.CodexTrustStatus? = isRexBoard ? RexHookInstaller.codexTrustStatus() : nil
                let hook = rexMate.flatMap { rexTelemetry?.readHookSnapshot(agentID: $0.agentID, blockID: $0.blockID) }
                return (m, n, trust, hook)
            }.value
            let text = MateDebug.report(board: board, chatItems: items, context: .init(
                now: .now, t3Reachable: reachable, canMessage: can,
                lastDigestCheck: digest.check, lastDigestAttempt: digest.attempt, mateRun: m, minionRun: n,
                rexReachable: isRexBoard ? rexReachable : nil,
                rexTelemetryTier: isRexBoard ? (hookSnap != nil ? "Tier 1 (hook)" : "Tier 3 (poll)") : nil,
                rexHookUpdatedAt: hookSnap?.updatedAt,
                codexTrustStatus: codexTrust,
                ghPausedUntil: ghPausedUntil))
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copiedDebug = true
            try? await Task.sleep(for: .seconds(1.5))
            copiedDebug = false
        }
    }

    private var composer: some View {
        @Bindable var chat = chat
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                if !chat.draftImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(chat.draftImages) { img in
                                ComposerThumbnail(image: img, onRemove: { remove(img) },
                                                  onOpen: { preview = PreviewTarget(url: img.url, name: img.url.lastPathComponent) })
                            }
                        }
                        .padding(.top, 5).padding(.trailing, 5)
                    }
                }
                ZStack(alignment: .topLeading) {
                    if chat.draft.isEmpty {
                        Text(!chat.draftImages.isEmpty ? "Add a message, or just send the images"
                             : chat.needsInput ? "Message the \(who) (waits until you've answered)…"
                             : (chat.isActive && chat.runtime != .rex) ? "Message the \(who) (queued until this turn ends)…" : "Message the \(who)…")
                            .uiFont(size: 12.5).foregroundStyle(Theme.textFaint)
                            .padding(.leading, 4).padding(.top, 1)
                            .allowsHitTesting(false)
                    }
                    ComposerTextView(text: $chat.draft, height: $composerHeight, focusRequest: focusRequest,
                                     onSubmit: send,
                                     onImages: { chat.draftImages.append(contentsOf: $0) },
                                     onFocusChange: { composerFocused = $0 },
                                     onCursorChange: { text, cursor in
                                         lastCursor = cursor
                                         DispatchQueue.main.async { updateMention(text: text, cursor: cursor) }
                                     },
                                     // The text view gets Escape before any shortcut button, so close here.
                                     onKey: handleKey,
                                     cursorRequest: cursorRequest)
                        .frame(height: composerHeight)
                }
            }
            .padding(8)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(composerFocused && !chat.isActive ? Theme.accent.opacity(0.55) : Theme.hairlineStrong, lineWidth: 0.75))
            HStack(spacing: 8) {
                Button(action: pickImages) {
                    Image(systemName: "paperclip").foregroundStyle(Theme.textDim)
                }
                .buttonStyle(.plain)
                .help("Attach images (or paste ⌘V / drag them in)")
                Text("⏎ send · ⇧⏎ new line · @ a card").uiFont(.caption2).foregroundStyle(Theme.textFaint)
                Button(action: copyDebug) {
                    Image(systemName: copiedDebug ? "checkmark" : "ladybug").uiFont(size: 9)
                        .foregroundStyle(copiedDebug ? Theme.green : Theme.textFaint)
                }
                .buttonStyle(.plain)
                .help("Copy debug info (inbox state, digests, recent chat) to paste into a bug report")
                Spacer()
                Button(action: send) {
                    Label("Send", systemImage: "paperplane.fill")
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
            }
        }
        .padding(10)
    }

    // MARK: @ cards

    private var mentionOpen: Bool {
        guard let mention, mention.range.location != dismissedMentionAt else { return false }
        return !mentionMatches.isEmpty
    }

    private func updateMention(text: String, cursor: Int) {
        let token = CardMentions.token(in: text, cursor: cursor)
        if token?.query != mention?.query || token?.range.location != mention?.range.location { mentionHighlight = 0 }
        mention = token
        if token == nil || token?.range.location != dismissedMentionAt { dismissedMentionAt = nil }
        guard let token else {
            if !mentionMatches.isEmpty { mentionMatches = [] }
            return
        }
        mentionMatches = CardMentions.search(store.data.cards, query: token.query, boardID: board.id,
                                             details: { agents.prs.details($0) },
                                             column: { card in
                                                 guard let b = store.board(card.boardID),
                                                       let i = b.columns.firstIndex(where: { $0.id == card.columnID }) else { return nil }
                                                 return (i, b.columns[i])
                                             })
    }

    private func handleKey(_ key: ComposerTextView.ComposerKey) -> Bool {
        guard mentionOpen else {
            guard key == .escape else { return false }
            // In the full view Esc goes back to the board and leaves the docked panel as it was.
            if store.matePanel(for: board.id).fullView {
                withAnimation(Theme.snappy) { store.updateMatePanel(for: board.id) { $0.fullView = false } }
            } else {
                withAnimation(Theme.springy) { store.matePanelOpen = false }
            }
            return true
        }
        switch key {
        case .up: mentionHighlight = max(mentionHighlight - 1, 0)
        case .down: mentionHighlight = min(mentionHighlight + 1, mentionMatches.count - 1)
        case .submit, .tab: if mentionMatches.indices.contains(mentionHighlight) { choose(mentionMatches[mentionHighlight].card) }
        case .escape: dismissedMentionAt = mention?.range.location
        }
        return true
    }

    /// A card ⌘-clicked on the board: mention it where the cursor was.
    private func insertClickedCard(_ request: MateMentionRequest?) {
        guard let request, let card = store.card(request.cardID) else { return }
        store.mateMentionRequest = nil
        let result = CardMentions.insert(card, into: chat.draft, at: lastCursor)
        chat.draft = result.text
        lastCursor = result.cursor
        cursorRequest = .init(location: result.cursor)
        mention = nil
        mentionMatches = []
        focusRequest += 1
    }

    private func choose(_ card: Card) {
        guard let mention else { return }
        let result = CardMentions.insert(card, into: chat.draft, replacing: mention.range)
        chat.draft = result.text
        cursorRequest = .init(location: result.cursor)
        self.mention = nil
        mentionMatches = []
        focusRequest += 1
    }

    private var mentionList: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(mentionMatches.enumerated()), id: \.element.id) { i, m in
                HStack(spacing: 8) {
                    Text(m.card.linearIssue?.identifier ?? "card")
                        .uiFont(size: 11, weight: .medium, design: .monospaced)
                        .foregroundStyle(Theme.textDim)
                        .frame(minWidth: 52, alignment: .leading)
                    Text(m.card.title).uiFont(size: 12.5).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer(minLength: 0)
                    if let col = m.column {
                        let tint = Theme.accent(for: col)
                        Text(col.name)
                            .uiFont(size: 10, weight: .semibold).foregroundStyle(tint).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(tint.opacity(0.16), in: Capsule())
                    }
                    if let d = m.detail {
                        Text(d).uiFont(size: 10.5).foregroundStyle(Theme.textFaint).lineLimit(1)
                    } else if m.card.boardID != board.id, let b = store.board(m.card.boardID) {
                        Text(b.name).uiFont(size: 10.5).foregroundStyle(Theme.textFaint).lineLimit(1)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(i == mentionHighlight ? Theme.accent.opacity(0.28) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .onTapGesture { choose(m.card) }
                .onHover { if $0 { mentionHighlight = i } }
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
        .padding(.horizontal, 10)
    }

    private func send() {
        guard canSend, !mentionOpen else { return }
        let text = chat.draft, imgs = chat.draftImages
        chat.draft = ""
        chat.draftImages = []
        setPinned(true)
        // Inbox items the mate hasn't heard about ride along, so it sees them now, not after a quiet minute.
        let boardID = board.id
        let pending = who == "mate" && board.minion != nil && board.mate?.threadID == chat.threadID
            ? (store.board(boardID)?.openInbox ?? []).filter { $0.digestedAt == nil } : []
        let note = InboxActions.busyNote(pending, boardID: boardID, cards: store.cards(in: boardID))
        Task {
            // If T3 refuses it, put the words back so nothing typed is lost.
            let ok = await chat.send(text, images: imgs, note: note)
            if ok, !pending.isEmpty {
                store.markInboxDigested(Set(pending.map(\.id)), boardID: boardID)
            } else if !ok, chat.draft.isEmpty, chat.draftImages.isEmpty {
                chat.draft = text
                chat.draftImages = imgs
            }
        }
    }

    private func remove(_ img: ComposerImage) {
        chat.draftImages.removeAll { $0.id == img.id }
        MateAttachments.discard(img)
    }

    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        chat.draftImages += panel.urls.compactMap(MateAttachments.copy(file:))
        focusRequest += 1
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                handled = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL, MateAttachments.isImageFile(url) else { return }
                    Task { @MainActor in
                        if let img = MateAttachments.copy(file: url) { chat.draftImages.append(img) }
                    }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                handled = true
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let ns = NSImage(data: data) else { return }
                    Task { @MainActor in
                        if let img = MateAttachments.save(image: ns) { chat.draftImages.append(img) }
                    }
                }
            }
        }
        return handled
    }
}

/// The overall state of the mate's latest run, shown above the composer.
struct RunStateBar: View {
    var state: MateRunState
    var sending: Bool
    var queued = 0
    /// The button shown while the agent waits for the user.
    var answerLabel = "Answer in T3"
    var onAnswer: (() -> Void)?

    var body: some View {
        Group {
            if sending {
                row(Spinner(color: Theme.blue, size: 9), "Sending…", Theme.blue)
            } else {
                switch state {
                case .running:
                    row(Spinner(color: Theme.blue, size: 9), queued > 0 ? "Working… · \(queued) queued" : "Working…", Theme.blue)
                case .waitingForInput: 
                    HStack(spacing: 0) {
                        row(PulseDot(color: Theme.amber, size: 6), "Waiting for your answer", Theme.amber)
                        if let onAnswer {
                            Button(answerLabel, action: onAnswer)
                                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                                .padding(.trailing, 12).padding(.vertical, 4)
                        }
                    }
                    .background(Theme.amber.opacity(0.06))
                case .failed(let msg):
                    row(Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.red), "Run failed" + (msg.map { ": " + $0 } ?? ""), Theme.red)
                case .interrupted:
                    row(Image(systemName: "stop.circle").foregroundStyle(Theme.textDim), "Interrupted", Theme.textDim)
                case .done, .idle:
                    EmptyView()
                }
            }
        }
        .animation(Theme.snappy, value: state)
    }

    private func row(_ icon: some View, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            icon
            Text(text).uiFont(size: 11, weight: .medium).foregroundStyle(color).lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(color.opacity(0.06))
        .shimmer(state == .running || sending, cornerRadius: 0)
    }
}

// MARK: Thread picker

struct ThreadPicker: View {
    var board: Board
    var onPick: (T3ThreadSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var threads: [T3ThreadSummary] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeader(title: "Choose a Mate Thread", systemImage: "sailboat",
                        subtitle: "Make one of your T3 threads"
                            + (board.t3.map { " in \($0.projectTitle)" } ?? "")
                            + " this board's mate. Newest first.")
            Group {
                if loading {
                    HStack { Spinner(); Text("Loading threads…").foregroundStyle(.secondary) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    VStack(spacing: 10) {
                        Text(error).foregroundStyle(.red).multilineTextAlignment(.center)
                        Button("Retry") { Task { await load() } }
                            .buttonStyle(CardButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if threads.isEmpty {
                    Text("No threads in this project yet.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(threads) { t in
                        Button {
                            onPick(t)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).lineLimit(1)
                                    Text(t.updatedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "")
                                        .uiFont(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(t.status.rawValue).uiFont(.caption).foregroundStyle(t.status.isActive ? .blue : .secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 320)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 460)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        guard let t3 = board.t3 else {
            error = "Link the board to a T3 Code project first."
            loading = false
            return
        }
        do { threads = try await T3Client.threads(projectID: t3.projectID) } catch { self.error = error.localizedDescription }
        loading = false
    }
}

/// Picks an existing live Rex pane to attach as a Rex board's mate.
struct RexMatePicker: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board
    var onPick: (MateLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var panes: [RexImportLogic.PaneCandidate] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeader(title: "Choose a Rex Mate Pane", systemImage: "sailboat",
                        subtitle: "Attach one of your live Rex panes"
                            + (board.rex.map { " in \($0.repoTitle)" } ?? "")
                            + " as this board's mate.")
            Group {
                if loading {
                    HStack { Spinner(); Text("Inspecting Rex panes…").foregroundStyle(.secondary) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    VStack(spacing: 10) {
                        Text(error).foregroundStyle(.red).multilineTextAlignment(.center)
                        Button("Retry") { Task { await load() } }
                            .buttonStyle(CardButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if panes.isEmpty {
                    Text("No active Rex panes found. Start a session in Rex.app first.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(panes) { p in
                        let boundBoard = RexImportLogic.existingBoardName(sessionID: p.sessionID, blockID: p.blockID, in: store.data)
                        Button {
                            let agentID = "cb_\(SecureFileIO.randomHex(byteCount: 16))"
                            let link = MateLink(
                                threadID: "rex:\(p.blockID)",
                                link: nil,
                                startedAt: .now,
                                runtime: .rex,
                                rex: RexAgentRef(
                                    agentID: agentID,
                                    sessionID: p.sessionID,
                                    windowID: p.windowID,
                                    blockID: p.blockID,
                                    cli: p.inferredCLI,
                                    model: nil,
                                    worktreeKind: .none
                                )
                            )
                            onPick(link)
                            dismiss()
                        } label: {
                            HStack {
                                RexLogo(size: 14)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.displayTitle).lineLimit(1)
                                    Text("\(p.sessionLabel) · \(p.inferredCLI.displayName)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let boundBoard {
                                    Chip(text: "In use · \(boundBoard)", tint: Theme.textDim)
                                } else {
                                    Text(p.blockID).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(boundBoard != nil)
                    }
                }
            }
            .frame(height: 320)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 480)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        let client = agents.rexRuntime?.rexClient ?? RexClient()
        do {
            panes = try await RexImportLogic.discoverPanes(client: client)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}


/// A canvas drawn in the chat, under the tool call that published it. It is the live page, not a snapshot.
struct InlineCanvasCard: View {
    var board: Board
    var canvasID: String
    var openCanvas: () -> Void
    @State private var tall = false

    var body: some View {
        let title = board.boardCanvases.first { $0.id == canvasID }?.title ?? "Canvas"
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle.angled").uiFont(size: 10).foregroundStyle(Theme.indigo)
                Text(title).uiFont(size: 11.5, weight: .semibold).foregroundStyle(Theme.text).lineLimit(1)
                Spacer()
                Button { withAnimation(Theme.snappy) { tall.toggle() } } label: {
                    Image(systemName: tall ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.plain).foregroundStyle(Theme.textDim).help(tall ? "Shrink" : "Taller")
                Button("Open", action: openCanvas).buttonStyle(CardButtonStyle()).help("Open in the Canvas tab")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            MateCanvasSurface(board: board, preferredID: canvasID, showsPicker: false)
                .frame(height: tall ? 640 : 340)
        }
        .background(Theme.column, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
