import SwiftUI

/// "Switch Thread…": link the card to another of its T3 threads (see `ThreadSwitch`), e.g. one still running after
/// the card was linked to a later start. The current thread is kept in the card's past threads, so it can be
/// switched back. Nothing is renamed, settled or messaged in T3.
struct ThreadSwitchSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.dismiss) private var dismiss
    var cardID: UUID
    @State private var listing: T3ThreadListing?
    @State private var picked: String?
    @State private var error: String?
    @State private var switching = false

    private var card: Card? { store.card(cardID) }

    private var rows: [T3ThreadSummary] {
        guard let listing, let card else { return [] }
        return ThreadSwitch.candidates(for: card, threads: listing.threads, data: store.data)
    }

    private var current: T3ThreadSummary? { rows.first { $0.id == picked } ?? rows.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Switch Thread", systemImage: "arrow.triangle.swap")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
            if let card {
                Text(card.title).font(.system(size: 12)).foregroundStyle(Theme.textDim).lineLimit(2)
            }
            list
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Text("The card follows the picked thread. Its current one stays in T3 and can be switched back to.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button { if let current { pick(current) } } label: {
                    Label("Switch", systemImage: "arrow.triangle.swap")
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .disabled(current == nil || switching)
            }
        }
        .padding(18)
        .frame(width: 560)
        .background(Theme.column)
        .task { await load() }
    }

    @ViewBuilder
    private var list: some View {
        let rows = rows
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if listing == nil {
                    HStack(spacing: 6) {
                        Spinner(color: Theme.indigo, size: 10)
                        Text("Loading T3 sessions…").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                    }
                    .padding(.vertical, 6)
                } else if rows.isEmpty {
                    Text("No other T3 threads for this card.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textDim).padding(.vertical, 6)
                }
                ForEach(rows) { t in rowView(t, highlighted: t.id == current?.id) }
            }
        }
        .frame(height: 220)
    }

    private func rowView(_ t: T3ThreadSummary, highlighted: Bool) -> some View {
        let agent = T3Import.agent(for: t)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ThreadTitle.stripped(t.title)).font(.system(size: 12.5)).foregroundStyle(Theme.text).lineLimit(1)
                HStack(spacing: 6) {
                    Text(T3Import.key(t.id).prefix(8)).monospaced()
                    if let started = t.createdAt { Text("started " + started.formatted(.relative(presentation: .named))) }
                    if let updated = t.updatedAt { Text("· updated " + updated.formatted(.relative(presentation: .named))) }
                    if !t.pullRequests.isEmpty { Text("· " + t.pullRequests.map { "#\($0.number)" }.joined(separator: " ")) }
                }
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            if agent.isSettled { Chip(text: "Settled") }
            Chip(text: agent.displayState, tint: agent.needsInput ? Theme.amber : agent.status.isActive ? Theme.blue : nil)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.ink.opacity(highlighted ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { pick(t) }
            .exclusively(before: TapGesture().onEnded { picked = t.id }))
        .help("Double-click or press Return to switch the card to this thread")
    }

    private func load() async {
        guard T3Client.isInstalled else {
            error = "T3 Code's CLI isn't installed (~/.t3/bin/t3)."
            listing = T3ThreadListing()
            return
        }
        let result = await T3Client.allThreads(projects: T3Client.projects())
        listing = result
        if !result.errors.isEmpty {
            error = "Couldn't list some projects' sessions: " + result.errors.joined(separator: "; ")
        }
    }

    private func pick(_ thread: T3ThreadSummary) {
        switching = true
        Task {
            await agents.switchThread(cardID: cardID, to: thread)
            dismiss()
        }
    }
}
