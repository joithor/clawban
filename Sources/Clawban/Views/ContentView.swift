import SwiftUI

struct ContentView: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.openWindow) private var openWindow
    @State private var showingNewBoard = false
    @State private var editingBoard: Board?
    @State private var showingAgentSearch = false
    /// The pasted link ⌘K opens with, if it was opened by a paste.
    @State private var searchSeed = ""
    /// Read once at launch: feeding the live width back as `ideal` would fight the user's drag.
    @State private var sidebarWidth = PanelWidth.sidebar.saved()
    @State private var sidebarSaver = SidebarWidthSaver()

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView(showingNewBoard: $showingNewBoard, editingBoard: $editingBoard)
                .navigationSplitViewColumnWidth(min: PanelWidth.sidebar.min, ideal: sidebarWidth, max: PanelWidth.sidebar.max)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { Perf.hit("geo.sidebar"); sidebarSaver.resized($0) }
        } detail: {
            if let board = store.board(store.selectedBoardID) {
                // No `.id(board.id)`: BoardView keeps its toolbar across boards and keeps recent canvases alive.
                BoardView(board: board, editingBoard: $editingBoard)
            } else {
                ContentUnavailableView {
                    Label("No board", systemImage: "rectangle.3.group")
                } description: {
                    Text("Make a board for chores, or link one to a Linear project.")
                } actions: {
                    Button("New Board…") { showingNewBoard = true }
                }
            }
        }
        .containerBackground(Theme.canvas, for: .window)
        .toolbarBackground(Theme.canvas, for: .windowToolbar)
        // The card panel lives in BoardView, over the board's trailing edge.
        .background { CloseCardPanelShortcut() }
        .sheet(isPresented: $showingNewBoard) {
            BoardSettingsSheet(existing: nil)
        }
        .sheet(item: $editingBoard) { board in
            BoardSettingsSheet(existing: board)
        }
        .sheet(isPresented: $showingAgentSearch, onDismiss: { searchSeed = "" }) {
            AgentSearchSheet(initialQuery: searchSeed)
        }
        .background { PastedLinkRouter(store: store) { text in
            guard !showingNewBoard, editingBoard == nil, !showingAgentSearch else { return }
            searchSeed = text
            showingAgentSearch = true
        } }
        .onAppear {
            Navigator.openMainWindow = { [openWindow] in openWindow(id: "main") }
            Navigator.mainWindowAppeared()
            AgentSearchRequest.mainWindowShown = true
            if AgentSearchRequest.pending {
                AgentSearchRequest.pending = false
                showingAgentSearch = true
            }
        }
        .onDisappear { AgentSearchRequest.mainWindowShown = false }
        .onReceive(NotificationCenter.default.publisher(for: .findAgent)) { _ in
            // ⌘K toggles; it waits while another sheet is up.
            if showingAgentSearch { showingAgentSearch = false }
            else if !showingNewBoard && editingBoard == nil { showingAgentSearch = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let boardID = store.selectedBoardID
            Task { await agents.refreshOnActivation(boardID: boardID) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newBoard)) { _ in showingNewBoard = true }
        .onReceive(NotificationCenter.default.publisher(for: .editBoard)) { _ in
            editingBoard = store.board(store.selectedBoardID)
        }
    }
}

/// Saves the sidebar's width once the user stops dragging it. The split view reports no drag end, so this
/// waits for the width to settle. A class, so resizes don't re-evaluate ContentView.
@MainActor
final class SidebarWidthSaver {
    private var task: Task<Void, Never>?

    func resized(_ width: CGFloat) {
        task?.cancel()
        // Collapsed or mid-collapse: keep the last real width.
        guard width >= PanelWidth.sidebar.min - 1 else { return }
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            PanelWidth.sidebar.save(width)
        }
    }
}

/// ⌘K from the menu: shows the agent search in the main window, opening the window first if it's closed.
@MainActor
enum AgentSearchRequest {
    static var mainWindowShown = false
    static var pending = false

    static func show(openMainWindow: () -> Void) {
        if mainWindowShown {
            NotificationCenter.default.post(name: .findAgent, object: nil)
        } else {
            pending = true
            openMainWindow()
        }
    }
}

