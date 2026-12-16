import SwiftUI

struct ContentView: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.openWindow) private var openWindow
    @AppStorage(RuntimeRegistry.rexEnabledKey) private var rexEnabled = false
    @AppStorage("rexOnboardingBannerDismissed") private var rexBannerDismissed = false
    @State private var showingNewBoard = false
    @State private var showingRexOnboarding = false
    @State private var rexInstalled = false
    @State private var editingBoard: Board?
    /// New Board for a suggested mate, filled in.
    @State private var prefillBoard: BoardPrefill?
    @State private var suggestedMates = SuggestedMates()
    @State private var showingAgentSearch = false
    /// The pasted link ⌘K opens with, if it was opened by a paste.
    @State private var searchSeed = ""
    /// Read once at launch: feeding the live width back as `ideal` would fight the user's drag.
    @State private var sidebarWidth = PanelWidth.sidebar.saved()
    @State private var sidebarSaver = SidebarWidthSaver()
    @State private var history = NavigationHistory()

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView(showingNewBoard: $showingNewBoard, editingBoard: $editingBoard, prefillBoard: $prefillBoard,
                        onOpenRexOnboarding: { showingRexOnboarding = true })
                .environment(suggestedMates)
                .environment(history)
                .navigationSplitViewColumnWidth(min: PanelWidth.sidebar.min, ideal: sidebarWidth, max: PanelWidth.sidebar.max)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { Perf.hit("geo.sidebar"); sidebarSaver.resized($0) }
        } detail: {
            if let board = store.board(store.selectedBoardID) {
                VStack(spacing: 0) {
                    if Self.showsSeededRexBanner(board: board, t3Installed: T3Client.isInstalled,
                                                 rexEnabled: rexEnabled, dismissed: rexBannerDismissed,
                                                 rexInstalled: rexInstalled) {
                        Banner(
                            text: "Rex detected on this Mac — enable Rex Runtime to launch and import active Rex sessions.",
                            symbol: "terminal.fill",
                            tint: Theme.accent,
                            actionTitle: "Enable Rex…",
                            onAction: { showingRexOnboarding = true },
                            onDismiss: { rexBannerDismissed = true }
                        )
                    }
                    // No `.id(board.id)`: BoardView keeps its toolbar across boards and keeps recent canvases alive.
                    BoardView(board: board, editingBoard: $editingBoard)
                        .modifier(DetailHeaderBackground())
                }
            } else {
                let offerRex = !T3Client.isInstalled && rexInstalled
                ContentUnavailableView {
                    Label("No board", systemImage: offerRex ? "terminal" : "rectangle.3.group")
                } description: {
                    Text(offerRex
                         ? "Enable Rex Runtime to import active Rex sessions into a \"Rex Sessions\" board, or create a board."
                         : "Make a board for chores, or link one to a Linear project.")
                } actions: {
                    if offerRex {
                        Button(rexEnabled ? "Import Active Rex Sessions…" : "Use Rex Runtime…") {
                            showingRexOnboarding = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("New Board…") { showingNewBoard = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.canvas)
                .modifier(DetailHeaderBackground())
            }
        }
        .containerBackground(Theme.canvas, for: .window)
        // A window-wide toolbar background would cover the top of the sidebar's floating panel.
        // The detail column paints its own header instead.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background { WindowThemeBridge(palette: Theme.palette) }
        // The card panel lives in BoardView, over the board's trailing edge.
        .background { CloseCardPanelShortcut() }
        .background { MouseNavigationMonitor(back: { history.goBack(in: store) }, forward: { history.goForward(in: store) }) }
        // Every board or card-panel change is a place to come back to, however it was made.
        .onChange(of: NavLocation(boardID: store.selectedBoardID, cardID: store.selectedCardID), initial: true) { _, place in
            history.record(place)
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateBack)) { _ in history.goBack(in: store) }
        .onReceive(NotificationCenter.default.publisher(for: .navigateForward)) { _ in history.goForward(in: store) }
        .sheet(isPresented: $showingNewBoard) {
            BoardSettingsSheet(existing: nil)
        }
        .sheet(item: $editingBoard) { board in
            BoardSettingsSheet(existing: board)
        }
        .sheet(item: $prefillBoard) { prefill in
            BoardSettingsSheet(existing: nil, prefill: prefill)
        }
        .sheet(isPresented: $showingAgentSearch, onDismiss: { searchSeed = "" }) {
            AgentSearchSheet(initialQuery: searchSeed)
        }
        .sheet(isPresented: $showingRexOnboarding) {
            RexImportSheet(boardID: nil, onboardingMode: true)
        }
        .background { PastedLinkRouter(store: store) { text in
            guard !showingNewBoard, editingBoard == nil, prefillBoard == nil, !showingAgentSearch, !showingRexOnboarding else { return }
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
        .task(id: rexEnabled) {
            // Only probe Rex installation on T3-absent Macs so T3-only users incur zero filesystem probes (`D1`).
            guard !T3Client.isInstalled else { rexInstalled = false; return }
            rexInstalled = await Task.detached { TrustedBinaryLocator.locateRex() != nil }.value
        }
        .onDisappear { AgentSearchRequest.mainWindowShown = false }
        .onReceive(NotificationCenter.default.publisher(for: .findAgent)) { _ in
            // ⌘K toggles; it waits while another sheet is up.
            if showingAgentSearch { showingAgentSearch = false }
            else if !showingNewBoard && editingBoard == nil && !showingRexOnboarding { showingAgentSearch = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let boardID = store.selectedBoardID
            Task { await agents.refreshOnActivation(boardID: boardID) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newBoard)) { _ in showingNewBoard = true }
        .onReceive(NotificationCenter.default.publisher(for: .newTask)) { _ in
            // BoardView handles ⌘N; with no board to put a session on, the only thing to make is a board.
            if store.board(store.selectedBoardID) == nil { showingNewBoard = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editBoard)) { _ in
            editingBoard = store.board(store.selectedBoardID)
        }
    }

    /// True ONLY on T3-absent Macs when Rex is installed, not yet enabled, not dismissed, and viewing seeded unlinked `"Chores"`.
    static func showsSeededRexBanner(board: Board, t3Installed: Bool, rexEnabled: Bool,
                                     dismissed: Bool, rexInstalled: Bool) -> Bool {
        !t3Installed && !rexEnabled && !dismissed && rexInstalled
            && board.name == "Chores" && !board.hasAgentWorkspace && !board.isLinear
    }
}

/// Fills the space behind the toolbar with the theme's toolbar color, over the detail column only, so the
/// sidebar keeps its full height and rounded top corners.
private struct DetailHeaderBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 0).background(Theme.toolbar, ignoresSafeAreaEdges: [.top, .horizontal])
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
    @State private var hovering = false
    @State private var picking = false

    var body: some View {
        if let card = store.card(cardID) { rowContent(card) }
    }

    /// Click opens the thread in T3 Code; the board view is one right-click away. A To Review row's click opens its
    /// PR in Linear instead (several: a popover to pick one), with a trailing button for the thread, a sibling of
    /// the row's button so its click doesn't open the PR.
    private func rowContent(_ card: Card) -> some View {
        let prs = reviewablePRs(card)
        return HStack(spacing: 4) {
            Button {
                switch prs.count {
                case 0: Self.open(card, store: store)
                case 1: PROpener.openInLinear(prs[0].url)
                default: picking.toggle()
                }
            } label: {
                let yourTurn = store.awaitsUser(card)
                HStack(spacing: 7) {
                    if card.agent?.isWorking == true {
                        Spinner(color: Theme.sidebarMuted, size: 10, lineWidth: 1.5)
                            .frame(width: 15)
                    } else {
                        Image(systemName: card.agent?.symbol(awaitingUser: yourTurn) ?? "gearshape")
                            .uiFont(size: 12)
                            .foregroundStyle(store.needsUser(card) ? (store.hasFailedAgent(card) ? Theme.red : Theme.amber) : Theme.sidebarMuted)
                            .frame(width: 15)
                    }
                    Text(card.title)
                        .uiFont(size: 12.5)
                        .foregroundStyle(Theme.sidebarText)
                        .lineLimit(1)
                    if let status = reviewStatus(card) {
                        Spacer(minLength: 2)
                        ReviewStatusIndicators(status: status, runtime: card.agent?.effectiveRuntime ?? .t3)
                    }
                }
                // The whole row is the button, not just the icon and text.
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(agentHelp(card, prs: prs))
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                PRReviewPicker(pullRequests: prs, openPR: PROpener.openInLinear) { picking = false }.environment(agents)
            }
            if !prs.isEmpty, card.agent?.link != nil {
                Button { Self.open(card, store: store) } label: { T3Logo(size: 14) }
                    .buttonStyle(CompactIconButtonStyle())
                    .help("Open the agent session in T3 Code")
                    .accessibilityLabel("Open the agent session in T3 Code")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(hovering ? Theme.sidebarRowHover : .clear, in: RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
        .contextMenu {
            if prs.count == 1 {
                Button("Open PR in Linear") { PROpener.openInLinear(prs[0].url) }
                Button("Open PR on GitHub") { PROpener.openOnGitHub(prs[0].url) }
            }
            if let agent = card.agent, AgentOpener.canOpen(agent: agent) {
                Button(agent.effectiveRuntime == .rex ? "Open in Rex" : "Open in T3 Code") {
                    Self.open(card, store: store)
                }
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

    /// Open the agent via AgentOpener (T3 or Rex), or show its card when it has no open target.
    static func open(_ card: Card, store: AppStore) {
        Task { @MainActor in
            _ = await AgentOpener.open(card: card, store: store)
        }
    }

    /// The open PRs a To Review row's click offers, most urgent first; empty for other rows.
    private func reviewablePRs(_ card: Card) -> [PullRequestRef] {
        guard store.isToReview(card), let prs = card.agent?.pullRequests else { return [] }
        return PRLogic.reviewable(prs.map { ($0, agents.prs.box($0.url).details) })
    }

    /// PR status for a To Review row, from the details the PR cache already fetched (no extra gh calls).
    private func reviewStatus(_ card: Card) -> PRLogic.ReviewStatus? {
        guard store.isToReview(card), let prs = card.agent?.pullRequests else { return nil }
        return PRLogic.reviewStatus(prs.map { ($0, agents.prs.box($0.url).details) })
    }

    private func agentHelp(_ card: Card, prs: [PullRequestRef]) -> String {
        let canOpen = card.agent.map(AgentOpener.canOpen(agent:)) == true
        let runtimeName = card.agent?.effectiveRuntime == .rex ? "Rex" : "T3 Code"
        let action = prs.count == 1 ? "Open the PR in Linear"
            : prs.count > 1 ? "Choose which of \(prs.count) open PRs to open in Linear"
            : !canOpen ? "Show on the board"
            : "Open in \(runtimeName) (right-click to show it on the board)"
        if let status = reviewStatus(card) { return "\(status.text)\n\(action)" }
        if store.hasFailedAgent(card) {
            return "\(card.agent?.failure ?? T3Failures.genericMessage)\n\(action) to Retry there"
        }
        guard let bg = card.agent?.backgroundWork, card.agent?.isBackgroundWorking == true else { return action }
        return "\(card.agent?.effectiveRuntime == .rex ? "Rex" : "T3"): Waiting · \(AgentHold.t3Wording(bg))\n\(action)"
    }
}

/// One board row of the sidebar. Reads its board and summary only, so card churn elsewhere doesn't redraw it.
struct BoardRow: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    var boardID: UUID
    var sectionID: UUID?
    @Binding var editingBoard: Board?
    @Binding var confirmDelete: Board?
    @Binding var confirmCompletion: Board?
    @State private var hovering = false
    @State private var dropTargeted = false
    @State private var renaming = false

    private var isSelected: Bool { store.selectedBoardID == boardID }

    var body: some View {
        if let board = store.board(boardID) { rowContent(board) }
    }

    /// The icon, name and badges; only badges that ask something of the user get a color or an icon.
    /// Just the board icon and a text field while renaming.
    private func rowLabel(_ board: Board) -> some View {
        let summary = store.summary(for: board.id)
        let count = summary.openCount
        let waiting = summary.needingUserIDs.count
        return HStack(spacing: 7) {
            BoardIconView(board: board, size: 15)
                .foregroundStyle(isSelected ? Theme.sidebarText : Theme.sidebarMuted)
                .frame(width: 16)
            if renaming {
                InlineNameField(placeholder: "Board name", name: board.name) { name in
                    renaming = false
                    if let name { store.renameBoard(board.id, to: name) }
                }
                .uiFont(size: 13)
                .foregroundStyle(Theme.sidebarText)
                .padding(.vertical, -3)  // Same row height as the plain name.
                .padding(.leading, -5)
            } else {
                Text(board.name)
                    .uiFont(size: 13, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(Theme.sidebarText)
                    .lineLimit(1)
                    .opacity(board.isCompleted ? 0.6 : 1)
                Spacer(minLength: 4)
                if board.linear?.lastSyncError != nil {
                    Image(systemName: "exclamationmark.triangle.fill").uiFont(.caption2).foregroundStyle(Theme.amber)
                        .help(board.linear?.lastSyncError ?? "")
                }
                // One number says the board needs you, wherever it comes from; otherwise the open cards, in gray.
                let needs = board.inboxNeedsUserCount + waiting
                if needs > 0 {
                    Text("\(needs)")
                        .uiFont(size: 10.5, weight: .bold).foregroundStyle(Theme.onColor(Theme.amber))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Theme.amber, in: Capsule())
                        .help("\(needs) waiting for you on this board: cards and inbox items")
                } else if count > 0 {
                    Text("\(count)")
                        .uiFont(size: 11).monospacedDigit()
                        .foregroundStyle(Theme.sidebarMuted)
                        .opacity(hovering ? 0 : 1)  // The rename pencil takes its place.
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Theme.sidebarRowSelected : (hovering ? Theme.sidebarRowHover : .clear),
                    in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .top) {
            if dropTargeted {
                Capsule().fill(Theme.accent).frame(height: 2).padding(.horizontal, 4)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder
    private func rowContent(_ board: Board) -> some View {
        Group {
            if renaming {
                rowLabel(board)
            } else {
                Button { store.selectedBoardID = board.id } label: { rowLabel(board) }
                    .buttonStyle(.plain)
                    // Open the board on press, like Finder's sidebar: a Button fires on release, and a click that
                    // moved a pixel became a drag and never opened the board. A passive mouse-down listener, not a
                    // SwiftUI DragGesture: a gesture here takes the drag away from `.draggable` and boards can't move.
                    .background(MouseDownInside {
                        if store.selectedBoardID != board.id { store.selectedBoardID = board.id }
                    })
                    .draggable(SidebarDrag.board(board.id)) { DragChip(text: board.name) }
                    .overlay(alignment: .trailing) {
                        if hovering {
                            HeaderIconButton(symbol: "pencil", help: "Rename board") { renaming = true }
                                .accessibilityLabel("Rename board")
                                .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: 5))
                                .padding(.trailing, 5)
                        }
                    }
            }
        }
        .onHover { hovering = $0 }
        .dropDestination(for: String.self) { items, _ in
            dropTargeted = false
            guard let drag = items.compactMap(SidebarDrag.parse).first, case .board(let moving) = drag,
                  moving != board.id, !board.isCompleted else { return false }
            store.moveBoard(moving, toSection: sectionID, before: board.id)
            return true
        } isTargeted: { dropTargeted = $0 && !board.isCompleted }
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
    @Environment(SuggestedMates.self) private var suggested
    @Environment(NavigationHistory.self) private var history
    @Binding var showingNewBoard: Bool
    @Binding var editingBoard: Board?
    @Binding var prefillBoard: BoardPrefill?
    var onOpenRexOnboarding: () -> Void = {}
    @AppStorage(SuggestedMates.collapsedKey) private var suggestionsCollapsed = false
    @AppStorage(BoardCompletion.collapsedKey) private var completedCollapsed = true
    /// The natural height of the pinned sections' content.
    @State private var pinnedHeight: CGFloat = 0
    private static let pinnedMaxHeight: CGFloat = 240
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
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 2) {
                listContent
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.automatic)
        .scrollContentBackground(.hidden)
        .background(Theme.sidebar.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                pinnedSections
                IntegrationsFooter(onOpenRexOnboarding: onOpenRexOnboarding)
            }
        }
        // Rows scroll out of sight below the window buttons, not behind them.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 0).background(Theme.sidebar, ignoresSafeAreaEdges: .top)
        }
        .task(id: linear.isConfigured) {
            if ClawbanApp.isDemo { suggested.loadDemo() }
            guard !ClawbanApp.isDemo, !ClawbanApp.isTesting else { return }
            while !Task.isCancelled {
                await suggested.refresh(client: linear.client)
                try? await Task.sleep(for: SuggestedMates.interval)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(Theme.sidebarBorder).frame(width: 1).ignoresSafeArea()
        }
        .toolbar {
            ToolbarItemGroup {
                Button { history.goBack(in: store) } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(!history.canGoBack)
                    .help("Back (⌘[ or the mouse's back button)")
                Button { history.goForward(in: store) } label: { Label("Forward", systemImage: "chevron.right") }
                    .disabled(!history.canGoForward)
                    .help("Forward (⌘] or the mouse's forward button)")
            }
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
                let hasT3Coord = [b.mate, b.minion].compactMap { $0 }.contains { $0.effectiveRuntime == .t3 }
                Text(!hasT3Coord ? "The board shows its own icon again."
                     : "Unsettles the mate and minion so they hear the board's updates again. Card threads stay as they are.")
            } else {
                Text(BoardCompletion.completeMessage(BoardCompletion.plan(board: b, cards: store.cards(in: b.id)),
                                                     runtime: b.effectiveRuntime))
            }
        }
    }

    /// The sidebar's rows: boards, Linear boards, the user's sections, then agents. Apart from `body`,
    /// which is too slow to type-check with them inline.
    @ViewBuilder
    private var listContent: some View {
        let personal = store.boardIDs(linked: false)
        let linked = store.boardIDs(linked: true)

        dropHeader("Boards", section: nil)
        ForEach(personal, id: \.self) { id in
            BoardRow(boardID: id, sectionID: nil, editingBoard: $editingBoard,
                     confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion)
        }

        if !linked.isEmpty {
            dropHeader("Linear", section: nil).padding(.top, 10)
            ForEach(linked, id: \.self) { id in
                BoardRow(boardID: id, sectionID: nil, editingBoard: $editingBoard,
                         confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion)
            }
        }

        ForEach(store.sections) { section in
            let ids = store.boardIDs(inSection: section.id)
            dropHeader(section.name, section: section.id)
                .padding(.top, 10)
                .draggable(SidebarDrag.section(section.id)) { DragChip(text: section.name) }
                .contextMenu {
                    Button("Rename Section…") { sectionName = section.name; sectionEdit = SectionEdit(sectionID: section.id) }
                    Button("Delete Section", role: .destructive) { store.deleteSection(section.id) }
                }
            ForEach(ids, id: \.self) { id in
                BoardRow(boardID: id, sectionID: section.id, editingBoard: $editingBoard,
                         confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion)
            }
        }

        ForEach(store.agentGroups) { entry in
            HStack {
                Text("\(entry.group.title) · \(entry.ids.count)")
                    .uiFont(size: 11, weight: .semibold)
                    .foregroundStyle(Theme.sidebarMuted)
                Spacer()
                if entry.group == .recentlyFinished {
                    Button("Clear All") { store.markAllFinishesRead() }
                        .buttonStyle(.plain)
                        .uiFont(size: 11)
                        .foregroundStyle(Theme.sidebarMuted)
                        .help("Mark every finished run as seen")
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 3)

            ForEach(entry.ids, id: \.self) { AgentRow(cardID: $0) }
        }
    }

    /// Pinned under the scrolling rows: completed boards, then Linear projects the user is on that have no board yet.
    /// Both fold up. Expanded, they scroll past `pinnedMaxHeight` so they never crowd out the open boards.
    @ViewBuilder
    private var pinnedSections: some View {
        let completed = store.completedBoardIDs
        let suggestions = suggested.visible(linkedProjectIDs: store.linkedLinearProjectIDs)
        if !completed.isEmpty || !suggestions.isEmpty {
            VStack(spacing: 0) {
                Rectangle().fill(Theme.sidebarBorder).frame(height: 1)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 2) {
                        if !completed.isEmpty {
                            FoldHeader(title: "Completed · \(completed.count)", collapsed: $completedCollapsed,
                                       help: "Boards you completed. Right-click one to reopen it.")
                            if !completedCollapsed {
                                ForEach(completed, id: \.self) { id in
                                    BoardRow(boardID: id, sectionID: nil, editingBoard: $editingBoard,
                                             confirmDelete: $confirmDelete, confirmCompletion: $confirmCompletion)
                                }
                            }
                        }
                        if !suggestions.isEmpty {
                            FoldHeader(title: "Suggested Mates · \(suggestions.count)", collapsed: $suggestionsCollapsed,
                                       help: "Linear projects you're on that have no board yet.")
                            if !suggestionsCollapsed {
                                ForEach(suggestions) { SuggestedMateRow(project: $0, prefillBoard: $prefillBoard) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pinnedHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(pinnedHeight, Self.pinnedMaxHeight))
            }
            .background(Theme.sidebar)
        }
    }

    /// A section header that takes dropped boards (into the section) and, for custom sections, dropped sections
    /// (reordering them before this one).
    private func dropHeader(_ title: String, section: UUID?) -> some View {
        DropHeader(title: title, section: section)
    }
}

/// The header of a section that folds up when clicked.
private struct FoldHeader: View {
    let title: String
    @Binding var collapsed: Bool
    let help: String

    var body: some View {
        Button {
            withAnimation(Theme.springy) { collapsed.toggle() }
        } label: {
            HStack(spacing: 5) {
                Text(title).uiFont(size: 11, weight: .semibold).lineLimit(1)
                Image(systemName: "chevron.right")
                    .uiFont(size: 8, weight: .bold)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.sidebarMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(help) Click to \(collapsed ? "show" : "hide") them.")
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
    }
}

private struct DropHeader: View {
    @Environment(AppStore.self) private var store
    let title: String
    let section: UUID?
    @State private var targeted = false

    var body: some View {
        Text(title)
            .uiFont(size: 11, weight: .semibold)
            .foregroundStyle(Theme.sidebarMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(targeted ? Theme.accent.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 5))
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

/// Syncs the hosting NSWindow's background color and titlebar chrome with the active theme so
/// the titlebar and window edges match the canvas instead of showing macOS's default grey chrome.
///
/// Window appearance (`darkAqua` / `aqua`) is owned by `.preferredColorScheme(themes.colorScheme)` on the
/// scene root (`ClawbanApp`); mutating `window.appearance` here synchronously re-enters AppKit's appearance
/// propagation and ping-pongs with SwiftUI's `AppKitWindowController` when switching light/dark themes.
private struct WindowThemeBridge: NSViewRepresentable {
    var palette: ThemePalette

    func makeNSView(context: Context) -> BridgeView {
        let v = BridgeView()
        v.palette = palette
        return v
    }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.palette = palette
        view.apply()
    }

    final class BridgeView: NSView {
        var palette: ThemePalette = .classic

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            let bg = palette.toolbarColor.nsColor
            if window.backgroundColor != bg { window.backgroundColor = bg }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        }
    }
}

/// What a sidebar drag carries: a board or a section, as text.
/// Calls `action` on a plain left mouse-down inside this view, then lets the click carry on untouched, so the
/// view's buttons, `.draggable` and context menu work as before. Control-click (a context menu) is left alone.
struct MouseDownInside: NSViewRepresentable {
    var action: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.action = action }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, event.window === self.window, !event.modifierFlags.contains(.control),
                          self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return }
                    self.action()
                }
                return event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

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

/// A Linear project the user is on that has no board: click to make its board and start a mate.
/// Gray throughout, so it reads as an offer and not as one of the user's boards.
struct SuggestedMateRow: View {
    @Environment(AppStore.self) private var store
    @Environment(SuggestedMates.self) private var suggested
    var project: LinearMyProject
    @Binding var prefillBoard: BoardPrefill?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 7) {
                    Image(systemName: "sailboat").uiFont(size: 12).foregroundStyle(Theme.sidebarMuted).frame(width: 16)
                    Text(project.name).uiFont(size: 13).foregroundStyle(Theme.sidebarMuted).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(project.teams.nodes.map(\.key).joined(separator: ", "))
                        .uiFont(.caption).foregroundStyle(Theme.sidebarMuted).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Make a board for \(project.name) and start its mate")
            Button { suggested.dismiss(project.id) } label: {
                Image(systemName: "xmark").uiFont(size: 9, weight: .bold).foregroundStyle(Theme.sidebarMuted)
            }
            .buttonStyle(.plain)
            .help("Don't suggest this project")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? Theme.sidebarRowHover : Theme.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Make Board and Start Mate…", action: open)
            if let url = project.url.flatMap(URL.init(string:)) {
                Button("Open in Linear") { NSWorkspace.shared.open(url) }
            }
            Divider()
            Button("Don't Suggest") { suggested.dismiss(project.id) }
        }
    }

    private func open() {
        prefillBoard = SuggestedMates.prefill(for: project, boards: store.storage.boards)
    }
}
