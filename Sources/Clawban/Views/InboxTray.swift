import SwiftUI

/// A card whose agent is blocked on the user: an approval, a question or a secret. Shown at the top of the inbox.
struct WaitingAgent: Equatable, Identifiable {
    var id: UUID { cardID }
    var cardID: UUID
    var cardTitle: String
    var threadID: String
    var link: String?
    var kind: T3RequestKind?
    var title: String
    var since: Date?
    var runtime: AgentRuntimeKind = .t3
    var rex: RexAgentRef? = nil

    /// The board's cards whose agents wait on a request for the user, longest waiting first.
    static func on(_ cards: [Card]) -> [WaitingAgent] {
        cards.compactMap { c -> WaitingAgent? in
            guard let a = c.agent, a.needsInput, !a.isSettled else { return nil }
            let runtime = a.effectiveRuntime
            if runtime == .rex {
                let title = a.waitingRequest ?? "Waiting for your input in Rex"
                return WaitingAgent(cardID: c.id, cardTitle: MateNotifications.cardLabel(c), threadID: a.threadID,
                                    link: a.link, kind: a.waitingKind, title: title, since: a.updatedAt,
                                    runtime: .rex, rex: a.rex)
            }
            guard let title = a.waitingRequest else { return nil }
            return WaitingAgent(cardID: c.id, cardTitle: MateNotifications.cardLabel(c), threadID: a.threadID,
                                link: a.link, kind: a.waitingKind, title: title, since: a.updatedAt,
                                runtime: .t3, rex: nil)
        }
        .sorted { ($0.since ?? .distantPast) < ($1.since ?? .distantPast) }
    }
}

/// The board inbox in the mate panel: a slim bar above the composer that opens into the agents waiting on the user
/// (each answerable right there) and the open items the minion brought, each with its options, a reply field,
/// Dismiss and "Discuss with mate".
/// It takes plain values (not the board), so a chat poll that redraws the conversation doesn't redraw the tray.
struct InboxTray: View, Equatable {
    var boardID: UUID
    var open: [InboxItem]
    var resolved: [InboxItem]
    /// Agents on the board blocked on the user's approval, answer or secret.
    var waiting: [WaitingAgent] = []
    /// The most the expanded list may take.
    var maxHeight: CGFloat

    @Environment(AppStore.self) private var store
    @State private var expanded = false
    @State private var showResolved = false
    @State private var contentHeight: CGFloat = 0

    nonisolated static func == (a: InboxTray, b: InboxTray) -> Bool {
        a.boardID == b.boardID && a.open == b.open && a.resolved == b.resolved && a.maxHeight == b.maxHeight
            && a.waiting == b.waiting
    }

    // MARK: Pure logic

    /// Open items, newest first.
    static func sorted(_ items: [InboxItem]) -> [InboxItem] {
        items.filter(\.isOpen).sorted {
            if $0.isHeld != $1.isHeld { return !$0.isHeld }   // the mate's items last
            return $0.createdAt > $1.createdAt
        }
    }

    /// How many open items need the user, and how many are FYIs.
    static func split(_ items: [InboxItem]) -> (needYou: Int, fyi: Int) {
        let open = items.filter { $0.isOpen && !$0.isHeld }
        let need = open.filter { $0.kind.needsUser }.count
        return (need, open.count - need)
    }

