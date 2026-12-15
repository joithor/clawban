import SwiftUI

/// Which card "PR Labels…" is for.
struct PRLabelsTarget: Identifiable {
    let id = UUID()
    var cardID: UUID
}

/// "PR Labels…": the GitHub labels this card's agent PRs get, replacing the board's. Starts from the card's
/// current labels; "Use board labels" goes back to following the board. Saving labels the card's open PRs that
/// haven't been labelled yet; PRs labelled before keep their labels (nothing is removed on GitHub).
struct CardPRLabelsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.dismiss) private var dismiss
    var cardID: UUID
    /// The override being edited; nil uses the board's.
    @State private var draft: [String]?
    @State private var loaded = false

    private var card: Card? { store.card(cardID) }
    private var board: Board? { card.flatMap { store.board($0.boardID) } }
    /// Where the sheet starts: the override, else legacy extras folded in with the board's (else nil).
    private var initial: [String]? {
        guard let card, let board else { return nil }
        if let o = card.prLabelOverride { return o }
        return card.prLabels?.isEmpty == false ? card.agentPRLabels(on: board) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: "PR Labels", systemImage: "tag",
                        subtitle: card.map { "GitHub labels to add to pull requests opened for “\($0.title)”." }
                            ?? "GitHub labels to add to this card's pull requests.")
            if let card, let board {
                if loaded {
                    PRLabelsField(boardLabels: board.agentPRLabels,
                                  repoRoot: AppStore.effectiveT3(card, board)?.workspaceRoot,
                                  initial: draft) { draft = $0 }
                }
            }
            HStack {
                Text("Open PRs on this card that aren't labelled yet get these when you save. PRs labelled before keep their labels.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .buttonStyle(CardButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(card == nil || draft == initial)
            }
        }
        .padding(18)
        .frame(width: 480)
        .background(Theme.column)
        .onAppear {
            draft = initial
            loaded = true
        }
    }

    private func save() {
        store.setPRLabelOverride(draft, cardID: cardID)
        agents.labeler.labelUnlabelled(cardID: cardID)
        dismiss()
    }
}
