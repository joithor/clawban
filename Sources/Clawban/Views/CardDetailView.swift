import SwiftUI

/// The card panel's content. Plain stacks of rounded sections instead of a grouped Form: a Form on
/// macOS is table-backed and costs several frames to build, which is what made opening feel slow.
struct CardDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(LinearSync.self) private var linear
    var cardID: UUID
    @State private var extraInstructions = ""
    @State private var useWorktree = true
    @State private var useTicketPrompt = true
    @State private var fetchingTicket = false
    @State private var ticketError: String?
    @State private var followUp = ""
    @State private var sending = false
    @State private var replyExpanded = false
    @State private var settling = false
    @State private var settleError: String?
    @State private var showingDuePicker = false
    @State private var linkTarget: LinkTarget?
    @State private var prLabelsTarget: PRLabelsTarget?
    @FocusState private var followUpFocused: Bool

    var body: some View {
        if let card = store.card(cardID), let board = store.board(card.boardID) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    header(card)
                    PanelSection {
                        PanelRow(label: "Status") { statusPicker(card, board) }
                        PanelRow(label: "Priority") { priorityPicker(card) }
                        PanelRow(label: "Due") { dueControl(card) }
                        if !card.labels.isEmpty {
                            PanelRow(label: "Labels") {
                                FlowLayout(spacing: 5) {
                                    ForEach(card.labels, id: \.self) { Chip(text: $0) }
                                }
                            }
                        }
                    }
                    PanelSection {
                        Toggle(isOn: binding(card, \.isHandsOffBinding)) {
                            Label("Master hands-off — I'll handle this one", systemImage: "hand.raised.fill")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .toggleStyle(.switch)
                        Text("The board's master won't edit, start, message or read this card's agent, and gets no updates about it. You get macOS notifications instead.")
                            .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    PanelSection(title: "Notes") {
                        NotesField(text: binding(card, \.notes))
                    }
                    if board.isLinear || card.linearIssue != nil || card.canLinkLinearIssue { linearSection(card, board) }
                    agentSection(card, board)
                    deleteButton(card)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 18)
            }
            .scrollIndicators(.automatic)
        } else {
            // Shown for a frame or two when the card is deleted while the panel slides away.
            Color.clear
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

    // MARK: Header

    private func header(_ card: Card) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TextField("", text: binding(card, \.title), prompt: Text("Title"), axis: .vertical)
                .labelsHidden()
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.leading)
                .lineLimit(1...4)
            Button { store.selectedCardID = nil } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 2)
    }

    // MARK: Fields

    // Status, priority and due are themed buttons, not Picker/DatePicker: each native control cost
    // 4–7 ms to build, which alone blew the frame budget. Menus and the calendar are built on click.

    private func statusPicker(_ card: Card, _ board: Board) -> some View {
        let col = board.columns.first { $0.id == card.columnID }
        return Button {
            MenuChoice.popUp(board.columns.map { c in
                MenuChoice(title: c.name, image: .tinted("circle.fill", Theme.accent(for: c), pointSize: 9),
                           checked: c.id == card.columnID) {
                    if c.id != card.columnID { store.moveCard(cardID, toColumn: c.id, byUser: true) }
                }
            })
        } label: {
            HStack(spacing: 6) {
                Circle().fill(col.map(Theme.accent(for:)) ?? Theme.textFaint).frame(width: 7, height: 7)
                Text(col?.name ?? "None")
                MenuChevron()
            }
        }
        .buttonStyle(CardButtonStyle())
    }

    private func priorityPicker(_ card: Card) -> some View {
        Button {
            MenuChoice.popUp(Priority.allCases.map { p in
                MenuChoice(title: p.label, image: .tinted(p.symbol, p.tint), checked: p == card.priority) { set(\.priority, p) }
            })
        } label: {
            HStack(spacing: 6) {
                Image(systemName: card.priority.symbol).foregroundStyle(card.priority.tint)
                Text(card.priority.label)
                MenuChevron()
            }
        }
        .buttonStyle(CardButtonStyle())
    }

    @ViewBuilder
    private func dueControl(_ card: Card) -> some View {
        if let due = card.dueDate {
            HStack(spacing: 6) {
                Button { showingDuePicker = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                        Text(DueFormat.text(due))
                    }
                }
                .buttonStyle(CardButtonStyle(tint: DueFormat.isOverdue(due) ? Theme.red : nil))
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
            }
        } else {
            Button("Add due date") {
                setDue(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
                showingDuePicker = true
            }
            .buttonStyle(CardButtonStyle())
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

    // MARK: Linear

    private func linearSection(_ card: Card, _ board: Board) -> some View {
        PanelSection(title: "Linear") {
            if let l = card.linearIssue {
                PanelRow(label: "Issue") {
                    if URL(string: l.url) != nil {
                        Button { LinearOpener.open(url: l.url, identifier: l.identifier) } label: {
                            Chip(text: l.identifier, tint: Theme.indigo, mono: true, symbol: "arrow.up.right")
                        }
                        .buttonStyle(.plain)
                    } else {
                        Chip(text: l.identifier, mono: true)
                    }
                }
                if card.linear == nil {
                    Label("Not synced: edits here stay on this board and never reach Linear", systemImage: "square.and.arrow.down")
                        .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                } else if card.dirty {
                    Label("Local changes waiting to sync", systemImage: "icloud.and.arrow.up")
                        .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                }
            } else if !board.isLinear {
                linkTicketButton(card, help: "Attach a Linear ticket to this card for reference, or move the card to "
                                 + "the Linear board that syncs the ticket. Nothing is sent to Linear.")
            } else if card.isLocalOnly {
                Label("Local only: not synced to Linear", systemImage: "icloud.slash")
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                HStack(spacing: 8) {
                    Button { store.createLinearTicket(for: card.id) } label: {
                        Label("Create Linear Ticket", systemImage: "icloud.and.arrow.up")
                    }
                    .buttonStyle(CardButtonStyle())
                    .help("Create a Linear issue for this card on the next sync. It then syncs like the board's other cards.")
                    linkTicketButton(card)
                }
            } else {
                Label("Will be created in Linear on the next sync", systemImage: "icloud.and.arrow.up")
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                linkTicketButton(card)
            }
        }
        .sheet(item: $linkTarget) { target in LinkLinearIssueSheet(cardID: target.cardID) }
    }

    private func linkTicketButton(_ card: Card,
                                  help: String = "Link this card to an existing Linear ticket instead. Nothing is sent to Linear.") -> some View {
        Button { linkTarget = LinkTarget(cardID: card.id) } label: {
            Label("Link Linear Ticket…", systemImage: "link")
        }
        .buttonStyle(CardButtonStyle())
        .disabled(card.pendingArchive)
        .help(help)
    }

    // MARK: Agent

    private func agentSection(_ card: Card, _ board: Board) -> some View {
        PanelSection(title: "Agent · T3 Code") {
            if let a = card.agent {
                runningAgent(card, a, yourTurn: board.awaitsUser(card))
                autoMoveRow(card, board)
            } else if AppStore.effectiveT3(card, board) == nil && !T3Client.isInstalled {
                Text("T3 Code's CLI isn't installed (~/.t3/bin/t3). Open T3 Code once to install it.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
            } else {
                startAgent(card, board)
            }
            if card.agent != nil || AppStore.effectiveT3(card, board) != nil { prLabelsRow(card, board) }
        }
    }

    /// "Auto-move with agent": off keeps the card where the user puts it. A move out of Done turns it off.
    @ViewBuilder
    private func autoMoveRow(_ card: Card, _ board: Board) -> some View {
        let boardMoves = AppStore.effectiveT3(card, board)?.autoMoveCards == true
        Toggle(isOn: Binding(get: { store.card(cardID)?.movesWithAgent ?? card.movesWithAgent },
                             set: { store.setAutoMove($0, cardID: cardID) })) {
            Label("Auto-move with agent", systemImage: "arrow.right.circle")
                .font(.system(size: 12, weight: .medium))
        }
        .toggleStyle(.switch)
        .disabled(!boardMoves)
        .help(boardMoves ? "Move this card to In Progress, In Review and Done as its agent works."
                         : "The board's \"Move cards as agents progress\" is off.")
        if boardMoves && !card.movesWithAgent {
            Text(card.autoMoveOffByMove == true ? "Auto-move off — this card was reopened out of Done, so it goes back only by hand."
                                                : "Auto-move off — this card stays where you put it.")
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let m = card.lastMove {
            Text("Last moved \(m.from) → \(m.to) by \(m.by), \(m.at.formatted(.relative(presentation: .named))).")
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    /// The labels this card's PRs get (its own, else the board's), with "Edit…" opening "PR Labels…".
    private func prLabelsRow(_ card: Card, _ board: Board) -> some View {
        let labels = card.agentPRLabels(on: board)
        let own = card.prLabelOverride != nil || card.prLabels?.isEmpty == false
        return PanelRow(label: "PR labels") {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(labels.isEmpty ? "None" : PRLabelLogic.format(labels))
                        .font(.system(size: 12)).foregroundStyle(labels.isEmpty ? Theme.textFaint : Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(own ? "This card's own" : "From the board")
                        .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                }
                Spacer(minLength: 0)
                Button("Edit…") { prLabelsTarget = PRLabelsTarget(cardID: card.id) }
                    .buttonStyle(CardButtonStyle())
                    .help("Choose this card's PR labels, replacing or removing the board's")
            }
        }
        .sheet(item: $prLabelsTarget) { target in CardPRLabelsSheet(cardID: target.cardID) }
    }

    @ViewBuilder
    private func runningAgent(_ card: Card, _ a: CardAgent, yourTurn: Bool) -> some View {
        PanelRow(label: "Status") { AgentPill(agent: a, awaitingUser: yourTurn) }
        if yourTurn {
            Text("The agent finished without a PR. Reply below, or settle the thread if you're done with it.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                .help(YourTurn.help)
        }
        if a.status == .failed { failureBox(a) }
        if let branch = a.branch {
            PanelRow(label: "Branch") {
                Text(branch).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Theme.text)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            }
        }
        if !a.pullRequests.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(a.pullRequests.count == 1 ? "Pull request" : "Pull requests (\(a.pullRequests.count))")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textFaint)
                PullRequestList(pullRequests: a.pullRequests)
            }
        }
        if let msg = a.lastMessage, !msg.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Latest reply").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textFaint)
                // Only the head of a long reply is typeset until expanded (8 lines never need more).
                Text(replyExpanded ? msg : String(msg.prefix(800)))
                    .font(.callout).foregroundStyle(Theme.text).textSelection(.enabled)
                    .lineLimit(replyExpanded ? nil : 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if msg.count > 400 || msg.filter({ $0 == "\n" }).count > 7 {
                    Button(replyExpanded ? "Show less" : "Show more") { replyExpanded.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.blue)
                }
            }
            .padding(10)
            .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 8))
        }
        HStack(spacing: 6) {
            Button("Open in T3 Code") { T3Client.open(link: a.link) }
                .buttonStyle(CardButtonStyle(prominent: true))
            if let path = a.worktreePath {
                Button("Reveal Worktree") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                .buttonStyle(CardButtonStyle())
            }
            Spacer()
            Button { Task { await agents.refresh(cardID: card.id) } } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(CardButtonStyle())
            .help("Refresh status")
        }
        HStack(alignment: .bottom, spacing: 6) {
            TextField("Send a follow-up to the agent…", text: $followUp, axis: .vertical)
                .lineLimit(1...5)
                .focused($followUpFocused)
                .disabled(sending)
                .onSubmit(sendFollowUp)
                .panelField(focused: followUpFocused)
            Button("Send", action: sendFollowUp)
                .buttonStyle(CardButtonStyle(prominent: true))
                .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
        }
        HStack(spacing: 6) {
            Button(a.isSettled ? "Unsettle Thread" : "Settle Thread") { settle(card.id, !a.isSettled) }
                .buttonStyle(CardButtonStyle(tint: a.isSettled ? nil : Theme.green))
                .disabled(settling || (!a.isSettled && a.status.isActive))
                .help(a.isSettled ? "Bring the thread back into T3's active list."
                                  : "Mark the thread done in T3 Code (it moves out of the active list).")
            if settling { Spinner(size: 10) }
            Spacer()
            Button("Detach Thread") { agents.detach(cardID: card.id) }
                .buttonStyle(CardButtonStyle(tint: Theme.red))
                .help("Forget this thread here. The thread stays in T3 Code.")
        }
        if let settleError {
            Text(settleError).font(.system(size: 11.5)).foregroundStyle(Theme.red).textSelection(.enabled)
        }
    }

    /// T3's full error for a failed run, when it failed, and what to do (Retry happens in T3).
    private func failureBox(_ a: CardAgent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Agent failed\(a.failedAt.map { " " + $0.formatted(.relative(presentation: .named)) } ?? "")",
                  systemImage: "xmark.octagon.fill")
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.red)
            Text(a.failure ?? T3Failures.genericMessage)
                .font(.system(size: 11.5)).foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(T3Failures.suggestedFix(a.failure, branch: a.branch))
                .font(.system(size: 11)).foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.red.opacity(0.4), lineWidth: 1) }
    }

    private func settle(_ cardID: UUID, _ on: Bool) {
        settling = true
        settleError = nil
        Task {
            settleError = await agents.setSettled(on, cardID: cardID)
            settling = false
        }
    }

    @ViewBuilder
    private func startAgent(_ card: Card, _ board: Board) -> some View {
        let t3 = AppStore.effectiveT3(card, board)
        PanelRow(label: "Project") {
            T3ProjectPicker(selected: t3) { set(\.t3, T3Link.link(for: $0, board: board.t3)) }
        }
        TextField("Extra instructions (optional)", text: $extraInstructions, axis: .vertical)
            .lineLimit(2...6)
            .panelField()
        Toggle("Work in a new worktree off \(t3?.baseBranch ?? "main")", isOn: $useWorktree)
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
        let ticket = card.linearIssue
        if ticket != nil {
            Toggle("Use the Linear ticket as the prompt (fetches the latest)", isOn: $useTicketPrompt)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .disabled(fetchingTicket)
        }
        let fromTicket = ticket != nil && useTicketPrompt
        if fetchingTicket {
            HStack(spacing: 6) {
                Spinner(color: Theme.indigo)
                Text("Fetching \(ticket?.identifier ?? "the ticket")…").font(.system(size: 12)).foregroundStyle(Theme.textDim)
            }
        } else if agents.startingCardIDs.contains(card.id) {
            HStack(spacing: 6) { Spinner(); Text("Starting thread…").font(.system(size: 12)).foregroundStyle(Theme.textDim) }
        } else {
            Button {
                if fromTicket, let ticket { startFromTicket(card.id, ticket) } else {
                    let extra = extraInstructions
                    Task { await agents.startAgent(cardID: card.id, extraInstructions: extra, useWorktree: useWorktree) }
                }
            } label: {
                Label("Start Agent", systemImage: "play.fill")
            }
            .buttonStyle(CardButtonStyle(prominent: true))
            .disabled(t3 == nil || (fromTicket && linear.client == nil))
            .help(t3 == nil ? "Pick a T3 Code project first."
                  : fromTicket && linear.client == nil ? "Add a Linear API key in Settings to fetch the ticket." : "")
        }
        if let ticketError {
            Label(ticketError, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        Text(fromTicket
             ? "Starts a T3 Code thread with the Linear ticket (description and latest comments) as the prompt. The card follows the thread: In Progress while it runs, In Review when a PR opens, Done when it merges."
             : "Starts a T3 Code thread with the card's title and notes as the prompt. The card follows the thread: In Progress while it runs, In Review when a PR opens, Done when it merges.")
            .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Fetches the ticket (with comments) and starts the agent with it as the prompt. A failed fetch starts nothing.
    private func startFromTicket(_ cardID: UUID, _ ticket: CardLinear) {
        guard let client = linear.client else {
            ticketError = "Add a Linear API key in Settings to fetch the ticket."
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

    private func sendFollowUp() {
        let text = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sending = true
        Task {
            await agents.send(cardID: cardID, message: text)
            followUp = ""
            sending = false
        }
    }

    // MARK: Delete

    private func deleteButton(_ card: Card) -> some View {
        Button(role: .destructive) { store.deleteCard(card.id) } label: {
            Label(card.linear != nil ? "Delete Card (archives the Linear issue)" : "Delete Card", systemImage: "trash")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(CardButtonStyle(tint: Theme.red))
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