    /// The collapsed bar's text: "2 need you · 1 fyi"; nil with nothing open.
    static func countsText(_ items: [InboxItem]) -> String? {
        let (need, fyi) = split(items)
        var parts: [String] = []
        if need > 0 { parts.append("\(need) need you") }
        if fyi > 0 { parts.append("\(fyi) fyi") }
        let held = items.filter(\.isHeld).count
        if held > 0 { parts.append("\(held) with mate") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The bar's text with waiting agents first: "1 agent waiting · 2 need you".
    static func barText(_ items: [InboxItem], waiting: Int) -> String? {
        let agents = waiting == 0 ? nil : waiting == 1 ? "1 agent waiting" : "\(waiting) agents waiting"
        let rest = countsText(items)
        return [agents, rest].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
    }

    /// The tray shows on the mate's chat when the board has a minion, any items, or an agent waiting on the user.
    static func isVisible(hasMinion: Bool, itemCount: Int, waitingCount: Int = 0) -> Bool {
        hasMinion || itemCount > 0 || waitingCount > 0
    }

    /// The most recent resolved items, newest first.
    static func recentResolved(_ items: [InboxItem], limit: Int = 10) -> [InboxItem] {
        Array(items.filter { !$0.isOpen }
            .sorted { ($0.resolvedAt ?? .distantPast) > ($1.resolvedAt ?? .distantPast) }.prefix(limit))
    }

    // MARK: View

    private var sortedOpen: [InboxItem] { Self.sorted(open) }

    var body: some View {
        let text = Self.barText(open, waiting: waiting.count)
        let recent = Self.recentResolved(resolved)
        VStack(spacing: 0) {
            if text != nil || (!recent.isEmpty && expanded) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            if let text {
                bar(text)
            } else if !recent.isEmpty {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                        Text(expanded ? "Hide resolved" : "Show resolved")
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 10)).foregroundStyle(Theme.textFaint)
                    .padding(.horizontal, 12).padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(waiting) { w in
                            WaitingAgentRow(agent: w, maxHeight: max(maxHeight * 0.8, 160)).id("waiting-\(w.cardID)")
                        }
                        ForEach(sortedOpen) { item in
                            InboxRow(item: item, boardID: boardID, onDiscussed: { expanded = false })
                                .opacity(item.isHeld ? 0.6 : 1)
                                .id(item.id)
                        }
                        if !recent.isEmpty { resolvedSection(recent) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(max(contentHeight, 1), max(maxHeight, 80)))
            }
        }
        .background(Theme.column)
        .onChange(of: store.inboxExpandRequest, initial: true) { _, request in
            guard request == boardID else { return }
            withAnimation(Theme.snappy) { expanded = true }
            store.inboxExpandRequest = nil
        }
    }

    private func bar(_ text: String) -> some View {
        Button { withAnimation(Theme.snappy) { expanded.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: waiting.isEmpty ? "bell.fill" : "hand.raised.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(waiting.isEmpty && Self.split(open).needYou == 0 ? Theme.textDim : Theme.amber)
                Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                Image(systemName: expanded ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textDim)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Hide the inbox" : "Show what the minion brought")
    }

    private func resolvedSection(_ recent: [InboxItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(Theme.snappy) { showResolved.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: showResolved ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                    Text(showResolved ? "Hide resolved" : "Show resolved")
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10)).foregroundStyle(Theme.textFaint).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showResolved {
                ForEach(recent) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.green)
                        Text(item.displaySummary).lineLimit(1).foregroundStyle(Theme.textDim)
                        Text(item.resolution ?? "").lineLimit(1).foregroundStyle(Theme.textFaint)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 10))
                }
            }
        }
        .padding(.top, 2)
    }
}

/// One open item. Its own state (reply text, in-flight, error) stays local.
private struct InboxRow: View {
    var item: InboxItem
    var boardID: UUID
    var onDiscussed: () -> Void
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @State private var showMessage = false
    @State private var reply = ""
    @State private var busy = false
    @State private var error: String?

