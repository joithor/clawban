import SwiftUI

/// Import T3 Session: pick a thread the user started in T3 Code and add it to the board as a hands-off card that
/// tracks it. Lists every project's threads, newest first. Board mate threads aren't offered; threads already on
/// a card are shown marked "On <board>", and picking one selects that card. The thread isn't renamed or messaged.
struct T3ImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.dismiss) private var dismiss
    var boardID: UUID
    /// The column the card goes in; nil picks one by the thread's state.
    var columnID: UUID?
    @State private var query = ""
    @State private var projects: [T3Project] = []
    @State private var listing: T3ThreadListing?
    @State private var highlighted: String?
    @State private var error: String?
    /// "Create Linear ticket" as changed in this sheet; nil shows the board's remembered choice.
    @State private var ticketChoice: Bool?
    @FocusState private var fieldFocused: Bool

    private var board: Board? { store.board(boardID) }

    private var rows: [T3Import.Row] {
        guard let listing else { return [] }
        return T3Import.rows(threads: listing.threads, projects: projects, data: store.data)
            .filter { T3Import.matches($0, query: query) }
    }

    /// The row Return imports: the highlighted one if it's still shown, else the first.
    private var current: T3Import.Row? {
        let rows = rows
        return rows.first { $0.id == highlighted } ?? rows.first
    }

    private var destination: String {
        guard let board else { return "" }
        let column = columnID.flatMap { id in board.columns.first { $0.id == id } }
        let place = column.map { " · \($0.name)" } ?? ", in a column that fits the session's state"
        let linear = !board.isLinear ? "" : createTicket.wrappedValue ? " It becomes a Linear issue on the next sync."
            : " It stays local (no Linear issue)."
        return "Adds a hands-off card to \(board.name)\(place). The thread isn't renamed or messaged.\(linear)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: "Import T3 Session", systemImage: "bolt.horizontal.circle",
                        subtitle: "Add a thread you started in T3 Code to this board as a card. Clawban tracks it and "
                            + "notifies you, but the mate leaves it alone.")
            if !T3Client.isInstalled {
                Text("T3 Code's CLI isn't installed (~/.t3/bin/t3). Open T3 Code once to install it.")
                    .font(.system(size: 12)).foregroundStyle(Theme.amber)
            } else {
                TextField("Search sessions by title or project", text: $query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .panelField(focused: fieldFocused)
                    .onSubmit { if let current { pick(current) } }
                    .onKeyPress(.downArrow) { moveHighlight(1); return .handled }
                    .onKeyPress(.upArrow) { moveHighlight(-1); return .handled }
                list
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if board?.isLinear == true {
                CreateTicketToggle(isOn: createTicket)
            }
            HStack {
                Text(destination).font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button { if let current { pick(current) } } label: {
                    Label(current?.onCard != nil ? "Show Card" : "Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .disabled(current == nil)
            }
        }
        .padding(18)
        .frame(width: 600)
        .background(Theme.column)
        .onAppear { fieldFocused = true }
        .task { await load() }
    }

    @ViewBuilder
    private var list: some View {
        let rows = rows
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if listing == nil {
                        HStack(spacing: 6) {
                            Spinner(color: Theme.indigo, size: 10)
                            Text("Loading T3 sessions…").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                        }
                        .padding(.vertical, 6)
                    } else if rows.isEmpty {
                        Text(query.isEmpty ? "No T3 sessions found." : "No matching sessions.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textDim).padding(.vertical, 6)
                    }
                    ForEach(rows) { row in
                        rowView(row, highlighted: row.id == current?.id).id(row.id)
                    }
                }
            }
            .frame(height: 320)
            .onChange(of: highlighted) { _, id in
                if let id { withAnimation(Theme.snappy) { proxy.scrollTo(id) } }
            }
        }
    }

    private func rowView(_ row: T3Import.Row, highlighted: Bool) -> some View {
        let t = row.thread
        let agent = T3Import.agent(for: t)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(T3Import.cardTitle(t)).font(.system(size: 12.5)).foregroundStyle(Theme.text).lineLimit(1)
                HStack(spacing: 6) {
                    if let p = row.projectTitle {
                        Label(p, systemImage: "chevron.left.forwardslash.chevron.right").labelStyle(.titleAndIcon)
                    }
                    if let updated = t.updatedAt {
                        Text(updated.formatted(.relative(presentation: .named)))
                    }
                }
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let on = row.onCard { Chip(text: "On \(on.board)", tint: Theme.green) }
            if agent.isSettled { Chip(text: "Settled") }
            Chip(text: agent.displayState, tint: agent.needsInput ? Theme.amber : agent.status.isActive ? Theme.blue : nil)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .opacity(row.onCard != nil ? 0.6 : 1)
        .background(Theme.ink.opacity(highlighted ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { pick(row) }
            .exclusively(before: TapGesture().onEnded { self.highlighted = row.id }))
        .help(row.onCard.map { "Already on \($0.board): selects its card" } ?? "Double-click or press Return to import")
    }

    // MARK: Actions

    private func load() async {
        guard T3Client.isInstalled else { return }
        let found = await Task.detached { T3Client.projects() }.value
        let result = await T3Client.allThreads(projects: found)
        projects = found
        listing = result
        if found.isEmpty {
            error = "No T3 Code projects found. Add the repo in T3 Code first."
        } else if !result.errors.isEmpty {
            error = "Couldn't list some projects' sessions: " + result.errors.joined(separator: "; ")
        }
    }

    private func moveHighlight(_ by: Int) {
        let rows = rows
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == current?.id } ?? 0
        highlighted = rows[min(max(i + by, 0), rows.count - 1)].id
    }

    private var createTicket: Binding<Bool> {
        Binding(get: { ticketChoice ?? board?.createsTicketsForSessions ?? true },
                set: { ticketChoice = $0 })
    }

    private func pick(_ row: T3Import.Row) {
        if let on = row.onCard {
            Navigator.open(.card(on.cardID), store: store)
            dismiss()
            return
        }
        guard let board else { return }
        guard let projectID = row.thread.projectID, let project = projects.first(where: { $0.id == projectID }) else {
            error = "That session's T3 project isn't available."
            return
        }
        let ticket = createTicket.wrappedValue
        do {
            let card = try withAnimation(Theme.springy) {
                try store.importT3Thread(row.thread, t3: T3Link.link(for: project, board: board.t3),
                                         boardID: boardID, columnID: columnID, createLinearIssue: ticket)
            }
            store.setCreateTicketForSessions(ticket, for: boardID)
            Task { await agents.refresh(cardID: card.id) }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