/// One row of the sidebar's Agents section. Reads its own card, so one agent updating redraws only its row.
struct AgentRow: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var cardID: UUID

    var body: some View {
        if let card = store.card(cardID) { rowContent(card) }
    }

    /// Click opens the thread in T3 Code; the board view is one right-click away. To Review rows also get a
    /// trailing Review button, a sibling of the row's button so its click doesn't open T3.
    private func rowContent(_ card: Card) -> some View {
        HStack(spacing: 4) {
            Button { Self.open(card, store: store) } label: {
                let yourTurn = store.awaitsUser(card)
                HStack(spacing: 6) {
                    if card.agent?.isWorking == true {
                        Spinner(color: card.agent?.tint(awaitingUser: yourTurn) ?? .secondary, size: 10, lineWidth: 1.5)
                            .frame(width: 14)
                    } else {
                        Image(systemName: card.agent?.symbol(awaitingUser: yourTurn) ?? "gearshape")
                            .foregroundStyle(card.agent?.tint(awaitingUser: yourTurn) ?? .secondary)
                    }
                    Text(card.title).lineLimit(1)
                    if store.agentGroup(card) == .recentlyFinished {
                        Spacer(minLength: 2)
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            .help("Finished since you last opened it in T3")
                    }
                    if let status = reviewStatus(card) {
                        Spacer(minLength: 2)
                        ReviewStatusIndicators(status: status)
                    }
                }
                // The whole row is the button, not just the icon and text.
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(agentHelp(card))
            if store.isToReview(card), let prs = card.agent?.pullRequests {
                PRReviewButton(pullRequests: prs, style: .compact)
            }
        }
        // Agent rows aren't list selections: the list's selection is the board, and a card's id there means "No board".
        .selectionDisabled()
        .contextMenu {
            if let link = card.agent?.link {
                Button("Open in T3 Code") { T3Client.open(link: link) }
            }
            Button("Show on Board in Clawban") {
                store.selectedBoardID = card.boardID
                store.selectedCardID = card.id
            }
            if card.agent?.hasUnreadFinish() == true {
                Divider()
                Button("Mark as Read") { store.markFinishRead(cardID: card.id) }
            }
        }
    }

    /// Open the agent's thread in T3 Code, or show its card when it has no thread link.
    static func open(_ card: Card, store: AppStore) {
        if card.agent?.hasUnreadFinish() == true { store.markFinishRead(cardID: card.id) }
        if let link = card.agent?.link {
            T3Client.open(link: link)
        } else {
            store.selectedBoardID = card.boardID
            store.selectedCardID = card.id
        }
    }

    /// PR status for a To Review row, from the details the PR cache already fetched (no extra gh calls).
    private func reviewStatus(_ card: Card) -> PRLogic.ReviewStatus? {
        guard store.isToReview(card), let prs = card.agent?.pullRequests else { return nil }
        return PRLogic.reviewStatus(prs.map { ($0, agents.prs.box($0.url).details) })
    }

    private func agentHelp(_ card: Card) -> String {
        let action = card.agent?.link == nil ? "Show on the board"
            : "Open in T3 Code (right-click to show it on the board)"
        if let status = reviewStatus(card) { return "\(status.text)\n\(action)" }
        if store.hasFailedAgent(card) {
            return "\(card.agent?.failure ?? T3Failures.genericMessage)\n\(action) to Retry there"
        }
        guard let bg = card.agent?.backgroundWork, card.agent?.isBackgroundWorking == true else { return action }
        return "T3: Waiting · \(AgentHold.t3Wording(bg))\n\(action)"
    }
}

/// One board row of the sidebar. Reads its board and summary only, so card churn elsewhere doesn't redraw it.
struct BoardRow: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    var boardID: UUID
    @Binding var editingBoard: Board?
    @Binding var confirmDelete: Board?
    @Binding var confirmCompletion: Board?
    var body: some View {
        if let board = store.board(boardID) { rowContent(board) }
    }

    @ViewBuilder
    private func rowContent(_ board: Board) -> some View {
        let summary = store.summary(for: board.id)
        let count = summary.openCount
        let waiting = summary.needingUserIDs.count
        Label {
            HStack {
                Text(board.name).lineLimit(1).opacity(board.isCompleted ? 0.6 : 1)
                Spacer()
                if board.mate != nil {
                    Image(systemName: "sailboat.fill").font(.caption2).foregroundStyle(Theme.amber.opacity(0.85))
                        .help("This board has a mate T3 thread")
                }
                if board.linear?.lastSyncError != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        .help(board.linear?.lastSyncError ?? "")
                }
                if board.openInboxCount > 0 {
                    Text("\(board.openInboxCount)")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.black)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.amber, in: Capsule())
                        .help("\(board.openInboxCount) inbox item(s) from the minion")
                }
                if waiting > 0 {
                    Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange)
                        .help("\(waiting) card(s) need you: an agent needs input or finished without a PR")
                }
            }
        } icon: {
            BoardIconView(board: board, size: 16)
        }
        .badge(count)
        .tag(board.id)
        .draggable(SidebarDrag.board(board.id)) { DragChip(text: board.name) }
        .contextMenu {
            Button("Board Settings…") { editingBoard = board }
            Menu("Move to Section") {
                Button("Boards / Linear (default)") { store.setSection(nil, forBoard: board.id) }
                ForEach(store.sections) { section in
                    Button(section.name) { store.setSection(section.id, forBoard: board.id) }
                }
            }
            if board.isLinear {
                Button("Sync Now") { Task { await linear.sync(boardID: board.id) } }
            }
            Divider()
            Button(board.isCompleted ? "Reopen Board…" : "Complete Board…") { confirmCompletion = board }
            Button("Delete Board…", role: .destructive) { confirmDelete = board }
        }
    }
}

