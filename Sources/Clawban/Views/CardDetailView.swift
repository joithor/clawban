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
    @State private var showingDuePicker = false
    @State private var showingNotes = false
    @State private var showingStartOptions = false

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
            Button { MenuChoice.popUp(moreChoices(card, board)) } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 24, height: 22)
                    .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("More: hands-off, settle, detach, PR labels, delete…")
        }
    }

    /// Everything that isn't the chat, status, priority or due date.
    private func moreChoices(_ card: Card, _ board: Board) -> [MenuChoice] {
        var out: [MenuChoice] = []
        let id = card.id
        if let a = card.agent {
            out.append(MenuChoice(title: "Refresh status") { Task { await agents.refresh(cardID: id) } })
            if let path = a.worktreePath {
                out.append(MenuChoice(title: "Reveal worktree") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                })
            }
            if a.isSettled || !a.status.isActive {
                out.append(MenuChoice(title: a.isSettled ? "Unsettle thread" : "Settle thread") {
                    Task { settleError = await agents.setSettled(!a.isSettled, cardID: id) }
                })
            }
            if AppStore.effectiveT3(card, board)?.autoMoveCards == true {
                out.append(MenuChoice(title: "Auto-move with agent", checked: card.movesWithAgent) {
                    store.setAutoMove(!card.movesWithAgent, cardID: id)
                })
            }
            out.append(MenuChoice(title: "Detach thread") { agents.detach(cardID: id) })
        }
        out.append(MenuChoice(title: "Hands-off: the mate leaves this card alone", checked: card.isHandsOff) {
            var c = card
            c.mateHandsOff = card.isHandsOff ? nil : true
            store.updateCard(c)
        })
        if card.agent != nil || AppStore.effectiveT3(card, board) != nil {
            out.append(MenuChoice(title: "PR labels…") {
                close()
                NotificationCenter.default.post(name: .editCardPRLabels, object: id)
            })
        }
        if card.canLinkLinearIssue {
            out.append(MenuChoice(title: "Link Linear ticket…") {
                close()
                NotificationCenter.default.post(name: .linkLinearIssue, object: id)
            })
        }
        if board.isLinear, card.linearIssue == nil, card.isLocalOnly {
            out.append(MenuChoice(title: "Create Linear ticket") { store.createLinearTicket(for: id) })
        }
        out.append(MenuChoice(title: card.linear != nil ? "Delete card (archives the Linear issue)" : "Delete card") {
            close()
            store.deleteCard(id)
        })
        return out
    }

    // MARK: Agent

    @ViewBuilder
    private func agentBlock(_ card: Card, _ a: CardAgent, _ board: Board) -> some View {
        let yourTurn = board.awaitsUser(card)
        HStack(spacing: 8) {
            Button {
                T3Client.open(link: a.link)
                close()
            } label: {
                Label("Open agent chat", systemImage: "bubble.left.and.text.bubble.right.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CardButtonStyle(prominent: true))
            .keyboardShortcut(.defaultAction)
            .help("Open this card's thread in T3 Code (Return)")
            AgentPill(agent: a, awaitingUser: yourTurn)
        }
        if a.needsInput, a.waitingRequest != nil {
            // The approval, question or secret the agent waits on, answerable right here.
            ThreadRequestsView(threadID: a.threadID, link: a.link, maxHeight: 220, listMaxHeight: 460,
                               onAnswered: { Task { await agents.refresh(cardID: card.id) } })
        }
        if yourTurn {
            Text("Finished without a PR — your turn.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                .help(YourTurn.help)
        }
        if a.status == .failed {
            Label(a.failure.map { String($0.prefix(140)) } ?? T3Failures.genericMessage, systemImage: "xmark.octagon.fill")
                .font(.system(size: 11.5)).foregroundStyle(Theme.red)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        if !a.pullRequests.isEmpty { PullRequestList(pullRequests: a.pullRequests) }
        if let msg = a.lastMessage, !msg.isEmpty {
            Text(String(msg.prefix(600)))
                .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                .lineLimit(replyExpanded ? 12 : 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { replyExpanded.toggle() }
                .help("Latest reply — click to \(replyExpanded ? "collapse" : "expand")")
        }
        if let settleError {
            Text(settleError).font(.system(size: 11.5)).foregroundStyle(Theme.red).textSelection(.enabled)
        }
    }

    // MARK: Start an agent

    @ViewBuilder
    private func startBlock(_ card: Card, _ board: Board) -> some View {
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
        return Button {
            MenuChoice.popUp(board.columns.map { c in
                MenuChoice(title: c.name, image: .tinted("circle.fill", Theme.accent(for: c), pointSize: 9),
                           checked: c.id == card.columnID) {
                    if c.id != card.columnID { store.moveCard(cardID, toColumn: c.id, byUser: true) }
                }
            })
        } label: {
            HStack(spacing: 5) {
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
            HStack(spacing: 5) {
                Image(systemName: card.priority.symbol).foregroundStyle(card.priority.tint)
                Text(card.priority == .none ? "Priority" : card.priority.label)
                MenuChevron()
            }
        }
        .buttonStyle(CardButtonStyle())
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
            Button {
                setDue(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
                showingDuePicker = true
            } label: {
                Label("Due", systemImage: "calendar")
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
