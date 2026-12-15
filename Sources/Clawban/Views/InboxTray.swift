import SwiftUI

/// The board inbox in the master panel: a slim bar above the composer that opens into the open items the minion
/// brought, each with its options, a reply field, Dismiss and "Discuss with master".
/// It takes plain values (not the board), so a chat poll that redraws the conversation doesn't redraw the tray.
struct InboxTray: View, Equatable {
    var boardID: UUID
    var open: [InboxItem]
    var resolved: [InboxItem]
    /// The most the expanded list may take.
    var maxHeight: CGFloat

    @Environment(AppStore.self) private var store
    @State private var expanded = false
    @State private var showResolved = false
    @State private var contentHeight: CGFloat = 0

    nonisolated static func == (a: InboxTray, b: InboxTray) -> Bool {
        a.boardID == b.boardID && a.open == b.open && a.resolved == b.resolved && a.maxHeight == b.maxHeight
    }

    // MARK: Pure logic

    /// Open items, newest first.
    static func sorted(_ items: [InboxItem]) -> [InboxItem] {
        items.filter(\.isOpen).sorted {
            if $0.isHeld != $1.isHeld { return !$0.isHeld }   // the master's items last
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
        if held > 0 { parts.append("\(held) with master") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The tray shows on the master's chat when the board has a minion or any items.
    static func isVisible(hasMinion: Bool, itemCount: Int) -> Bool { hasMinion || itemCount > 0 }

    /// The most recent resolved items, newest first.
    static func recentResolved(_ items: [InboxItem], limit: Int = 10) -> [InboxItem] {
        Array(items.filter { !$0.isOpen }
            .sorted { ($0.resolvedAt ?? .distantPast) > ($1.resolvedAt ?? .distantPast) }.prefix(limit))
    }

    // MARK: View

    private var sortedOpen: [InboxItem] { Self.sorted(open) }

    var body: some View {
        let text = Self.countsText(open)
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
                Image(systemName: "bell.fill").font(.system(size: 10)).foregroundStyle(Theme.amber)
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
    @State private var showMessage = false
    @State private var reply = ""
    @State private var busy = false
    @State private var error: String?

    private static let send: InboxActions.Send = { try await T3Client.send(threadID: $0, message: $1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let html = item.html, !html.isEmpty { InboxHTMLCard(html: html, key: item.id) }
            if showMessage { message }
            if !item.choices.isEmpty { options }
            replyField
            HStack(spacing: 8) {
                Button("Dismiss") { run { try await InboxActions.dismiss(item, boardID: boardID, store: store, send: Self.send) } }
                Button("Discuss with master") {
                    run {
                        try await InboxActions.discuss(item, boardID: boardID, store: store, send: Self.send)
                        onDiscussed()
                    }
                }
                if let link = cardAgentLink {
                    Button("Open agent chat") { T3Client.open(link: link) }
                        .help("Open the card's agent thread in T3 Code")
                }
                if let link = Self.minionLink(store.board(boardID)) {
                    Button("Open minion chat") { T3Client.open(link: link) }
                        .help("Open the minion's thread in T3 Code")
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

    /// The minion's stored link, else its thread id on the master's link (same T3 environment).
    static func minionLink(_ board: Board?) -> String? {
        guard let minion = board?.minion else { return nil }
        if let link = minion.link { return link }
        guard let master = board?.master?.link, let slash = master.lastIndex(of: "/") else { return nil }
        let id = minion.threadID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? minion.threadID
        return String(master[...slash]) + id
    }

    private var cardAgentLink: String? {
        item.linkedCardID.flatMap { store.card($0) }?.agent?.link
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
                    run { try await InboxActions.answer(item, with: option.label, boardID: boardID, store: store, send: Self.send) }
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
        run { try await InboxActions.answer(item, with: text, boardID: boardID, store: store, send: Self.send) }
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
