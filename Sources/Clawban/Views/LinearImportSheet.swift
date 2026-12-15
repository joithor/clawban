import SwiftUI

/// Where a sheet puts its new card: a column, or nil for the sheet's default column.
struct ColumnTarget: Identifiable {
    let id = UUID()
    var columnID: UUID?
}

/// Import one Linear issue as a card: paste an identifier or URL and press Enter, or search and pick a result.
struct LinearImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    var boardID: UUID
    var columnID: UUID?
    @State private var query = ""
    @State private var hits: [LinearIssueHit] = []
    @State private var searching = false
    @State private var importing: String?
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    static let searchDelay: Duration = .milliseconds(350)

    private var reference: String? { LinearImport.parseReference(query) }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var board: Board? { store.board(boardID) }

    private var destination: String {
        guard let board else { return "" }
        let column = columnID.flatMap { id in board.columns.first { $0.id == id } } ?? board.column(for: .todo)
        if board.isLinear { return "Adds a synced card to \(board.name), in the issue's own status column." }
        return "Adds a card to \(board.name)\(column.map { " · \($0.name)" } ?? ""). Edits stay local and never sync."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: "Import from Linear", systemImage: "square.and.arrow.down",
                        subtitle: "Add a Linear issue to this board as a card. Search by title, or paste its ID or link.")
            if linear.client == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Connect Linear in Settings to import issues.")
                        .font(.system(size: 12)).foregroundStyle(Theme.amber)
                    Button("Open Settings…") { openSettings() }.buttonStyle(CardButtonStyle())
                }
            } else {
                TextField("ENG-123, a Linear issue URL, or search text", text: $query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .panelField(focused: fieldFocused)
                    .onSubmit { submit() }
                    .disabled(importing != nil)
                results
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Text(destination).font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if importing != nil { Spinner(color: Theme.indigo, size: 12) }
                Button("Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                if let reference {
                    Button { importIssue(reference) } label: { Label("Import \(reference)", systemImage: "square.and.arrow.down") }
                        .buttonStyle(CardButtonStyle(prominent: true))
                        .disabled(importing != nil || linear.client == nil)
                }
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(Theme.column)
        .onAppear { fieldFocused = true }
        .task(id: query) { await search() }
    }

    @ViewBuilder
    private var results: some View {
        if let reference {
            Text("Press Return to import \(reference).")
                .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
        } else if searchTerm.count >= 2 {
            VStack(alignment: .leading, spacing: 2) {
                if searching && hits.isEmpty {
                    HStack(spacing: 6) {
                        Spinner(color: Theme.indigo, size: 10)
                        Text("Searching…").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                    }
                    .padding(.vertical, 6)
                } else if hits.isEmpty && !searching && error == nil {
                    Text("No matching issues.").font(.system(size: 11.5)).foregroundStyle(Theme.textDim).padding(.vertical, 6)
                }
                ForEach(hits) { hit in hitRow(hit) }
            }
        }
    }

    private func hitRow(_ hit: LinearIssueHit) -> some View {
        let onBoard = store.cards(in: boardID).contains { $0.linearIssue?.issueID == hit.id }
        return Button { importIssue(hit.identifier) } label: {
            HStack(spacing: 8) {
                Text(hit.identifier)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textFaint)
                    .frame(minWidth: 64, alignment: .leading)
                Text(hit.title).font(.system(size: 12.5)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 4)
                if onBoard { Chip(text: "On board", tint: Theme.green) }
                if let state = hit.state?.name { Chip(text: state) }
                if importing == hit.identifier { Spinner(color: Theme.indigo, size: 10) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(HitRowStyle())
        .disabled(importing != nil)
        .help(onBoard ? "Already on this board: selects its card" : "Import \(hit.identifier)")
    }

    // MARK: Actions

    private func search() async {
        guard reference == nil, searchTerm.count >= 2, let client = linear.client else {
            hits = []
            searching = false
            return
        }
        let term = searchTerm
        searching = true
        do {
            try await Task.sleep(for: Self.searchDelay)
        } catch { return } // superseded by a newer query
        do {
            let found = try await client.searchIssues(term, first: 10)
            guard !Task.isCancelled else { return }
            hits = found
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            hits = []
            self.error = error.localizedDescription
        }
        searching = false
    }

    private func submit() {
        if let reference { importIssue(reference) }
    }

    private func importIssue(_ identifier: String) {
        guard importing == nil, let client = linear.client else { return }
        importing = identifier
        error = nil
        Task {
            defer { importing = nil }
            do {
                let issue = try await client.issue(idOrIdentifier: identifier)
                let result = withAnimation(Theme.springy) {
                    Result { try store.importLinearIssue(issue, boardID: boardID, columnID: columnID) }
                }
                _ = try result.get()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct HitRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HitRow(configuration: configuration)
    }

    private struct HitRow: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .background(Theme.ink.opacity(configuration.isPressed ? 0.1 : hovering ? 0.06 : 0),
                            in: RoundedRectangle(cornerRadius: 6))
                .onHover { hovering = $0 }
        }
    }
}
