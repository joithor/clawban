import AppKit
import SwiftUI

/// Every PR on the board, grouped by card, most urgent first. ↑/↓ select, Return opens, ⌘C copies the link.
struct BoardPRPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board
    @Binding var isPresented: Bool
    @State private var filter: PRFilter = .open
    @State private var selection: String?
    @FocusState private var focused: Bool

    var body: some View {
        let cards = store.cards(in: board.id)
        let byID = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let items = agents.prs.items(for: cards)
        let groups = PRLogic.groups(items, filter: filter)
        let flat = groups.flatMap(\.items)

        VStack(alignment: .leading, spacing: 0) {
            header(items)
            filters(items)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if flat.isEmpty {
                Text(items.isEmpty ? "No pull requests on this board yet." : "Nothing here.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textFaint)
                    .frame(maxWidth: .infinity, minHeight: 90)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(groups) { g in
                                if let card = byID[g.cardID] { groupHeader(card, first: g.cardID == groups.first?.cardID) }
                                ForEach(g.items) { item in
                                    PullRequestRow(ref: item.ref, selected: item.id == selection)
                                        .id(item.id)
                                        .simultaneousGesture(TapGesture().onEnded { selection = item.id; focused = true })
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(height: Self.listHeight(groups: groups.count, rows: flat.count))
                    .onChange(of: selection) { _, id in
                        if let id { withAnimation(Theme.snappy) { proxy.scrollTo(id) } }
                    }
                }
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            footer
        }
        .frame(width: 520)
        .background(Theme.column)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { move(-1, in: flat); return .handled }
        .onKeyPress(.downArrow) { move(1, in: flat); return .handled }
        .onKeyPress(.return) {
            guard let item = flat.first(where: { $0.id == selection }) else { return .ignored }
            PRActions.open(item.ref.url)
            return .handled
        }
        .onCopyCommand {
            guard let item = flat.first(where: { $0.id == selection }) else { return [] }
            return [NSItemProvider(object: item.ref.url as NSString)]
        }
        .onAppear {
            focused = true
            if selection == nil { selection = flat.first?.id }
            agents.prs.refreshAll()
        }
        .onChange(of: filter) { _, _ in selection = PRLogic.groups(items, filter: filter).first?.items.first?.id }
    }

    /// Fits the content up to about 440pt, then scrolls.
    static func listHeight(groups: Int, rows: Int) -> CGFloat {
        min(440, CGFloat(groups) * 30 + CGFloat(rows) * 30 + 16)
    }

    private func move(_ step: Int, in flat: [PRItem]) {
        guard !flat.isEmpty else { return }
        let i = flat.firstIndex { $0.id == selection } ?? (step > 0 ? -1 : flat.count)
        selection = flat[min(max(i + step, 0), flat.count - 1)].id
    }

    private func header(_ items: [PRItem]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.pull").foregroundStyle(Theme.textDim)
            Text("Pull requests").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            Text("\(PRLogic.openCount(items)) open · \(items.count) total")
                .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
            Spacer()
            RefreshButton()
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    private func filters(_ items: [PRItem]) -> some View {
        HStack(spacing: 5) {
            ForEach(PRFilter.allCases) { f in
                let n = PRLogic.count(items, f)
                Button { filter = f } label: {
                    Chip(text: "\(f.rawValue) \(n)", tint: filter == f ? tint(f) : nil)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tint(_ f: PRFilter) -> Color {
        switch f {
        case .open: Theme.green
        case .needsReview: Theme.amber
        case .failing: Theme.red
        case .merged: Theme.purple
        case .all: Theme.blue
        }
    }

    private func groupHeader(_ card: Card, first: Bool) -> some View {
        HStack(spacing: 4) {
            cardLink(card)
            if let a = card.agent {
                Button(a.isSettled ? "Unsettle" : "Settle") {
                    Task { await agents.setSettled(!a.isSettled, cardID: card.id) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(a.isSettled ? Theme.textFaint : Theme.green)
                .disabled(!a.isSettled && a.status.isActive)
                .help(a.isSettled ? "Bring the T3 thread back into the active list" : "Mark the T3 thread done (settle it)")
                .padding(.trailing, 8)
            }
        }
        .padding(.top, first ? 2 : 10)
        .padding(.bottom, 3)
    }

    private func cardLink(_ card: Card) -> some View {
        Button {
            store.selectedCardID = card.id
            isPresented = false
        } label: {
            HStack(spacing: 6) {
                if let l = card.linearIssue {
                    Text(l.identifier).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textFaint)
                }
                Text(card.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.textDim).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.textFaint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Select this card")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            GHHint()
            Spacer()
            Text("↑↓ select · ↩ open · ⌘C copy link")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textFaint)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

/// Refreshes every PR now; spins while gh runs. Its own view so only it redraws when that changes.
private struct RefreshButton: View {
    @Environment(AgentMonitor.self) private var agents
    var body: some View {
        if agents.prs.isRefreshing {
            Spinner(color: Theme.textDim, size: 11).frame(width: 18, height: 18)
        } else {
            Button { agents.prs.refreshAll() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textDim)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(agents.prs.gh == .missing || agents.prs.gh == .signedOut)
            .help("Refresh from GitHub")
        }
    }
}

// MARK: Toolbar entry point

/// "PRs" toolbar button with a badge of open PRs; opens `BoardPRPanel`.
struct BoardPRButton: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board
    @Binding var isPresented: Bool

    var body: some View {
        let items = agents.prs.items(for: store.summary(for: board.id).prRefs)
        let open = PRLogic.openCount(items)
        let failing = PRLogic.count(items, .failing)
        Button { isPresented.toggle() } label: {
            // Inline count inside the label: nothing is drawn outside the button's bounds.
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.pull")
                if open > 0 {
                    Text(verbatim: String(open))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(failing > 0 ? Theme.red : Color.primary)
                }
            }
        }
        .accessibilityLabel("Pull requests")
        .help(open == 0 ? "Pull requests on this board" : "\(open) open pull request\(open == 1 ? "" : "s")" + (failing > 0 ? ", \(failing) failing" : ""))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            BoardPRPanel(board: board, isPresented: $isPresented)
                .environment(store)
                .environment(agents)
        }
    }
}