    private var send: InboxActions.Send {
        let store = store
        let boardID = boardID
        let agents = agents
        return { threadID, message in
            let currentBoard = await MainActor.run { store.board(boardID) }
            let rexRuntime = await MainActor.run { agents.rexRuntime }
            if let target = [currentBoard?.mate, currentBoard?.minion].compactMap({ $0 }).first(where: { $0.threadID == threadID }),
               target.effectiveRuntime == .rex {
                guard let rexRuntime else { throw RexClient.ClientError.rexUnavailable }
                try await rexRuntime.sendToCoordinator(target, message: message, automated: false)
                return
            }
            if threadID.hasPrefix("rex:") {
                throw RexClient.ClientError.rexUnavailable
            }
            try await T3Client.send(threadID: threadID, message: message)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let html = item.html, !html.isEmpty { InboxHTMLCard(html: html, key: item.id) }
            if showMessage { message }
            if !item.choices.isEmpty { options }
            replyField
            HStack(spacing: 8) {
                Button("Dismiss") { run { try await InboxActions.dismiss(item, boardID: boardID, store: store, send: send) } }
                Button("Discuss with mate") {
                    run {
                        try await InboxActions.discuss(item, boardID: boardID, store: store, send: send)
                        onDiscussed()
                    }
                }
                if let card = linkedAgentCard, let agent = card.agent, AgentOpener.canOpen(agent: agent) {
                    Button(agent.effectiveRuntime == .rex ? "Open in Rex" : "Open agent chat") {
                        Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                    }
                    .help(agent.effectiveRuntime == .rex ? "Open the card's agent pane in Rex" : "Open the card's agent thread in T3 Code")
                }
                if let board = store.board(boardID), let minion = board.minion,
                   AgentOpener.canOpen(mate: minion, fallbackLink: Self.minionLink(board)) {
                    Button(minion.effectiveRuntime == .rex ? "Open minion in Rex" : "Open minion chat") {
                        let fallback = Self.minionLink(board)
                        Task { @MainActor in _ = await AgentOpener.open(mate: minion, fallbackLink: fallback, store: store) }
                    }
                    .help(minion.effectiveRuntime == .rex ? "Open the minion's pane in Rex" : "Open the minion's thread in T3 Code")
                }
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.mini) }
            }
            .buttonStyle(CardButtonStyle())
            .font(.system(size: 10))
            .disabled(busy)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundStyle(Theme.amber).lineLimit(2)
            }
        }
        .padding(8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    /// The minion's stored link, else its thread id on the mate's link (same T3 environment).
    static func minionLink(_ board: Board?) -> String? {
        guard let minion = board?.minion else { return nil }
        if let link = minion.link { return link }
        guard let mate = board?.mate?.link, let slash = mate.lastIndex(of: "/") else { return nil }
        let id = minion.threadID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? minion.threadID
        return String(mate[...slash]) + id
    }

    private var linkedAgentCard: Card? {
        item.linkedCardID.flatMap { store.card($0) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: item.kind.symbol).font(.system(size: 10))
                    .foregroundStyle(item.kind.needsUser ? Theme.amber : Theme.textDim)
                    .help(item.kind.label)
                Text(item.displaySummary).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(InboxActions.age(of: item, now: .now)).font(.system(size: 10)).foregroundStyle(Theme.textFaint)
            }
            HStack(spacing: 8) {
                if let id = item.linkedCardID, let card = store.card(id) { cardChip(card) }
                if hasMessage {
                    Button { withAnimation(Theme.snappy) { showMessage.toggle() } } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showMessage ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                            Text(showMessage ? "Hide message" : "Full message")
                        }
                        .font(.system(size: 10)).foregroundStyle(Theme.textDim)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var hasMessage: Bool {
        // A drawn page says it all; the plain text stays reachable but isn't offered next to it.
        if item.html?.isEmpty == false { return false }
        let d = item.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return !d.isEmpty && d != item.summary && d != item.displaySummary
    }

    private func cardChip(_ card: Card) -> some View {
        Button { _ = Navigator.handle(DeepLink.card(card.id).url) } label: {
            Label(InboxActions.label(card), systemImage: "rectangle.on.rectangle")
                .font(.system(size: 10)).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Theme.cyan.opacity(0.12), in: Capsule())
                .foregroundStyle(Theme.cyan)
        }
        .buttonStyle(.plain)
        .help("Show the card")
    }

    private var message: some View {
        MarkdownMessageText(text: item.detail)
            .tint(Theme.cyan)
            .environment(\.openURL, OpenURLAction { ChatLinks.open($0) })
            .opacity(0.9)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.textFaint.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }

    private var options: some View {
        FlowLayout(spacing: 5) {
            ForEach(Array(item.choices.enumerated()), id: \.offset) { i, option in
                let picked = item.pick == i
                Button {
                    run { try await InboxActions.answer(item, with: option.label, boardID: boardID, store: store, send: send) }
                } label: {
                    HStack(spacing: 4) {
                        Text(option.label)
                        if picked { Text("← pick").foregroundStyle(Theme.accent) }
                    }
                    .font(.system(size: 10, weight: picked ? .semibold : .regular))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(picked ? Theme.accent.opacity(0.22) : Theme.cardHover, in: Capsule())
                    .overlay(Capsule().strokeBorder(picked ? Theme.accent : Theme.hairlineStrong, lineWidth: 0.75))
                    .foregroundStyle(Theme.text)
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help(option.detail ?? option.label)
            }
        }
    }

    private var replyField: some View {
        HStack(spacing: 6) {
            TextField("Reply to the minion", text: $reply)
                .textFieldStyle(.plain).font(.system(size: 11))
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.75))
                .onSubmit(sendReply)
                .disabled(busy)
            Button("Send", action: sendReply)
                .buttonStyle(CardButtonStyle()).font(.system(size: 10))
                .disabled(busy || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func sendReply() {
        let text = reply
        guard !busy, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        run { try await InboxActions.answer(item, with: text, boardID: boardID, store: store, send: send) }
    }

    /// Runs an action with this row's buttons off; a failure shows on the row and the item stays open.
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; error = nil
        Task { @MainActor in
            do { try await action() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// An agent waiting on the user, in the inbox: what it waits on, and Answer to open its form in place.
private struct WaitingAgentRow: View {
    var agent: WaitingAgent
    var maxHeight: CGFloat
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @State private var answering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: agent.kind?.symbol ?? "hand.raised.fill")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.amber)
                VStack(alignment: .leading, spacing: 1) {
                    Button { store.selectedCardID = agent.cardID } label: {
                        Text(agent.cardTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("Show the card")
                    Text((agent.kind?.headline ?? "Waiting for you") + " · " + agent.title)
                        .font(.system(size: 11)).foregroundStyle(Theme.textDim).lineLimit(2)
                }
                Spacer(minLength: 4)
                if agent.runtime == .rex {
                    Button("Open in Rex") {
                        guard let rex = agent.rex else { return }
                        Task { @MainActor in
                            if let warning = await AgentOpener.openRex(sessionID: rex.sessionID, blockID: rex.blockID), !warning.isEmpty {
                                store.notice = warning
                            }
                        }
                    }
                    .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                    .disabled(agent.rex == nil)
                    .accessibilityLabel("Open waiting agent in Rex")
                } else {
                    Button(answering ? "Hide" : "Answer") { withAnimation(Theme.snappy) { answering.toggle() } }
                        .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: !answering))
                }
            }
            if answering, agent.runtime == .t3 {
                ThreadRequestsView(threadID: agent.threadID, link: agent.link, maxHeight: maxHeight,
                                   onAnswered: { Task { await agents.refresh(cardID: agent.cardID) } })
            }
        }
        .padding(8)
        .background(Theme.amber.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35), lineWidth: 0.75))
    }
}

/// The inbox tray for a board, with the board's waiting agents. Reads the cards here, so card updates redraw this thin
/// host (and the tray only when what it shows changed), not the whole chat.
struct BoardInboxTray: View {
    var board: Board
    var maxHeight: CGFloat
    @Environment(AppStore.self) private var store

    var body: some View {
        let waiting = WaitingAgent.on(store.cards(in: board.id))
        if InboxTray.isVisible(hasMinion: board.minion != nil, itemCount: board.inbox?.count ?? 0, waitingCount: waiting.count) {
            InboxTray(boardID: board.id, open: board.openInbox, resolved: board.resolvedInbox, waiting: waiting,
                      maxHeight: maxHeight)
                .equatable()
        }
    }
}