struct SidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Binding var showingNewBoard: Bool
    @Binding var editingBoard: Board?
    @State private var confirmDelete: Board?
    /// The board whose Complete Board… or Reopen Board… waits for confirmation.
    @State private var confirmCompletion: Board?
    /// Naming a section: a new one (`id` nil) or a rename.
    @State private var sectionEdit: SectionEdit?
    @State private var sectionName = ""

    struct SectionEdit: Identifiable {
        let id = UUID()
        var sectionID: UUID?
    }

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selectedBoardID) {
            let personal = store.boardIDs(linked: false)
            let linked = store.boardIDs(linked: true)
            Section {
                ForEach(personal, id: \.self) { BoardRow(boardID: $0, editingBoard: $editingBoard, confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion) }
                    .dropDestination(for: String.self) { items, index in dropBoards(items, into: nil, ids: personal, at: index) }
            } header: {
                dropHeader("Boards", section: nil)
            }
            if !linked.isEmpty {
                Section {
                    ForEach(linked, id: \.self) { BoardRow(boardID: $0, editingBoard: $editingBoard, confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion) }
                        .dropDestination(for: String.self) { items, index in dropBoards(items, into: nil, ids: linked, at: index) }
                } header: {
                    dropHeader("Linear", section: nil)
                }
            }
            ForEach(store.sections) { section in
                let ids = store.boardIDs(inSection: section.id)
                Section {
                    ForEach(ids, id: \.self) { BoardRow(boardID: $0, editingBoard: $editingBoard, confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion) }
                        .dropDestination(for: String.self) { items, index in dropBoards(items, into: section.id, ids: ids, at: index) }
                } header: {
                    dropHeader(section.name, section: section.id)
                        .draggable(SidebarDrag.section(section.id)) { DragChip(text: section.name) }
                        .contextMenu {
                            Button("Rename Section…") { sectionName = section.name; sectionEdit = SectionEdit(sectionID: section.id) }
                            Button("Delete Section", role: .destructive) { store.deleteSection(section.id) }
                        }
                }
            }
            ForEach(store.agentGroups) { entry in
                Section {
                    ForEach(entry.ids, id: \.self) { AgentRow(cardID: $0) }
                } header: {
                    HStack {
                        Text("\(entry.group.title) · \(entry.ids.count)")
                        if entry.group == .recentlyFinished {
                            Spacer()
                            Button("Clear All") { store.markAllFinishesRead() }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.textDim)
                                .help("Mark every finished run as seen")
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // Backstop: if a click still selects an agent row (its id isn't a board), undo that and treat it as the click.
        .onChange(of: store.selectedBoardID) { old, new in
            guard let new, store.board(new) == nil, let card = store.card(new) else { return }
            store.selectedBoardID = old
            AgentRow.open(card, store: store)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.sidebar)
        .safeAreaInset(edge: .bottom) { statusFooter }
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("New Board…") { showingNewBoard = true }
                    Button("New Section…") { sectionName = ""; sectionEdit = SectionEdit(sectionID: nil) }
                } label: { Label("New", systemImage: "plus") }
                    .help("New board (⇧⌘N) or sidebar section")
            }
        }
        .alert(sectionEdit?.sectionID == nil ? "New Section" : "Rename Section", isPresented: Binding(
            get: { sectionEdit != nil }, set: { if !$0 { sectionEdit = nil } })) {
            TextField("Name", text: $sectionName)
            Button(sectionEdit?.sectionID == nil ? "Create" : "Rename") {
                let name = sectionName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    if let id = sectionEdit?.sectionID { store.renameSection(id, to: name) } else { store.addSection(name: name) }
                }
                sectionEdit = nil
            }
            Button("Cancel", role: .cancel) { sectionEdit = nil }
        } message: {
            Text("Sections group boards in the sidebar. Move a board in with its right-click menu.")
        }
        .confirmationDialog("Delete “\(confirmDelete?.name ?? "")”?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { b in
            Button("Delete Board", role: .destructive) { store.deleteBoard(b.id) }
        } message: { b in
            Text(b.isLinear
                 ? "Removes the board from Clawban. Issues in Linear are not touched."
                 : "Deletes the board and its cards. This can't be undone.")
        }
        .confirmationDialog(confirmCompletion.map { ($0.isCompleted ? "Reopen" : "Complete") + " “\($0.name)”?" } ?? "",
                            isPresented: Binding(get: { confirmCompletion != nil }, set: { if !$0 { confirmCompletion = nil } }),
                            presenting: confirmCompletion) { b in
            if b.isCompleted {
                Button("Reopen Board") { Task { await agents.reopenBoard(b.id) } }
            } else {
                Button("Complete Board") { Task { await agents.completeBoard(b.id) } }
            }
        } message: { b in
            if b.isCompleted {
                Text(b.coordinatorThreadIDs.isEmpty ? "The board shows its own icon again."
                     : "Unsettles the mate and minion so they hear the board's updates again. Card threads stay as they are.")
            } else {
                Text(BoardCompletion.completeMessage(BoardCompletion.plan(board: b, cards: store.cards(in: b.id))))
            }
        }
    }

    /// A board dropped between rows of a list (`ids`, in order): into that list's section, before the row at `index`.
    /// The List draws the insertion line itself and clears it when the drag ends, however it ends.
    private func dropBoards(_ items: [String], into section: UUID?, ids: [UUID], at index: Int) {
        guard let drag = items.compactMap(SidebarDrag.parse).first, case .board(let moving) = drag else { return }
        store.moveBoard(moving, toSection: section, before: index < ids.count ? ids[index] : nil)
    }

    /// A section header that takes dropped boards (into the section) and, for custom sections, dropped sections
    /// (reordering them before this one).
    private func dropHeader(_ title: String, section: UUID?) -> some View {
        DropHeader(title: title, section: section)
    }
}

