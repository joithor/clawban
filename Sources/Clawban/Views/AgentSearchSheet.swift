import SwiftUI

/// ⌘K: find an agent by card title, Linear id, board name, PR number or PR URL. Return opens its T3 thread,
/// ⌘Return shows the card on its board, Escape closes.
struct AgentSearchSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var highlighted: UUID?
    @FocusState private var fieldFocused: Bool

    /// `initialQuery` is a pasted link, filled in so the results show right away.
    init(initialQuery: String = "") { _query = State(initialValue: initialQuery) }

    private var results: [Card] { store.searchAgents(query) }

    /// The row Return acts on: the highlighted one if it's still shown, else the first.
    private func current(in results: [Card]) -> Card? {
        results.first { $0.id == highlighted } ?? results.first
    }

    var body: some View {
        let results = results
        let current = current(in: results)
        VStack(alignment: .leading, spacing: 10) {
            SheetHeader(title: "Find an Agent", systemImage: "magnifyingglass",
                        subtitle: "Jump to any card with an agent, on any board.")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textDim)
                TextField("Find an agent by title, Linear id, board, PR number or PR URL", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($fieldFocused)
                    .onSubmit { if let current { openThread(current) } }
                    .onKeyPress(.downArrow) { move(1, in: results); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: results); return .handled }
            }
            .panelField(focused: fieldFocused)
            list(results, current: current)
            HStack(spacing: 8) {
                let openName = current?.agent?.effectiveRuntime == .rex ? "Rex" : "T3 Code"
                Text("↩ open in \(openName) · ⌘↩ show on board · esc close")
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Show on Board") { if let current { showOnBoard(current) } }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(current == nil)
                Button { if let current { openThread(current) } } label: {
                    Label(AgentOpener.openLabel(for: current?.agent?.effectiveRuntime ?? .t3),
                          systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .disabled(current == nil)
            }
        }
        .padding(16)
        .frame(width: 620)
        .background(Theme.column)
        .onAppear { fieldFocused = true }
        .onChange(of: query) { highlighted = nil }
    }

    @ViewBuilder
    private func list(_ results: [Card], current: Card?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if results.isEmpty {
                        Text(store.cardsWithAgents.isEmpty ? "No cards have an agent yet." : "No matching agents.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textDim).padding(.vertical, 6)
                    }
                    ForEach(results) { card in
                        row(card, highlighted: card.id == current?.id).id(card.id)
                    }
                }
            }
            .frame(height: 360)
            .onChange(of: highlighted) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ card: Card, highlighted: Bool) -> some View {
        let yourTurn = store.awaitsUser(card)
        let prs = card.agent?.pullRequests ?? []
        return HStack(spacing: 8) {
            Image(systemName: card.agent?.symbol(awaitingUser: yourTurn) ?? "gearshape")
                .foregroundStyle(card.agent?.tint(awaitingUser: yourTurn) ?? .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title).font(.system(size: 12.5)).foregroundStyle(Theme.text).lineLimit(1)
                HStack(spacing: 6) {
                    if let board = store.board(card.boardID) { Text(board.name) }
                    if let agent = card.agent { Text("· " + agent.displayState(awaitingUser: yourTurn)) }
                }
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let id = card.linearIssue?.identifier { Chip(text: id, mono: true) }
            ForEach(prs.prefix(3), id: \.url) { pr in
                Chip(text: PRLogic.numberLabel(pr.number),
                     tint: pr.state == "merged" ? Theme.purple : pr.state == "open" ? Theme.green : nil, mono: true)
            }
            if prs.count > 3 { Chip(text: "+\(prs.count - 3)") }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.ink.opacity(highlighted ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { openThread(card) }
            .exclusively(before: TapGesture().onEnded { self.highlighted = card.id }))
        .help(card.agent.map(AgentOpener.canOpen(agent:)) != true
              ? "Double-click or press Return to show it on the board"
              : "Double-click or press Return to open in \(card.agent?.effectiveRuntime == .rex ? "Rex" : "T3 Code") · ⌘Return shows it on the board")
    }

    private func move(_ by: Int, in results: [Card]) {
        guard !results.isEmpty else { return }
        let i = results.firstIndex { $0.id == current(in: results)?.id } ?? 0
        highlighted = results[min(max(i + by, 0), results.count - 1)].id
    }

    /// Like the sidebar: open the agent via AgentOpener (T3 or Rex), or show the card when it cannot open directly.
    private func openThread(_ card: Card) {
        if let agent = card.agent, AgentOpener.canOpen(agent: agent) {
            let store = store
            Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
            dismiss()
        } else {
            showOnBoard(card)
        }
    }

    private func showOnBoard(_ card: Card) {
        store.selectedBoardID = card.boardID
        store.selectedCardID = card.id
        dismiss()
    }
}
