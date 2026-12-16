import SwiftUI

/// The card popover: dense, and built around the one thing that's usually wanted, getting to the agent's chat.
/// Open chat is the big default button (Return); status, priority and due are chips; everything rarely used
/// (settle, detach, labels, delete…) sits in the ⋯ menu. No follow-up box: you talk to the agent in T3.
struct CardDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(LinearSync.self) private var linear
    var cardID: UUID
    @State private var extraInstructions = ""
    /// nil: the board's choice.
    @State private var useWorktree: Bool?
    @State private var useTicketPrompt = true
    @State private var fetchingTicket = false
    @State private var ticketError: String?
    @State private var replyExpanded = false
    @State private var settleError: String?
    @State private var settlingAction = false
    @State private var showingDuePicker = false
    @State private var showingNotes = false
    @State private var showingStartOptions = false
    @State private var rexRepoError: String?
    @State private var localRepos: [LocalRepo] = []
    @State private var startRuntimeOverride: AgentRuntimeKind? = nil

    static let width: CGFloat = 340

    var body: some View {
        if let card = store.card(cardID), let board = store.board(card.boardID) {
            VStack(alignment: .leading, spacing: 9) {
                header(card, board)
                if let a = card.agent { agentBlock(card, a, board) } else { startBlock(card, board) }
                chips(card, board)
                notesBlock(card)
            }
            .padding(12)
            .frame(width: Self.width)
            .onAppear { localRepos = LocalRepoDefaults.load() }
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func binding<T>(_ card: Card, _ key: WritableKeyPath<Card, T>) -> Binding<T> {
        Binding(
            get: { store.card(cardID)?[keyPath: key] ?? card[keyPath: key] },
            set: { value in
                guard var c = store.card(cardID) else { return }
                c[keyPath: key] = value
                store.updateCard(c)
            })
    }

    private func close() { store.selectedCardID = nil }

    // MARK: Header

    private func header(_ card: Card, _ board: Board) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TextField("", text: binding(card, \.title), prompt: Text("Title"), axis: .vertical)
                .labelsHidden()
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.text)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .accessibilityLabel("Card title")
            Menu {
                cardMenuItems(card, board)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 24, height: 22)
                    .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More: hands-off, settle, detach, PR labels, delete…")
            .accessibilityLabel("Card actions")
        }
    }

    @ViewBuilder
    private func cardMenuItems(_ card: Card, _ board: Board) -> some View {
        let id = card.id
        if let a = card.agent {
            Button("Refresh status") { Task { await agents.refresh(cardID: id) } }
            if let path = a.worktreePath {
                Button("Reveal worktree") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
            if a.effectiveRuntime == .rex {
                if !a.isSettled && !a.status.isActive {
                    Button("Settle pane") {
                        Task { await settleRex(cardID: id, removeWorktree: false, keepForks: false) }
                    }
                    if a.worktreePath != nil, let kind = a.rex?.worktreeKind, kind != .none {
                        Button("Settle pane & remove worktree") {
                            Task { await settleRex(cardID: id, removeWorktree: true, keepForks: false) }
                        }
                    }
                }
            } else if a.isSettled || !a.status.isActive {
                Button(a.isSettled ? "Unsettle thread" : "Settle thread") {
                    Task { settleError = await agents.setSettled(!a.isSettled, cardID: id) }
                }
            }
            if Self.boardAllowsAutoMove(card: card, board: board) {
                Toggle("Auto-move with agent", isOn: Binding(
                    get: { card.movesWithAgent },
                    set: { store.setAutoMove($0, cardID: id) }
                ))
            }
            Button(a.effectiveRuntime == .rex ? "Detach pane" : "Detach thread") { agents.detach(cardID: id) }
            Divider()
        }
        Toggle("Hands-off: the mate leaves this card alone", isOn: Binding(
            get: { card.isHandsOff },
            set: { on in
                var c = card
                c.mateHandsOff = on ? true : nil
                store.updateCard(c)
            }
        ))
        if card.agent != nil || AppStore.effectiveWorkspaceRoot(card, board) != nil {
            Button("PR labels…") {
                close()
                NotificationCenter.default.post(name: .editCardPRLabels, object: id)
            }
        }
        if card.canLinkLinearIssue {
            Button("Link Linear ticket…") {
                close()
                NotificationCenter.default.post(name: .linkLinearIssue, object: id)
            }
        }
        if board.isLinear, card.linearIssue == nil, card.isLocalOnly {
            Button("Create Linear ticket") { store.createLinearTicket(for: id) }
        }
        Divider()
        Button(card.linear != nil ? "Delete card (archives the Linear issue)" : "Delete card", role: .destructive) {
            close()
            store.deleteCard(id)
        }
    }

    static func boardAllowsAutoMove(card: Card, board: Board) -> Bool {
        let target = card.effectiveRuntime ?? board.effectiveRuntime
        if target == .rex {
            return (card.rex ?? board.rex)?.autoMoveCards == true
        }
        return AppStore.effectiveT3(card, board)?.autoMoveCards == true
    }

    static func isForkRefusalError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("keep-forks") || lower.contains("fork")
    }

    private func settleRex(cardID: UUID, removeWorktree: Bool, keepForks: Bool) async {
        settlingAction = true
        defer { settlingAction = false }
        settleError = await agents.setSettled(true, cardID: cardID, removeWorktree: removeWorktree, keepForks: keepForks)
    }

    // MARK: Agent

    @ViewBuilder
    private func agentBlock(_ card: Card, _ a: CardAgent, _ board: Board) -> some View {
        let yourTurn = board.awaitsUser(card)
        let isRex = a.effectiveRuntime == .rex
        let rexPaneGone = isRex && (a.status == .missing || a.isSettled)
        HStack(spacing: 8) {
            if !rexPaneGone {
                Button {
                    let store = store
                    Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                    close()
                } label: {
                    Label(isRex ? "Open in Rex" : "Open agent chat",
                          systemImage: isRex ? "terminal.fill" : "bubble.left.and.text.bubble.right.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .help(isRex ? "Focus this card's pane in Rex (Return)" : "Open this card's thread in T3 Code (Return)")
                .accessibilityLabel(isRex ? "Open in Rex" : "Open agent chat")
            } else {
                Spacer(minLength: 0)
            }
            AgentPill(agent: a, awaitingUser: yourTurn)
        }
        if isRex, let rex = a.rex {
            HStack(spacing: 6) {
                Chip(text: rex.cli.rawValue, mono: true)
                Chip(text: rex.blockID.count > 14 ? String(rex.blockID.prefix(14)) : rex.blockID, mono: true)
                    .help(rex.blockID)
                if let panes = rex.paneCount, panes > 1 {
                    Chip(text: "\(panes) panes", tint: Theme.amber)
                        .accessibilityLabel("\(panes) panes in this Rex window")
                }
                Spacer(minLength: 0)
                if !rexPaneGone, let updated = a.updatedAt {
                    TimelineView(.periodic(from: .now, by: 15)) { ctx in
                        let secs = Int(ctx.date.timeIntervalSince(updated))
                        Text(secs < 60 ? "Live status · updated <1m ago"
                             : "Live status · updated \(updated.formatted(.relative(presentation: .named)))")
                            .font(.system(size: 10.5)).foregroundStyle(Theme.textFaint)
                    }
                }
            }
        }
        if !isRex, a.needsInput, a.waitingRequest != nil {
            // The approval, question or secret the T3 agent waits on, answerable right here.
            ThreadRequestsView(threadID: a.threadID, link: a.link, maxHeight: 220, listMaxHeight: 460,
                               onAnswered: { Task { await agents.refresh(cardID: card.id) } })
        }
        if isRex, a.needsInput {
            HStack(spacing: 8) {
                Label(a.waitingRequest ?? "Waiting for your input in Rex", systemImage: "hand.raised.fill")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Open in Rex") {
                    let store = store
                    Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                    close()
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .accessibilityLabel("Open waiting agent in Rex")
            }
            .padding(8)
            .background(Theme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35), lineWidth: 0.75))
        }
        if yourTurn {
            Text("Finished without a PR — your turn.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                .help(YourTurn.help)
        }
        if a.status == .failed || (isRex && a.status == .missing) {
            VStack(alignment: .leading, spacing: 6) {
                Label(a.status == .missing ? "Rex pane no longer exists."
                      : (a.failure ?? T3Failures.genericMessage),
                      systemImage: "xmark.octagon.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.red)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if isRex {
                    FlowLayout(spacing: 6) {
                        if let wt = a.worktreePath, !wt.isEmpty {
                            Button("Open Worktree") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: wt))
                            }
                            .buttonStyle(CardButtonStyle())
                            .accessibilityLabel("Open Rex worktree in Finder")
                        }
                        Button("Detach pane") { agents.detach(cardID: card.id) }
                            .buttonStyle(CardButtonStyle())
                        if (card.rex ?? board.rex) != nil {
                            Button("Restart in Rex") {
                                Task { await agents.startAgent(cardID: card.id) }
                            }
                            .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                        }
                    }
                }
            }
        }
        if !a.pullRequests.isEmpty { PullRequestList(pullRequests: a.pullRequests) }
        if let msg = a.lastMessage, !msg.isEmpty {
            Button { replyExpanded.toggle() } label: {
                Text(String(msg.prefix(600)))
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                    .lineLimit(replyExpanded ? 12 : 3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Latest reply — click to \(replyExpanded ? "collapse" : "expand")")
            .accessibilityLabel("Latest agent reply")
            .accessibilityHint("Click to \(replyExpanded ? "collapse" : "expand")")
        }
        if let settleError {
            VStack(alignment: .leading, spacing: 6) {
                Text(settleError).font(.system(size: 11.5)).foregroundStyle(Theme.red).textSelection(.enabled)
                if isRex {
                    let isMultiPane = (a.rex?.paneCount ?? 1) > 1
                    FlowLayout(spacing: 6) {
                        if Self.isForkRefusalError(settleError) {
                            Button("Delete with --keep-forks") {
                                Task { await settleRex(cardID: card.id, removeWorktree: true, keepForks: true) }
                            }
                            .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                            .disabled(settlingAction)
                        }
                        if !isMultiPane, a.worktreePath != nil, let kind = a.rex?.worktreeKind, kind != .none {
                            Button("Retry worktree removal") {
                                Task { await settleRex(cardID: card.id, removeWorktree: true, keepForks: false) }
                            }
                            .buttonStyle(CardButtonStyle())
                            .disabled(settlingAction)
                            Button("Settle pane only") {
                                Task { await settleRex(cardID: card.id, removeWorktree: false, keepForks: false) }
                            }
                            .buttonStyle(CardButtonStyle())
                            .disabled(settlingAction)
                        }
                        Button("Detach anyway") {
                            agents.detach(cardID: card.id)
                            self.settleError = nil
                        }
                        .buttonStyle(CardButtonStyle())
                        .disabled(settlingAction)
                    }
                }
            }
        }
    }

    // MARK: Start an agent

    @ViewBuilder
    private func startBlock(_ card: Card, _ board: Board) -> some View {
        let canPickRuntime = RuntimeRegistry.rexEnabled() && T3Client.isInstalled
            && !board.hasAgentWorkspace && card.rex == nil && card.t3 == nil
        let runtime = card.rex != nil ? .rex
            : (card.t3 != nil ? .t3
               : (canPickRuntime ? (startRuntimeOverride ?? RuntimeRegistry.interactiveRuntime(for: board))
                  : RuntimeRegistry.interactiveRuntime(for: board)))
        if canPickRuntime {
            Picker("Runtime", selection: Binding(
                get: { runtime },
                set: { startRuntimeOverride = $0 }
            )) {
                Text("Rex").tag(AgentRuntimeKind.rex)
                Text("T3 Code").tag(AgentRuntimeKind.t3)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .accessibilityLabel("Agent runtime")
        }
        if runtime == .rex {
            rexStartBlock(card, board)
        } else {
            t3StartBlock(card, board)
        }
    }

    @ViewBuilder
    private func rexStartBlock(_ card: Card, _ board: Board) -> some View {
        let rex = card.rex ?? board.rex
        let ticket = card.linearIssue
        let fromTicket = ticket != nil && useTicketPrompt
        if rex == nil {
            HStack(spacing: 6) {
                Menu {
                    if localRepos.isEmpty {
                        Text("No registered local repositories")
                    } else {
                        ForEach(localRepos) { repo in
                            Button("\(repo.title) — \(T3ProjectPicker.abbreviate(repo.repoPath))") {
                                set(\.rex, RexWorkspaceLink(repoPath: repo.repoPath, repoTitle: repo.title,
                                                            baseBranch: repo.defaultBranch, useClove: repo.isCloveInitialized))
                            }
                        }
                    }
                    Divider()
                    Button("Choose folder…") { pickRexFolderForCard() }
                } label: {
                    HStack(spacing: 6) {
                        RexLogo(size: 13)
                        Text("Choose a Rex repo…").foregroundStyle(Theme.amber)
                        MenuChevron()
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.75))
                .fixedSize()
                .accessibilityLabel("Choose Rex repository for card")
            }
        }
        if let rexRepoError {
            Text(rexRepoError).font(.system(size: 11)).foregroundStyle(Theme.red)
        }
        if fetchingTicket || agents.startingCardIDs.contains(card.id) {
            HStack(spacing: 6) {
                Spinner(color: Theme.indigo)
                Text(fetchingTicket ? "Fetching \(ticket?.identifier ?? "the ticket")…" : "Starting Rex pane…")
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
            }
        } else {
            HStack(spacing: 8) {
                Button {
                    if fromTicket, let ticket { startFromTicket(card.id, ticket) } else {
                        let extra = extraInstructions
                        Task { await agents.startAgent(cardID: card.id, extraInstructions: extra, useWorktree: useWorktree) }
                    }
                } label: {
                    Label("Start in Rex", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .disabled(rex == nil || (fromTicket && linear.client == nil))
                .help(rex == nil ? "Pick a local git repository first."
                      : fromTicket && linear.client == nil ? "Connect Linear in Settings to fetch the ticket."
                      : fromTicket ? "Starts a Rex pane with the Linear ticket as the prompt." : "Starts a Rex pane with the card as the prompt.")
                .accessibilityLabel("Start agent in Rex")
                Button { showingStartOptions.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(CardButtonStyle())
                .help("Start options")
                .accessibilityLabel("Start options")
            }
        }
        if showingStartOptions {
            TextField("Extra instructions (optional)", text: $extraInstructions, axis: .vertical)
                .lineLimit(1...4)
                .panelField()
            Toggle("New worktree off \(rex?.baseBranch ?? "main")",
                   isOn: Binding(get: { useWorktree ?? rex?.usesWorktrees ?? true }, set: { useWorktree = $0 }))
                .toggleStyle(.checkbox).font(.system(size: 12))
            if ticket != nil {
                Toggle("Linear ticket as the prompt", isOn: $useTicketPrompt)
                    .toggleStyle(.checkbox).font(.system(size: 12)).disabled(fetchingTicket)
            }
        }
        if let ticketError {
            Label(ticketError, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private func pickRexFolderForCard() {
        rexRepoError = nil
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Repository"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        Task {
            let cloveRepos = await LocalRepoDefaults.cloveInitializedRepos()
            let res: Result<LocalRepo, Error> = await Task.detached {
                Result { try LocalRepoDefaults.register(folderPath: path, cloveRepos: cloveRepos) }
            }.value
            switch res {
            case .success(let repo):
                localRepos = LocalRepoDefaults.load()
                set(\.rex, RexWorkspaceLink(repoPath: repo.repoPath, repoTitle: repo.title,
                                            baseBranch: repo.defaultBranch, useClove: repo.isCloveInitialized))
            case .failure(let err):
                rexRepoError = err.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func t3StartBlock(_ card: Card, _ board: Board) -> some View {
        let t3 = AppStore.effectiveT3(card, board)
        if t3 == nil && !T3Client.isInstalled {
            Text("T3 Code isn't installed (~/.t3/bin/t3).").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
        } else {
            let ticket = card.linearIssue
            let fromTicket = ticket != nil && useTicketPrompt
            if t3 == nil {
                T3ProjectPicker(selected: t3) { set(\.t3, T3Link.link(for: $0, board: board.t3)) }
            }
            if fetchingTicket || agents.startingCardIDs.contains(card.id) {
                HStack(spacing: 6) {
                    Spinner(color: Theme.indigo)
                    Text(fetchingTicket ? "Fetching \(ticket?.identifier ?? "the ticket")…" : "Starting thread…")
                        .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        if fromTicket, let ticket { startFromTicket(card.id, ticket) } else {
                            let extra = extraInstructions
                            Task { await agents.startAgent(cardID: card.id, extraInstructions: extra, useWorktree: useWorktree) }
                        }
                    } label: {
                        Label("Start agent", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CardButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(t3 == nil || (fromTicket && linear.client == nil))
                    .help(t3 == nil ? "Pick a T3 Code project first."
                          : fromTicket && linear.client == nil ? "Connect Linear in Settings to fetch the ticket."
                          : fromTicket ? "Starts a thread with the Linear ticket as the prompt." : "Starts a thread with the card as the prompt.")
                    Button { showingStartOptions.toggle() } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(CardButtonStyle())
                    .help("Start options")
                }
            }
            if showingStartOptions {
                TextField("Extra instructions (optional)", text: $extraInstructions, axis: .vertical)
                    .lineLimit(1...4)
                    .panelField()
                Toggle("New worktree off \(t3?.baseBranch ?? "main")",
                       isOn: Binding(get: { useWorktree ?? t3?.usesWorktrees ?? true }, set: { useWorktree = $0 }))
                    .toggleStyle(.checkbox).font(.system(size: 12))
                if ticket != nil {
                    Toggle("Linear ticket as the prompt", isOn: $useTicketPrompt)
                        .toggleStyle(.checkbox).font(.system(size: 12)).disabled(fetchingTicket)
                }
            }
            if let ticketError {
                Label(ticketError, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    /// Fetches the ticket (with comments) and starts the agent with it as the prompt. A failed fetch starts nothing.
    private func startFromTicket(_ cardID: UUID, _ ticket: CardLinear) {
        guard let client = linear.client else {
            ticketError = "Connect Linear in Settings to fetch the ticket."
            return
        }
        let extra = extraInstructions
        let worktree = useWorktree
        fetchingTicket = true
        ticketError = nil
        Task {
            do {
                let issue = try await client.issue(idOrIdentifier: ticket.issueID, comments: true)
                fetchingTicket = false
                await agents.startAgent(cardID: cardID, extraInstructions: extra, useWorktree: worktree,
                                        promptOverride: AgentMonitor.ticketPrompt(issue, extra: extra, board: store.card(cardID).flatMap { store.board($0.boardID) }))
            } catch {
                fetchingTicket = false
                ticketError = "Couldn't fetch \(ticket.identifier): \(error.localizedDescription)"
            }
        }
    }

    // MARK: Chips

    // Status, priority and due are themed buttons, not Picker/DatePicker: native controls were slow to build.
    // The menus and the calendar are built on click.

    private func chips(_ card: Card, _ board: Board) -> some View {
        FlowLayout(spacing: 6) {
            statusPicker(card, board)
            priorityPicker(card)
            dueControl(card)
            if let l = card.linearIssue {
                Button { LinearOpener.open(url: l.url, identifier: l.identifier) } label: {
                    Chip(text: l.identifier, tint: Theme.indigo, mono: true, symbol: "arrow.up.right")
                }
                .buttonStyle(.plain)
                .help(card.linear == nil ? "Open the ticket. Not synced: edits here stay on this board." : "Open the ticket")
            }
        }
    }

    private func statusPicker(_ card: Card, _ board: Board) -> some View {
        let col = board.columns.first { $0.id == card.columnID }
        return Menu {
            ForEach(board.columns) { c in
                Button {
                    if c.id != card.columnID { store.moveCard(cardID, toColumn: c.id, byUser: true) }
                } label: {
                    if c.id == card.columnID {
                        Label(c.name, systemImage: "checkmark")
                    } else {
                        Text(c.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(col.map(Theme.accent(for:)) ?? Theme.textFaint).frame(width: 7, height: 7)
                Text(col?.name ?? "None")
                MenuChevron()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.text)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.75))
        .fixedSize()
        .accessibilityLabel("Card column")
        .accessibilityValue(col?.name ?? "None")
    }

    private func priorityPicker(_ card: Card) -> some View {
        Menu {
            ForEach(Priority.allCases) { p in
                Button { set(\.priority, p) } label: {
                    if p == card.priority {
                        Label(p.label, systemImage: "checkmark")
                    } else {
                        Label(p.label, systemImage: p.symbol)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: card.priority.symbol).foregroundStyle(card.priority.tint)
                Text(card.priority == .none ? "Priority" : card.priority.label)
                MenuChevron()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.text)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.75))
        .fixedSize()
        .accessibilityLabel("Card priority")
        .accessibilityValue(card.priority.label)
    }

    @ViewBuilder
    private func dueControl(_ card: Card) -> some View {
        if let due = card.dueDate {
            HStack(spacing: 4) {
                Button { showingDuePicker = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "calendar")
                        Text(DueFormat.text(due))
                    }
                }
                .buttonStyle(CardButtonStyle(tint: DueFormat.isOverdue(due) ? Theme.red : nil))
                .accessibilityLabel("Due date")
                .accessibilityValue(DueFormat.text(due))
                .popover(isPresented: $showingDuePicker, arrowEdge: .bottom) {
                    DatePicker("Due", selection: Binding(
                        get: { store.card(cardID)?.dueDate ?? .now },
                        set: { set(\.dueDate, $0) }),
                        displayedComponents: .date)
                        .labelsHidden()
                        .datePickerStyle(.graphical)
                        .padding(10)
                }
                Button { setDue(nil) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textFaint)
                }
                .buttonStyle(.plain)
                .help("Remove due date")
                .accessibilityLabel("Remove due date")
            }
        } else {
            Button {
                setDue(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
                showingDuePicker = true
            } label: {
                Label("Due", systemImage: "calendar")
            }
            .buttonStyle(CardButtonStyle())
            .accessibilityLabel("Set due date")
        }
    }

    private func set<T>(_ key: WritableKeyPath<Card, T>, _ value: T) {
        guard var c = store.card(cardID) else { return }
        c[keyPath: key] = value
        store.updateCard(c)
    }

    private func setDue(_ date: Date?) {
        guard var c = store.card(cardID) else { return }
        c.dueDate = date
        store.updateCard(c)
    }

    // MARK: Notes

    /// Collapsed to a line by default; the card's notes are the agent's brief, rarely edited here.
    private func notesBlock(_ card: Card) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(Theme.snappy) { showingNotes.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(showingNotes ? 90 : 0))
                    Text("Notes").font(.system(size: 11, weight: .medium))
                    if !showingNotes {
                        Text(card.notes.isEmpty ? "none" : card.notes.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11)).lineLimit(1).foregroundStyle(Theme.textFaint)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.textDim)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showingNotes {
                NotesField(text: binding(card, \.notes))
                    .frame(maxHeight: 260)
            }
        }
    }
}

/// Notes show as plain Text until clicked, then swap to an editor. Building an NSTextView and
/// measuring long notes was the priciest part of opening the panel; Text is nearly free, and long
/// notes only typeset their head until "Show all".
struct NotesField: View {
    @Binding var text: String
    @State private var editing = false
    @State private var expanded = false
    @FocusState private var focused: Bool

    private static let previewChars = 1200
    private static let previewLines = 14

    private var isLong: Bool {
        text.count > Self.previewChars || text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } >= Self.previewLines
    }

    var body: some View {
        if editing {
            GrowingTextEditor(text: $text, minHeight: 64, focused: $focused)
                .onAppear { DispatchQueue.main.async { focused = true } }
                .onChange(of: focused) { _, isFocused in if !isFocused { editing = false } }
        } else {
            let long = !expanded && isLong
            VStack(alignment: .leading, spacing: 6) {
                Text(text.isEmpty ? "Add notes…" : (long ? String(text.prefix(Self.previewChars)) : text))
                    .font(.body)
                    .foregroundStyle(text.isEmpty ? Theme.textFaint : Theme.text)
                    .lineLimit(long ? Self.previewLines : nil)
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture { editing = true }
                    .pointerStyle(.horizontalText)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Edit notes")
                if long {
                    Button("Show all") { expanded = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.blue)
                        .padding(.leading, 5)
                }
            }
        }
    }
}

/// A TextEditor that grows with its text instead of scrolling inside the panel, so the panel has
/// a single scroll bar. A hidden Text with the same font sets the height.
struct GrowingTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 80
    var focused: FocusState<Bool>.Binding

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(text.isEmpty ? " " : text + "\n")
                .font(.body)
                .padding(.horizontal, 5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hidden()
            TextEditor(text: $text)
                .font(.body)
                .focused(focused)
                .scrollContentBackground(.hidden)
                .scrollDisabled(true)
                .scrollIndicators(.never)
        }
        .frame(minHeight: minHeight, alignment: .topLeading)
    }
}

/// Lays chips out left to right, wrapping onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.width, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(subviews, width: bounds.width)
        for (i, p) in rows.origins.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], width: CGFloat, height: CGFloat) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (origins, maxX, y + rowHeight)
    }
}
