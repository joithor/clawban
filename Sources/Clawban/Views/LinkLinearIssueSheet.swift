import SwiftUI

/// Which card "Link Linear Ticket…" is for.
struct LinkTarget: Identifiable {
    let id = UUID()
    var cardID: UUID
}

/// "Link Linear Ticket…": attach an existing Linear issue to a card that has none. Paste an identifier or URL, or
/// search by title; the issue is fetched (read-only) to confirm before linking. Linking sends nothing to Linear.
/// On a Linear board the card syncs with the issue. On a personal board the issue is attached as a reference (like
/// an imported copy), or, when a Linear board syncs the issue, the card can move there and sync instead.
struct LinkLinearIssueSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    var cardID: UUID
    @State private var query = ""
    @State private var hits: [LinearIssueHit] = []
    @State private var searching = false
    @State private var fetching: String?
    @State private var candidate: LinearIssueDetail?
    @State private var useTicketTitle = true
    /// Personal boards: move the card to `syncTarget` and sync, rather than keep a reference here.
    @State private var moveToSyncingBoard = true
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    private var reference: String? { LinearImport.parseReference(query) }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var card: Card? { store.card(cardID) }
    private var board: Board? { card.flatMap { store.board($0.boardID) } }
    /// A card waiting for its issue to be created could be mid-push: linking then could create a second issue.
    private var waitingForSync: Bool {
        board?.isLinear == true && card.map { !$0.isLocalOnly } == true && linear.isSyncing
    }
    private var isPersonal: Bool { board.map { !$0.isLinear } ?? false }
    /// Personal boards: the Linear board that would sync the fetched issue, if any.
    private var syncTarget: Board? {
        guard isPersonal, let candidate else { return nil }
        return store.syncingBoard(for: candidate)
    }
    /// A card that already syncs the fetched issue: the card can't move to sync it too.
    private var syncedCopy: Card? {
        guard let candidate else { return nil }
        return store.cardSyncing(issueID: candidate.id, except: cardID)
    }
    /// Linking moves the card to `syncTarget`.
    private var moving: Bool { moveToSyncingBoard && syncTarget != nil && syncedCopy == nil }
    private var footnote: String {
        if isPersonal && !moving {
            return "Nothing is sent to Linear or synced: the card keeps its details and shows the ticket for reference."
        }
        return "Nothing is sent to Linear: the card takes the ticket's details and syncs from then on."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Link Linear Ticket", systemImage: "link")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
            if let card {
                Text("For “\(card.title)”").font(.system(size: 12)).foregroundStyle(Theme.textDim).lineLimit(2)
            }
            if linear.client == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Connect Linear in Settings to link tickets.")
                        .font(.system(size: 12)).foregroundStyle(Theme.amber)
                    Button("Open Settings…") { openSettings() }.buttonStyle(CardButtonStyle())
                }
            } else if let candidate {
                preview(candidate)
            } else {
                TextField("PLA-123, a Linear issue URL, or search by title", text: $query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .panelField(focused: fieldFocused)
                    .onSubmit { if let reference { fetch(reference) } }
                    .disabled(fetching != nil)
                results
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Text(footnote)
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if fetching != nil { Spinner(color: Theme.indigo, size: 12) }
                Button("Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                if let candidate {
                    Button { link(candidate) } label: {
                        Label(moving ? "Move and Link \(candidate.identifier)" : "Link \(candidate.identifier)", systemImage: "link")
                    }
                        .buttonStyle(CardButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(waitingForSync)
                } else if let reference {
                    Button { fetch(reference) } label: { Label("Find \(reference)", systemImage: "magnifyingglass") }
                        .buttonStyle(CardButtonStyle(prominent: true))
                        .disabled(fetching != nil || linear.client == nil)
                }
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(Theme.column)
        .onAppear { fieldFocused = true }
        .task(id: query) { await search() }
    }

    // MARK: Confirm

    private func preview(_ issue: LinearIssueDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Chip(text: issue.identifier, tint: Theme.indigo, mono: true)
                Text(issue.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text).lineLimit(2)
                Spacer(minLength: 4)
                Chip(text: issue.state.name)
            }
            Toggle("Use ticket title", isOn: $useTicketTitle)
                .font(.system(size: 12))
                .help(isPersonal && !moving
                      ? "Rename the card to the ticket's title. Off: the card keeps its title."
                      : "Rename the card to the ticket's title. Off: the card keeps its title (until the ticket changes in Linear).")
            if let target = syncTarget {
                Toggle("Move to \(target.name) and sync with Linear", isOn: $moveToSyncingBoard)
                    .font(.system(size: 12))
                    .disabled(syncedCopy != nil)
                    .help("Move the card (with its agent) to \(target.name), the board that syncs \(issue.identifier). "
                          + "Off: the card stays here and shows the ticket for reference only.")
                if let copy = syncedCopy {
                    Text("\(issue.identifier) already syncs on \(store.board(copy.boardID).map { "“\($0.name)”" } ?? "another board") "
                         + "(card “\(copy.title)”), so this card can only keep it for reference.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if isPersonal && !moving {
                Text("The card keeps its notes, priority and column; only the ticket's ID and link are added.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
            } else if let card, !card.notes.isEmpty, card.notes != (issue.description ?? "") {
                Text("The card's notes are replaced by the ticket's description.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
            }
            if waitingForSync {
                HStack(spacing: 6) {
                    Spinner(color: Theme.indigo, size: 10)
                    Text("Waiting for the current sync to finish…").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                }
            }
            Button("Choose another ticket") {
                candidate = nil
                moveToSyncingBoard = true
                error = nil
                fieldFocused = true
            }
            .buttonStyle(.link)
            .font(.system(size: 11.5))
        }
    }

    // MARK: Search

    @ViewBuilder
    private var results: some View {
        if let reference {
            Text("Press Return to look up \(reference).")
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
                    Text("No matching issues\(board?.linear.map { " in \($0.projectName ?? $0.teamName)" } ?? "").")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textDim).padding(.vertical, 6)
                }
                ForEach(hits) { hit in hitRow(hit) }
            }
        }
    }

    private func hitRow(_ hit: LinearIssueHit) -> some View {
        Button { fetch(hit.identifier) } label: {
            HStack(spacing: 8) {
                Text(hit.identifier)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textFaint)
                    .frame(minWidth: 64, alignment: .leading)
                Text(hit.title).font(.system(size: 12.5)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 4)
                if let state = hit.state?.name { Chip(text: state) }
                if fetching == hit.identifier { Spinner(color: Theme.indigo, size: 10) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(HitRowStyle())
        .disabled(fetching != nil)
    }

    private func search() async {
        guard reference == nil, searchTerm.count >= 2, let client = linear.client else {
            hits = []
            searching = false
            return
        }
        let term = searchTerm
        searching = true
        do {
            try await Task.sleep(for: LinearImportSheet.searchDelay)
        } catch { return } // superseded by a newer query
        do {
            // searchIssues has no team filter here: ask for more and keep the board's team (and project).
            let found = try await client.searchIssues(term, first: 25)
            guard !Task.isCancelled else { return }
            let scope = board?.linear
            hits = Array(found.filter { hit in scope.map { LinearImport.inScope(hit, $0) } ?? true }.prefix(10))
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            hits = []
            self.error = error.localizedDescription
        }
        searching = false
    }

    // MARK: Actions

    private func fetch(_ identifier: String) {
        guard fetching == nil, let client = linear.client else { return }
        fetching = identifier
        error = nil
        Task {
            defer { fetching = nil }
            do {
                candidate = try await client.issue(idOrIdentifier: identifier)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func link(_ issue: LinearIssueDetail) {
        error = nil
        let target = moving ? syncTarget?.id : nil
        do {
            try withAnimation(Theme.springy) {
                try store.linkLinearIssue(cardID: cardID, issue: issue, useTicketTitle: useTicketTitle, moveTo: target)
            }
            dismiss()
            if let target {
                // Follow the card to its new board.
                store.selectedBoardID = target
                store.selectedCardID = cardID
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