private struct DropHeader: View {
    @Environment(AppStore.self) private var store
    let title: String
    let section: UUID?
    @State private var targeted = false

    var body: some View {
        Text(title)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .background(targeted ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { items, _ in
                targeted = false
                guard let drag = items.compactMap(SidebarDrag.parse).first else { return false }
                switch drag {
                case .board(let id): store.moveBoard(id, toSection: section)
                case .section(let id):
                    guard let section else { return false }
                    store.moveSection(id, before: section)
                }
                return true
            } isTargeted: { targeted = $0 }
    }
}

/// The picture that follows the pointer while dragging: the name, not the raw payload text.
private struct DragChip: View {
    let text: String
    var body: some View {
        Text(text).lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}

extension SidebarView {
    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(t3Color).frame(width: 7, height: 7)
                Text(t3Text).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if linear.isSyncing {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(linear.lastError == nil ? (linear.isConfigured ? .green : .gray) : .yellow)
                        .frame(width: 7, height: 7)
                }
                Text(linearText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(linear.lastError ?? "")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }

    private var t3Color: Color {
        switch agents.t3Reachable {
        case true?: .green
        case false?: .red
        case nil: T3Client.isInstalled ? .gray : .red
        }
    }

    private var t3Text: String {
        if !T3Client.isInstalled { return "T3 Code CLI not found" }
        switch agents.t3Reachable {
        case true?: return "T3 Code connected"
        case false?: return "T3 Code not reachable"
        case nil: return "T3 Code idle"
        }
    }

    private var linearText: String {
        if !linear.isConfigured { return "Linear: add API key in Settings" }
        if linear.isSyncing { return "Syncing with Linear…" }
        if linear.lastError != nil { return "Linear sync error" }
        if let t = linear.lastSyncedAt { return "Linear synced \(t.formatted(.relative(presentation: .named)))" }
        return "Linear ready"
    }
}


/// What a sidebar drag carries: a board or a section, as text.
enum SidebarDrag {
    case board(UUID), section(UUID)

    static func board(_ id: UUID) -> String { "clawban-board:\(id.uuidString)" }
    static func section(_ id: UUID) -> String { "clawban-section:\(id.uuidString)" }

    static func parse(_ text: String) -> SidebarDrag? {
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0] {
        case "clawban-board": return .board(id)
        case "clawban-section": return .section(id)
        default: return nil
        }
    }
}
