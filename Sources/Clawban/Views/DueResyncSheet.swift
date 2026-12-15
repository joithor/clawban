import SwiftUI

/// "Resync" on a Due Today board: the tickets due that day that aren't on the board, including ones the user
/// deleted from it, to pick from and add.
struct DueResyncSheet: View {
    @Environment(DueTodayAutomation.self) private var due
    @Environment(\.dismiss) private var dismiss
    var boardID: UUID
    @State private var missing: [DueToday.Missing] = []
    @State private var picked: Set<String> = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: "Resync Due Tickets", systemImage: "arrow.triangle.2.circlepath",
                        subtitle: "Tickets due on this board's day that aren't on it. New ones show up on their own every "
                            + "few minutes; ones you deleted stay off until you add them back here.")
            content
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
            }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(picked.isEmpty ? "Add" : "Add \(picked.count)") {
                    let chosen = missing.filter { picked.contains($0.id) }.map(\.issue)
                    due.add(chosen, to: boardID)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460)
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking Linear…").foregroundStyle(Theme.textDim) }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, minHeight: 60)
        } else if missing.isEmpty && error == nil {
            Label("Up to date. Every ticket due is on this board.", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12.5)).foregroundStyle(Theme.green)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(missing) { item in
                        Toggle(isOn: Binding(get: { picked.contains(item.id) },
                                             set: { on in if on { picked.insert(item.id) } else { picked.remove(item.id) } })) {
                            HStack(spacing: 6) {
                                Text(item.issue.identifier)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.textFaint)
                                Text(item.issue.title).lineLimit(1).font(.system(size: 12.5))
                                Spacer(minLength: 4)
                                if item.wasRemoved { Chip(text: "removed", symbol: "trash") }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .padding(.vertical, 3)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 260)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            missing = try await due.missingTickets(boardID: boardID)
            // New tickets start ticked; ones the user deleted need an explicit yes.
            picked = Set(missing.filter { !$0.wasRemoved }.map(\.id))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
