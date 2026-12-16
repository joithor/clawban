import SwiftUI

struct BoardView: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Environment(ThemeStore.self) private var themes
    /// The selected board. The chrome (toolbar, sheets, panels) acts on it; canvases of recent boards stay alive behind it.
    var board: Board
    @Binding var editingBoard: Board?
    @State private var filter = BoardFilter()
    @State private var alive = AliveBoards()
    @State private var drags = BoardDragRegistry()
    @State private var addRequest: UUID?
    @State private var prPanelOpen = false
    @State private var panelLayout = CardPanelLayout()
    /// The mate panel's measured width (divider included) and its board, while it is shown and, after it
    /// closes, until it has slid out (see `mateInset`).
    @State private var mateRoom: MateRoom?
    @State private var quickTaskOpen = false
    @State private var canvasSheetOpen = false
    @State private var importTarget: ColumnTarget?
    /// A column's "New T3 Session…": the quick task sheet, placing the card in that column.
    @State private var sessionTarget: ColumnTarget?
    /// "Import T3 Session…": a thread the user started in T3 Code, as a card (in that column, or by its state).
    @State private var t3ImportTarget: ColumnTarget?
    @State private var forceT3ImportTarget: ColumnTarget?
    @State private var linkTarget: LinkTarget?
    @State private var prLabelsTarget: PRLabelsTarget?
    @State private var switchThreadTarget: PRLabelsTarget?
    @State private var resyncOpen = false

    /// The room the selected canvas leaves on its trailing edge for the mate panel, which sits beside the
    /// board in it, never over it. The room never animates (that would re-lay out the board every frame): on open
    /// the board narrows at once and the panel slides into the room; on close the panel slides out of it and the
    /// board widens once it has gone. Before the panel is measured, the board's saved width, so the first open
    /// doesn't snap a frame late.
    private var mateInset: CGFloat {
        if let room = mateRoom, room.board == board.id { return room.width }
        guard store.matePanelOpen else { return 0 }
        return PanelWidth.mate.clamp(store.matePanelWidth(for: board.id), available: panelLayout.safe.width) + 1
    }
    /// The mate takes the window instead of the board (`MatePanelState.fullView`), once the board has a mate.
    private var showsFullView: Bool { board.mate != nil && store.matePanel(for: board.id).fullView }
    /// About when `Theme.springy` (the toggle's animation) has landed.
    private static let mateSlide: Duration = .milliseconds(400)

    /// Search and Show Done for the selected board; another board's leftovers read as defaults.
    private var currentFilter: BoardFilter { filter.resolved(for: board.id) }
    private var searchBinding: Binding<String> {
        Binding(get: { currentFilter.search }, set: { var f = currentFilter; f.search = $0; filter = f })
    }
    private var showDoneBinding: Binding<Bool> {
        Binding(get: { currentFilter.showDone }, set: { var f = currentFilter; f.showDone = $0; filter = f })
    }

    var body: some View {
        let _ = Perf.hit("body.BoardView")
        @Bindable var store = store
        // Canvases of recent boards stay built and hidden, so a switch is a show/hide. The toolbar, search
        // field and sheets are one set, so switching doesn't re-lay out the window's toolbar either.
        // The mate panel sits in the room the selected canvas leaves on its trailing edge (trailing inset).
        // Only the selected canvas makes room, so opening or closing it never changes the size the hidden
        // canvases are offered.
        canvases
            // The canvas's ScrollView stretches under the next bar (safe-area expansion), so its own frame
            // is too big; the card panel docks to this area (minus the mate panel), clipped to the safe frame.
            .background {
                Color.clear
                    .padding(.trailing, mateInset)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Perf.hit("geo.canvas"); panelLayout.canvas = $0 }
            }
            .transaction(value: store.matePanelOpen) { $0.animation = nil }
            .overlay(alignment: .trailing) {
                if store.matePanelOpen && !showsFullView {
                    MatePanelColumn(board: board, editingBoard: $editingBoard, layout: panelLayout)
                        .frame(maxHeight: .infinity)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { [boardID = board.id] w in
                            Perf.hit("geo.mateWidth")
                            mateRoom = MateRoom(board: boardID, width: w)
                        }
                        .transition(.move(edge: .trailing))
                }
            }
            // The mate's full view covers the board (kept alive and as wide as before, so going back is instant).
            .overlay {
                if showsFullView { MateFullView(board: board).transition(.opacity) }
            }
            .task(id: store.matePanelOpen) {
                // Closed: keep the room until the panel has slid out of it.
                guard !store.matePanelOpen, mateRoom != nil else { return }
                try? await Task.sleep(for: Self.mateSlide)
                if !Task.isCancelled, !store.matePanelOpen { mateRoom = nil }
            }
        .background(Theme.canvas)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Perf.hit("geo.safe"); panelLayout.safe = $0 }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                NextBar(board: board)
                banners
            }
        }
        .navigationTitle(board.name)
        .onChange(of: board.id, initial: true) {
            alive.visit(board.id)
            drags.retain(Set(alive.ids))
            // What used to reset when the whole board view was rebuilt per board (search and Show Done
            // already read as defaults for the new board).
            filter = BoardFilter()
            if prPanelOpen { prPanelOpen = false }
            addRequest = nil
            // The new board's panel (open or not) is its own; a panel sliding out on the old one doesn't hold room.
            if mateRoom?.board != board.id { mateRoom = nil }
        }
        .onChange(of: store.allBoardIDs) { _, ids in
            alive.prune(keeping: Set(ids))
            drags.retain(Set(alive.ids))
        }
        .searchable(text: searchBinding, placement: .toolbar, prompt: "Filter")
        .toolbar {
            // Left to right: everything about the board itself, its PRs, the main action, then the side panel.
            ToolbarItem { boardMenu }
            if showsPRButton {
                ToolbarItem { BoardPRButton(board: board, isPresented: $prPanelOpen) }
            }
            ToolbarItem { newMenu }
            ToolbarItem {
                Toggle(isOn: Binding(get: { store.matePanelOpen || showsFullView }, set: { v in
                    withAnimation(Theme.springy) {
                        // In the full view the button goes back to the board.
                        if !v, showsFullView { store.updateMatePanel(for: board.id) { $0.fullView = false } } else { store.matePanelOpen = v }
                    }
                })) {
                    MateToolbarLabel(board: board)
                }
                .help("Mate: show or hide the chat with the agent that runs this board (⌥⌘M)")
                .keyboardShortcut("m", modifiers: [.command, .option])
            }
        }
        // These handlers exist once, so they only ever act on the selected board.
        .onReceive(NotificationCenter.default.publisher(for: .newCard)) { _ in
            let columns = board.visibleColumns(showDone: currentFilter.showDone)
            addRequest = columns.first(where: { $0.role == .todo })?.id ?? columns.first?.id
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTask)) { _ in quickTaskOpen = true }
        .sheet(isPresented: $quickTaskOpen) { QuickTaskSheet(boardID: board.id) }
        .sheet(isPresented: $canvasSheetOpen) { LinkCanvasSheet(boardID: board.id) }
        .sheet(isPresented: $resyncOpen) { DueResyncSheet(boardID: board.id) }
        .sheet(item: $sessionTarget) { target in QuickTaskSheet(boardID: board.id, columnID: target.columnID) }
        // No column: the card goes to To Do (or, on a Linear board, the issue's status column).
        .onReceive(NotificationCenter.default.publisher(for: .importLinearIssue)) { _ in
            importTarget = ColumnTarget(columnID: nil)
        }
        .sheet(item: $importTarget) { target in LinearImportSheet(boardID: board.id, columnID: target.columnID) }
        .onReceive(NotificationCenter.default.publisher(for: .importT3Session)) { _ in
            t3ImportTarget = ColumnTarget(columnID: nil)
        }
        .sheet(item: $t3ImportTarget) { target in
            if RuntimeRegistry.interactiveRuntime(for: board) == .rex {
                RexImportSheet(boardID: board.id, columnID: target.columnID)
            } else {
                T3ImportSheet(boardID: board.id, columnID: target.columnID)
            }
        }
        .sheet(item: $forceT3ImportTarget) { target in
            T3ImportSheet(boardID: board.id, columnID: target.columnID)
        }
        // A card's "Link Linear Ticket…" (context menu): only this board's cards.
        .onReceive(NotificationCenter.default.publisher(for: .linkLinearIssue)) { note in
            guard let id = note.object as? UUID, store.card(id)?.boardID == board.id else { return }
            linkTarget = LinkTarget(cardID: id)
        }
        .sheet(item: $linkTarget) { target in LinkLinearIssueSheet(cardID: target.cardID) }
        // A card's "PR Labels…" (context menu): only this board's cards.
        .onReceive(NotificationCenter.default.publisher(for: .editCardPRLabels)) { note in
            guard let id = note.object as? UUID, store.card(id)?.boardID == board.id else { return }
            prLabelsTarget = PRLabelsTarget(cardID: id)
        }
        .sheet(item: $prLabelsTarget) { target in CardPRLabelsSheet(cardID: target.cardID) }
        // A card's "Switch Thread…" (context menu): only this board's cards.
        .onReceive(NotificationCenter.default.publisher(for: .switchCardThread)) { note in
            guard let id = note.object as? UUID, store.card(id)?.boardID == board.id else { return }
            switchThreadTarget = PRLabelsTarget(cardID: id)
        }
        .sheet(item: $switchThreadTarget) { target in ThreadSwitchSheet(cardID: target.cardID) }
    }

    /// "⋯": what you do to the board as a whole, and rarely.
    private var boardMenu: some View {
        Menu {
            Toggle(isOn: showDoneBinding.animation(Theme.springy)) { Text("Show Done Column") }
            Divider()
            if board.isLinear {
                Button { Task { await linear.sync(boardID: board.id) } } label: {
                    Label(linear.isSyncing ? "Syncing with Linear…" : "Sync with Linear", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!linear.isConfigured || linear.isSyncing)
            }
            if let url = linearURL {
                Link(destination: url) { Label("Open in Linear", systemImage: "arrow.up.right.square") }
            }
            if board.dueToday != nil {
                Button { resyncOpen = true } label: { Label("Check Linear for Missing Tickets…", systemImage: "arrow.triangle.2.circlepath") }
            }
            BoardCanvasMenu(board: board) { canvasSheetOpen = true }
            Divider()
            Button { editingBoard = board } label: { Label("Board Settings…", systemImage: "slider.horizontal.3") }
        } label: {
            Label("Board Options", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("Board options: Done column, Linear, canvases and settings")
    }

    /// The main action: a click starts a session, the arrow has the other ways to add a card.
    private var newMenu: some View {
        let isRexBoard = RuntimeRegistry.interactiveRuntime(for: board) == .rex
        let showMixedImport = isRexBoard && T3Client.isInstalled && !board.hasAgentWorkspace
        return Menu {
            Button(isRexBoard ? "New Rex Session…" : "New T3 Session…") { quickTaskOpen = true }
            Button("New Card") { NotificationCenter.default.post(name: .newCard, object: nil) }
            Divider()
            Button(isRexBoard ? "Import Rex Session…" : "Import T3 Session…") { t3ImportTarget = ColumnTarget(columnID: nil) }
            if showMixedImport {
                Button("Import T3 Session…") { forceT3ImportTarget = ColumnTarget(columnID: nil) }
            }
            Button("Import Linear Issue…") { importTarget = ColumnTarget(columnID: nil) }
        } label: {
            Label("New Session", systemImage: "plus").labelStyle(.titleAndIcon)
        } primaryAction: {
            quickTaskOpen = true
        }
        .help(isRexBoard
              ? "New Rex Session: start a coding agent in Rex on its own card, or make a new board (⌘N)"
              : "New T3 Session: start a coding agent on its own card, or make a new board (⌘N)")
    }

    /// The pull request button shows once the board can have agent PRs.
    private var showsPRButton: Bool { board.hasAgentWorkspace || store.summary(for: board.id).hasAgentOrT3 }

    /// The selected board's canvas on top of the kept-alive ones.
    private var canvases: some View {
        ZStack(alignment: .topLeading) {
            ForEach(alive.rendered(selected: board.id), id: \.self) { id in
                if let b = store.board(id) {
                    let active = id == board.id
                    let f = active ? currentFilter : BoardFilter(boardID: id)
                    let mission = Missions.boardFilter(store.matePanel(for: id).filterMissionID, in: b.allMissions)?.id
                    // Each canvas runs in its own view graph, so animations elsewhere (the mate panel
                    // sliding) don't tick the hidden canvases' attributes every frame.
                    IsolatedCanvasHost(active: active, content:
                        BoardCanvas(board: b, drag: drags.drag(for: id),
                                    search: f.search, showDone: f.showDone, missionFilter: mission, isActive: active,
                                    addRequest: $addRequest,
                                    onImport: { importTarget = ColumnTarget(columnID: $0) },
                                    onNewSession: { sessionTarget = ColumnTarget(columnID: $0) },
                                    onImportSession: { t3ImportTarget = ColumnTarget(columnID: $0) },
                                    onImportT3Session: { forceT3ImportTarget = ColumnTarget(columnID: $0) })
                            .equatable()
                            .environment(store)
                            .environment(agents)
                            .environment(linear)
                            .environment(themes)
                            .preferredColorScheme(themes.colorScheme)
                            .tint(themes.palette.accent))
                    // Outside the hosting view, so the canvas takes its new size in the same layout pass as
                    // the panel, not whenever the hosted graph next updates.
                    .padding(.trailing, active ? mateInset : 0)
                    .animation(nil, value: mateInset)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .zIndex(active ? 1 : 0)
                }
            }
        }
    }

    private var linearURL: URL? {
        // Issue URLs look like https://linear.app/<workspace>/issue/KEY-1/…; reuse the workspace.
        guard let l = board.linear,
              let issueURL = store.summary(for: board.id).firstLinearURL.flatMap({ URL(string: $0) }),
              let ws = issueURL.pathComponents.dropFirst().first else { return nil }
        return URL(string: "https://linear.app/\(ws)/team/\(l.teamKey)/all")
    }

    @ViewBuilder
    private var banners: some View {
        if board.isLinear && !linear.isConfigured {
            Banner(text: "Connect Linear in Settings (⌘,) to sync this board.", symbol: "key.fill", tint: Theme.amber)
        } else if let err = board.linear?.lastSyncError {
            Banner(text: err.contains("Linear refused") ? err : "Linear sync failed: \(err)", symbol: "exclamationmark.triangle.fill", tint: Theme.amber)
        }
        if let err = agents.lastError {
            let mentionsT3 = err.localizedCaseInsensitiveContains("t3") || err.localizedCaseInsensitiveContains("thread")
            let isRexErr = !mentionsT3 && (board.rex != nil || err.localizedCaseInsensitiveContains("rex"))
            let offersRexLaunch = isRexErr && (agents.rexReachable == false
                                               || err.localizedCaseInsensitiveContains("not running")
                                               || err.localizedCaseInsensitiveContains("remote control")
                                               || err.localizedCaseInsensitiveContains("not reachable")
                                               || err.localizedCaseInsensitiveContains("connect")
                                               || err.localizedCaseInsensitiveContains("daemon"))
            Banner(
                text: isRexErr ? "Rex: \(err)" : "T3 Code: \(err)",
                symbol: "exclamationmark.octagon.fill",
                tint: Theme.red,
                actionTitle: offersRexLaunch ? (err.localizedCaseInsensitiveContains("remote control") ? "Enable Remote Control" : "Start Rex") : nil,
                onAction: offersRexLaunch ? { Self.openRexApp() } : nil
            )
        }
        if let notice = store.notice {
            let isRemoteControl = notice.localizedCaseInsensitiveContains("remote control")
            Banner(
                text: notice,
                symbol: isRemoteControl ? "exclamationmark.triangle.fill" : "link.badge.plus",
                tint: Theme.amber,
                actionTitle: isRemoteControl ? "Open Rex" : nil,
                onAction: isRemoteControl ? { Self.openRexApp() } : nil,
                onDismiss: { store.notice = nil }
            )
        }
    }

    private static func openRexApp() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexClient.rexAppBundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

/// The room a board's mate panel takes beside it: the panel's measured width, divider included.
private struct MateRoom: Equatable {
    var board: UUID
    var width: CGFloat
}

struct Banner: View {
    var text: String
    var symbol: String
    var tint: Color
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil
    /// When set, the banner shows a close button.
    var onDismiss: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            Label(text, systemImage: symbol)
                .uiFont(.callout)
                .foregroundStyle(tint)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(CardButtonStyle(tint: tint, prominent: true))
                    .fixedSize()
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").uiFont(size: 10, weight: .semibold).foregroundStyle(tint)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(tint.opacity(0.1))
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

// MARK: Mission filter

/// "Mission: <title> · N cards ✕" while the board shows only one mission's cards; ✕ shows them all again. Its own
/// view, reading only the board's layout, so the next bar doesn't re-evaluate for it.
struct MissionFilterChip: View {
    @Environment(AppStore.self) private var store
    var board: Board

    var body: some View {
        let state = store.matePanel(for: board.id)
        if !state.fullView, let m = Missions.boardFilter(state.filterMissionID, in: board.allMissions) {
            let done = Set(board.columns.filter { $0.role == .done }.map(\.id))
            let counts = board.columns.map { ($0.id, store.cardIDs(in: board.id, column: $0.id, mission: m.id).count) }
            let total = counts.reduce(0) { $0 + $1.1 }
            let finished = counts.filter { done.contains($0.0) }.reduce(0) { $0 + $1.1 }
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                Text("Mission: \(m.title)").fontWeight(.semibold)
                Text("· \(total) card\(total == 1 ? "" : "s")" + (finished > 0 ? ", \(finished) done" : ""))
                Button {
                    store.updateMatePanel(for: board.id) { $0.filterMissionID = nil }
                } label: {
                    Image(systemName: "xmark").uiFont(size: 9, weight: .bold)
                }
                .buttonStyle(.plain)
                .help("Show every card again")
                .accessibilityLabel("Clear mission filter")
            }
            .foregroundStyle(Theme.green)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.green.opacity(0.12)))
            .help("The board shows only this mission's cards")
        }
    }
}

// MARK: Column

struct ColumnView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.uiTextScale) private var textScale
    var board: Board
    var column: BoardColumn
    var cardIDs: [UUID]
    var drag: BoardDragController
    var visibleCards: (UUID) -> [Card]
    /// The columns on screen in order, so moves step past exactly one visible neighbour.
    var shownColumnIDs: [UUID]
    @Binding var addRequest: UUID?
    /// The lifted copy shown while this column is dragged: reports no frames.
    var floating = false
    /// Opens the Linear import sheet for this column.
    var onImport: (UUID) -> Void = { _ in }
    var onNewSession: (UUID) -> Void = { _ in }
    var onImportSession: (UUID) -> Void = { _ in }
    var onImportT3Session: (UUID) -> Void = { _ in }

    @State private var adding = false
    @State private var newTitle = ""
    /// Non-nil while the column's name is edited: the store to save to (see `CardTitle.editing`).
    @State private var renaming: AppStore?
    @FocusState private var fieldFocused: Bool

    private var isTarget: Bool { drag.isDragging && drag.targetColumn == column.id }
    private var otherCount: Int { cardIDs.filter { $0 != drag.cardID }.count }

    var body: some View {
        let _ = Perf.hit("body.ColumnView")
        Group {
            if column.collapsed == true { collapsed } else { expanded }
        }
        .background { if !floating { FrameProbe(registry: drag.frames, role: .column(column.id)) } }
        .onChange(of: addRequest) { _, req in
            if req == column.id { adding = true; addRequest = nil }
        }
        // A hidden canvas can't keep a text field focused.
        .background(CancelWhenInactive { adding = false; newTitle = "" })
    }

    private var expanded: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView(.vertical) {
                // Lazy: a long column only lays out the cards on screen (switching to a 70-card board was
                // sizing every card). Drag hit-testing copes with cards that have no frame yet.
                LazyVStack(spacing: 0) {
                    let gapIndex = isTarget ? drag.targetIndex : -1
                    let dragID = drag.cardID
                    // Cards the claw is still coming for keep their place here until it lifts them.
                    let leaving = floating ? [:] : drag.flights.gaps(in: column.id, cardIDs: cardIDs)
                    let dragPosition = dragID.flatMap { id in cardIDs.firstIndex(of: id) }
                    ForEach(Array(cardIDs.enumerated()), id: \.element) { position, cardID in
                        // Index among the cards without the dragged one: what the drop gap is measured in.
                        let sourceIndex = position - ((dragPosition ?? Int.max) < position ? 1 : 0)
                        if gapIndex >= 0, cardID != dragID, sourceIndex == gapIndex {
                            DropGap(height: drag.cardSize.height, color: Theme.accent).padding(.bottom, BoardDragController.spacing)
                        }
                        if let height = leaving[cardID] { Color.clear.frame(height: height).transition(.identity) }
                        CardRowView(cardID: cardID, board: board, drag: drag, floating: floating, sourceIndex: sourceIndex,
                                   visibleCards: visibleCards)
                    }
                    if isTarget && gapIndex >= otherCount {
                        DropGap(height: drag.cardSize.height, color: Theme.accent).padding(.bottom, BoardDragController.spacing)
                    }
                    if let height = leaving[nil] { Color.clear.frame(height: height).transition(.identity) }
                    if cardIDs.isEmpty && !isTarget && leaving.isEmpty {
                        emptyHint
                    }
                    addCard
                }
                .padding(.horizontal, 8)
                // A hovered card lifts and its border and shadow grow; without room above, the scroll view clipped
                // the top card's top edge.
                .padding(.top, 4)
                .padding(.bottom, 10)
                .animation(Theme.springy, value: cardIDs)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 292 * textScale)  // Wider with ⌘+ so cards keep their shape
        .frame(maxHeight: .infinity, alignment: .top)
        .background(ColumnBackground(column: column))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isTarget ? Theme.accent.opacity(0.55) : Theme.hairline, lineWidth: isTarget ? 1.2 : 1))
        .animation(Theme.snappy, value: isTarget)
    }

    private var header: some View {
        HStack(spacing: 7) {
            HeaderBlock(column: column, flights: drag.flights)
            if let target = renaming {
                InlineNameField(placeholder: "Column name", name: column.name) { name in
                    renaming = nil
                    if let name { target.renameColumn(column.id, boardID: board.id, to: name) }
                }
                .uiFont(size: 13, weight: .semibold).foregroundStyle(Theme.text)
                .padding(.vertical, -3)  // Same header height as the plain name.
            } else {
                Text(column.name).uiFont(size: 13, weight: .semibold).foregroundStyle(Theme.text)
            }
            Text("\(cardIDs.count)").uiFont(size: 12, weight: .medium).foregroundStyle(Theme.textFaint)
                .contentTransition(.numericText())
                .animation(Theme.snappy, value: cardIDs.count)
            Spacer()
            // A Linear board's columns are the team's workflow states: their names come from Linear.
            if !board.isLinear, renaming == nil {
                HoverPencil(help: "Rename column") { renaming = store }
            }
            let isRexBoard = RuntimeRegistry.interactiveRuntime(for: board) == .rex
            let showMixedImport = isRexBoard && T3Client.isInstalled && !board.hasAgentWorkspace
            HeaderIconButton(symbol: "plus",
                             help: isRexBoard ? "New or imported Rex session, card, or Linear import"
                                              : "New or imported T3 session, card, or Linear import") {
                var choices = [
                    MenuChoice(title: isRexBoard ? "New Rex Session…" : "New T3 Session…") { onNewSession(column.id) },
                    MenuChoice(title: isRexBoard ? "Import Rex Session…" : "Import T3 Session…") { onImportSession(column.id) },
                ]
                if showMixedImport {
                    choices.append(MenuChoice(title: "Import T3 Session…") { onImportT3Session(column.id) })
                }
                choices.append(contentsOf: [
                    MenuChoice(title: "New Card") { adding = true },
                    MenuChoice(title: "Import from Linear…") { onImport(column.id) },
                ])
                MenuChoice.popUp(choices)
            }
            HeaderIconButton(symbol: "arrow.right.and.line.vertical.and.arrow.left", help: "Collapse column") { setCollapsed(true) }
        }
        .padding(.horizontal, 12)
        .padding(.top, 13)
        .padding(.bottom, 6)   // The other 4 pt are inside the scroll view, room for a hovered card's lift.
        .modifier(HoverScope())
        .pointerStyle(drag.isDraggingColumn ? .grabActive : .grabIdle)
        .gesture(columnDrag)
        .contextMenu { columnMenu }
    }

    /// Dragging the header (or the collapsed strip) reorders columns.
    private var columnDrag: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(BoardDragController.space))
            .onChanged { value in
                guard renaming == nil else { return }  // Dragging inside the name field selects text.
                drag.columnDragChanged(column.id, shown: shownColumnIDs, start: value.startLocation, location: value.location)
            }
            .onEnded { _ in
                let shown = Set(shownColumnIDs)
                drag.columnDragEnded { id, index in
                    store.moveColumn(boardID: board.id, columnID: id, toShownIndex: index, among: shown)
                }
            }
    }

    @ViewBuilder
    private var columnMenu: some View {
        Button("Move Left", systemImage: "arrow.left") { move(by: -1) }
            .disabled(!store.canMoveColumn(boardID: board.id, columnID: column.id, by: -1, among: Set(shownColumnIDs)))
        Button("Move Right", systemImage: "arrow.right") { move(by: 1) }
            .disabled(!store.canMoveColumn(boardID: board.id, columnID: column.id, by: 1, among: Set(shownColumnIDs)))
        Divider()
        if column.collapsed == true {
            Button("Expand Column", systemImage: "arrow.left.and.line.vertical.and.arrow.right") { setCollapsed(false) }
        } else {
            Button("Collapse Column", systemImage: "arrow.right.and.line.vertical.and.arrow.left") { setCollapsed(true) }
        }
    }

    private func move(by offset: Int) {
        withAnimation(Theme.springy) {
            _ = store.moveColumn(boardID: board.id, columnID: column.id, by: offset, among: Set(shownColumnIDs))
        }
    }

    private var collapsed: some View {
        VStack(spacing: 10) {
            HeaderIconButton(symbol: "arrow.left.and.line.vertical.and.arrow.right", help: "Expand column") { setCollapsed(false) }
            HeaderBlock(column: column, flights: drag.flights)
            Text("\(cardIDs.count)").uiFont(size: 12, weight: .semibold).foregroundStyle(Theme.textDim)
            Text(column.name)
                .uiFont(size: 13, weight: .semibold)
                .foregroundStyle(Theme.text)
                .fixedSize()
                .frame(width: 18, height: 140, alignment: .center)
                .rotationEffect(.degrees(90))
            Spacer()
        }
        .padding(.top, 12)
        .frame(width: 42)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(ColumnBackground(column: column))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isTarget ? Theme.accent.opacity(0.7) : Theme.hairline, lineWidth: isTarget ? 1.4 : 1))
        .contentShape(Rectangle())
        .pointerStyle(drag.isDraggingColumn ? .grabActive : .grabIdle)
        .onTapGesture { if !drag.isDraggingColumn { setCollapsed(false) } }
        .gesture(columnDrag)
        .contextMenu { columnMenu }
    }

    private func setCollapsed(_ value: Bool) {
        guard var b = store.board(board.id), let i = b.columns.firstIndex(where: { $0.id == column.id }) else { return }
        b.columns[i].collapsed = value ? true : nil
        withAnimation(Theme.springy) { store.updateBoard(b) }
    }

    private var emptyHint: some View {
        Text("No cards")
            .uiFont(size: 12)
            .foregroundStyle(Theme.textFaint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
            .padding(.bottom, BoardDragController.spacing)
    }

    @ViewBuilder
    private var addCard: some View {
        if adding {
            TextField("Card title", text: $newTitle, axis: .vertical)
                .textFieldStyle(.plain)
                .uiFont(size: 13)
                .lineLimit(1...4)
                .padding(10)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.accent.opacity(0.6), lineWidth: 1))
                .focused($fieldFocused)
                .onAppear { fieldFocused = true }
                .onSubmit {
                    if PRCardTitle.isPRLink(newTitle) {
                        // A pasted PR link is titled with the PR's name; gh is asked off the main thread.
                        let link = newTitle
                        newTitle = ""
                        Task {
                            let title = await PRCardTitle.title(forLink: link) ?? link
                            withAnimation(Theme.springy) { _ = store.addCard(title: title, boardID: board.id, columnID: column.id) }
                        }
                    } else {
                        withAnimation(Theme.springy) {
                            if store.addCard(title: newTitle, boardID: board.id, columnID: column.id) != nil { newTitle = "" }
                        }
                    }
                    fieldFocused = true
                }
                .onExitCommand { newTitle = ""; adding = false }
                .onChange(of: fieldFocused) { _, focused in
                    if !focused && newTitle.trimmingCharacters(in: .whitespaces).isEmpty { adding = false }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
        } else {
            AddCardButton(onImport: { onImport(column.id) }) { adding = true }
        }
    }
}

/// One card in a column. Reads only its own card from the store, so a card's agent changing re-evaluates this
/// row (and its equatable CardView) and not the column or its siblings.
struct CardRowView: View {
    @Environment(AppStore.self) private var store
    var cardID: UUID
    var board: Board
    var drag: BoardDragController
    var floating: Bool
    var sourceIndex: Int
    var visibleCards: (UUID) -> [Card]

    var body: some View {
        let _ = Perf.hit("body.CardRowView")
        if let card = store.card(cardID) {
            let isDragged = drag.cardID == cardID
            let isCarried = !isDragged && drag.flights.carries(cardID)
            CardView(card: card, board: board, isSelected: store.selectedCardID == cardID,
                     relations: store.summary(for: board.id).relations[cardID])
                .equatable()
                .background { if !floating { FrameProbe(registry: drag.frames, role: .card(cardID)) } }
                .opacity(isDragged || isCarried ? 0 : 1)
                .overlay { if isCarried { LandingOutline(color: Theme.accent) } }
                .frame(height: isDragged ? 0 : nil, alignment: .top)
                .padding(.bottom, isDragged ? 0 : BoardDragController.spacing)
                .transition(.asymmetric(insertion: .scale(scale: 0.94).combined(with: .opacity),
                                        removal: .scale(scale: 0.94).combined(with: .opacity)))
                .modifier(MateMentionHint(active: !floating && store.matePanelOpen))
                .onTapGesture {
                    guard store.editingTitleCardID != cardID else { return }
                    // ⌘-click with the mate panel open: mention the card in the chat instead of opening it.
                    if store.matePanelOpen, NSEvent.modifierFlags.contains(.command) {
                        // The Canvas tab has no composer: show the chat.
                        if store.matePanel(for: board.id).tab == .canvas {
                            store.updateMatePanel(for: board.id) { $0.tab = .chat }
                        }
                        store.mateMentionRequest = MateMentionRequest(cardID: cardID)
                    } else {
                        store.selectedCardID = cardID
                    }
                }
                // The card's details open as a popover on the card itself; Esc or a click elsewhere closes it.
                .popover(isPresented: floating ? .constant(false) : Binding(
                    get: { store.selectedCardID == cardID },
                    set: { if !$0, store.selectedCardID == cardID { store.selectedCardID = nil } }),
                         arrowEdge: .trailing) {
                    CardDetailView(cardID: cardID)
                }
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named(BoardDragController.space))
                        .onChanged { value in
                            // Dragging inside the title field selects text.
                            guard store.editingTitleCardID != cardID else { return }
                            if !drag.isDragging, let card = store.card(cardID) {
                                drag.begin(card: card, sourceIndex: sourceIndex, location: value.startLocation)
                            }
                            drag.move(to: value.location, visibleCards: visibleCards)
                        }
                        .onEnded { _ in
                            drag.end { id, columnID, index in
                                let list = visibleCards(columnID).filter { $0.id != id }
                                store.moveCard(id, toColumn: columnID, before: index < list.count ? list[index].id : nil,
                                              byUser: true, dropped: true)
                            }
                        })
        }
    }
}

/// The lifted column that follows the pointer during a column drag. Its own view, so pointer moves
/// re-render only this and not the board.
struct FloatingColumn: View {
    var board: Board
    var column: BoardColumn
    var cardIDs: [UUID]
    var drag: BoardDragController
    var visibleCards: (UUID) -> [Card]

    var body: some View {
        ColumnView(board: board, column: column, cardIDs: cardIDs, drag: drag, visibleCards: visibleCards,
                   shownColumnIDs: [], addRequest: .constant(nil), floating: true)
            .frame(width: drag.columnStart.width, height: drag.columnStart.height)
            .scaleEffect(drag.columnSettling ? 1 : 1.025)
            .shadow(color: .black.opacity(Theme.shadowOpacity(drag.columnSettling ? 0.25 : 0.55)),
                    radius: drag.columnSettling ? 3 : 22, y: drag.columnSettling ? 1 : 14)
            .offset(x: drag.columnX, y: drag.columnStart.minY)
            .allowsHitTesting(false)
    }
}

struct HeaderIconButton: View {
    var symbol: String
    var help: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .uiFont(size: 11, weight: .semibold)
                .foregroundStyle(hovering ? Theme.text : Theme.textFaint)
                .frame(width: 22, height: 22)
                .background(Theme.ink.opacity(hovering ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)  // Over a draggable header, buttons keep the arrow.
        .onHover { hovering = $0 }
        .animation(Theme.snappy, value: hovering)
        .help(help)
    }
}

struct AddCardButton: View {
    /// Shows a small import icon at the trailing edge when set.
    var onImport: (() -> Void)? = nil
    var action: () -> Void
    @State private var hovering = false
    @State private var hoveringImport = false
    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 6) {
                    Image(systemName: "plus").uiFont(size: 11, weight: .semibold)
                    Text("Add card").uiFont(size: 12.5)
                    Spacer()
                }
                .padding(.leading, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(hovering && !hoveringImport ? Theme.text : Theme.textFaint)
            if let onImport {
                Button(action: onImport) {
                    Image(systemName: "square.and.arrow.down")
                        .uiFont(size: 11, weight: .semibold)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(hoveringImport ? Theme.text : Theme.textFaint)
                .opacity(hovering ? 1 : 0.6)
                .onHover { hoveringImport = $0 }
                .help("Import from Linear…")
                .padding(.trailing, 4)
            }
        }
        .background(Theme.ink.opacity(hovering ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
        .animation(Theme.snappy, value: hovering)
        .animation(Theme.snappy, value: hoveringImport)
    }
}

// MARK: Card

struct CardView: View, Equatable {
    @Environment(AgentMonitor.self) private var agents
    /// Only written (Answer opens the card's popover), so it adds no dependency to the body.
    @Environment(AppStore.self) private var store
    var card: Card
    var board: Board
    var floating = false
    var isSelected = false
    /// This card's parent and subtasks, from the board's `BoardSummary.relations`; nil for a card with neither.
    var relations: CardRelations?

    /// With `.equatable()`: a parent re-evaluating with the same card doesn't re-run the body. Of the board only what
    /// a card renders counts (its columns, T3 project and whether it's a Linear board), so sync stamps and
    /// the like don't redraw every card.
    nonisolated static func == (a: CardView, b: CardView) -> Bool {
        a.card == b.card && a.floating == b.floating && a.isSelected == b.isSelected && a.relations == b.relations
            && a.board.id == b.board.id && a.board.columns == b.board.columns && a.board.t3 == b.board.t3
            && a.board.rex == b.board.rex && a.board.isLinear == b.board.isLinear
    }

    private var starting: Bool { agents.startingCardIDs.contains(card.id) }
    private var role: ColumnRole? { board.columns.first { $0.id == card.columnID }?.role }
    private var isDone: Bool { role == .done || role == .canceled }
    /// The agent finished and handed the work back: shown like needs-input.
    private var yourTurn: Bool { board.awaitsUser(card) }
    /// The agent's run failed (not settled, not in Done/Canceled): shown in red until it's retried in T3.
    private var failed: Bool { board.hasFailedAgent(card) }
    private var hasProject: Bool { AppStore.effectiveWorkspaceRoot(card, board) != nil }

    var body: some View {
        let _ = Perf.hit("body.CardView")
        VStack(alignment: .leading, spacing: 7) {
            titleRow
            statusRow
            if let relations { HStack(spacing: 5) { SubtaskChips(relations: relations) } }
            details
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Hover state lives in the chrome, so pointer moves restyle only the card's frame: the content
        // above isn't re-evaluated, and the shadow is on the plain background shape, not on the content.
        .modifier(CardChrome(floating: floating, isSelected: isSelected, special: specialBorder, working: working,
                             statusTint: board.columns.first { $0.id == card.columnID }.map(Theme.accent(for:))))
        .contentShape(RoundedRectangle(cornerRadius: 9))
        // Animate only what the card shows changing, not every polled field (last message, visit times…): an
        // animated transaction re-lays out the whole canvas every frame for its duration.
        .animation(.smooth(duration: 0.35), value: card.agent.map(AgentLook.init))
        .animation(.smooth(duration: 0.35), value: starting)
        .contextMenu { CardMenu(card: card, board: board) }
    }

    /// An agent is on it right now: the card lights up in the claw's color. Not while it waits on the user or on checks.
    private var working: Bool { starting || need == nil && card.agent?.status.isActive == true }

    private var need: NeedsYou? { NeedsYou.of(card, on: board) }

    /// Only a card that waits on the user has a colored border; nil for the plain one.
    private var specialBorder: Color? {
        need.map { ($0.failed ? Theme.red : Theme.amber).opacity(0.8) }
    }

    private var titleRow: some View {
        HStack(alignment: .top, spacing: 6) {
            CardTitle(card: card, board: board, isDone: isDone)
            if card.isHandsOff {
                Chip(text: "You", symbol: "hand.raised")
                    .help("Hands-off: you handle this card; the mate leaves it alone")
            }
            if card.agent != nil && !card.movesWithAgent && autoMove {
                Image(systemName: "pin.fill").uiFont(size: 10).foregroundStyle(Theme.textFaint)
                    .help(card.autoMoveOffByMove == true ? "Auto-move off: this card was reopened out of Done, so it goes back to Done only by hand"
                                                          : "Auto-move off: this card stays where you put it")
            }
            if let col = AppStore.pinnedLinearColumn(card, board) {
                Chip(text: "Linear: \(col.name)", tint: Theme.textFaint, symbol: "pin")
                    .help("Auto-move is off, so Clawban kept this card here. Linear has it in \(col.name). "
                          + "Move the card to set Linear, or turn auto-move back on to follow Linear.")
            }
            if let l = card.linearIssue {
                if let a = l.assignee {
                    AssigneeAvatar(assignee: a, size: 16)
                        .help(a.isYou ? "Assigned to you in Linear" : "Assigned to \(a.name) in Linear")
                } else {
                    Image(systemName: "person.crop.circle.dashed").font(.system(size: 13)).foregroundStyle(Theme.textFaint)
                        .help("Unassigned in Linear")
                }
            }
            if let l = card.linearIssue, URL(string: l.url) != nil {
                Button { LinearOpener.open(url: l.url, identifier: l.identifier) } label: {
                    Image(systemName: "arrow.up.right.square").uiFont(size: 11).foregroundStyle(Theme.textFaint)
                }
                .buttonStyle(.plain)
                .opacity(0.6)
            } else if card.isLocalOnly && board.isLinear {
                Chip(text: "Local", symbol: "icloud.slash")
                    .help("Not synced to Linear")
            } else if card.dirty && board.isLinear {
                Image(systemName: "icloud.and.arrow.up").uiFont(size: 11).foregroundStyle(Theme.textFaint)
                    .help("Not yet in Linear")
            }
        }
    }

    /// Id, priority, labels and due date as one line of gray text.
    @ViewBuilder
    private var details: some View {
        let text = CardDetails.text(card)
        let canStart = card.agent == nil && hasProject && !isDone && !starting
        if !text.isEmpty || canStart {
            HStack(spacing: 6) {
                Text(text).lineLimit(1).truncationMode(.tail)
                    .uiFont(size: 11).foregroundStyle(Theme.textFaint)
                Spacer(minLength: 0)
                if canStart { StartButton { Task { await agents.startAgent(cardID: card.id) } } }
            }
        }
    }

    /// One sentence on where the agent is, with what you can do about it beside it.
    @ViewBuilder
    private var statusRow: some View {
        if starting {
            HStack(spacing: 6) {
                AgentClaw(color: Theme.working)
                Text((card.effectiveRuntime ?? board.effectiveRuntime) == .rex
                     ? "Starting agent in Rex…" : "Starting agent in T3…")
            }
            .uiFont(size: 12)
            .foregroundStyle(Theme.working)
        } else if let a = card.agent {
            // A card that waits on the user gives its sentence the whole width, with the buttons below it.
            let layout = need == nil ? AnyLayout(HStackLayout(alignment: .center, spacing: 6))
                                     : AnyLayout(VStackLayout(alignment: .leading, spacing: 9))
            layout {
                status(a).uiFont(size: 12).foregroundStyle(Theme.textDim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                actions(a)
            }
            .padding(.bottom, need == nil ? 0 : 2)
        }
    }

    @ViewBuilder
    private func status(_ a: CardAgent) -> some View {
        if let need {
            VStack(alignment: .leading, spacing: 2) {
                Text(need.headline).fontWeight(.semibold).foregroundStyle(Theme.text)
                if let detail = need.detail { Text(detail).lineLimit(2) }
            }
            .help(need.failed
                  ? (a.failure ?? T3Failures.genericMessage) + "\n\n" + T3Failures.suggestedFix(a.failure, branch: a.branch)
                  : yourTurn ? YourTurn.help : need.detail ?? need.headline)
        } else if let hold = AgentHold.reason(a, column: board.columns.first { $0.id == card.columnID }?.name,
                                              nextColumn: AgentHold.nextColumn(a, board: board, autoMove: autoMove && card.movesWithAgent)) {
            // Still working (running, or T3 holds the thread, e.g. watching its PR): say why the card
            // hasn't moved on, ahead of the PR line.
            VStack(alignment: .leading, spacing: 4) {
                AgentHoldLine(reason: hold, startedAt: a.startedAt)
                if !a.pullRequests.isEmpty { CardPRLine(card: card) }
            }
        } else if a.status.isFinishedBadly {
            Text(a.status == .missing
                 ? (a.effectiveRuntime == .rex ? "Pane missing in Rex" : "Thread missing in T3")
                 : "Agent stopped (\(a.status.rawValue))")
        } else if PRLogic.statusSummary(a.pullRequests) != nil {
            CardPRLine(card: card)
        } else {
            Text("Agent finished\(a.updatedAt.map { " " + $0.formatted(.relative(presentation: .named)) } ?? "")")
        }
    }

    private var autoMove: Bool { CardDetailView.boardAllowsAutoMove(card: card, board: board) }

    static func answerHelp(_ kind: T3RequestKind?) -> String {
        switch kind {
        case .approval: return "Approve or decline what the agent wants to run"
        case .secret: return "Give the agent the secret it asked for"
        case .link: return "See what the agent asked"
        case .question, nil: return "Answer the agent's question"
        }
    }

    private func actions(_ a: CardAgent) -> some View {
        let isRex = a.effectiveRuntime == .rex
        let hasAnswerButton = isRex ? a.needsInput : (a.waitingRequest != nil)
        return HStack(spacing: 4) {
            if isRex && a.needsInput {
                Button("Answer") {
                    let store = store
                    Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .help("Open this waiting agent in Rex")
            } else if !isRex && a.waitingRequest != nil {
                // Opens the card's popover, which holds the request's form.
                Button("Answer") { store.selectedCardID = card.id }
                    .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                    .help(Self.answerHelp(a.waitingKind))
            }
            ReviewButton(pullRequests: a.pullRequests)
            // One look for every card: the runtime icon. On a card that waits on the user with nothing to answer here, the
            // next step is in the thread/pane, so the icon isn't dimmed.
            let inThread = need != nil && !hasAnswerButton
            Button {
                let store = store
                Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
            } label: {
                AgentRuntimeLogo(runtime: a.effectiveRuntime, size: 14)
                    .grayscale(inThread ? 0 : 1)
                    .opacity(inThread ? 1 : 0.7)
            }
            .buttonStyle(CompactIconButtonStyle())
            .help(isRex
                  ? (inThread ? (failed ? "Open the pane in Rex to see the error" : "Open the pane in Rex") : "Open in Rex")
                  : (inThread ? (failed ? "Open the thread in T3 Code to see the error and Retry" : "Open the thread in T3 Code")
                              : "Open in T3"))
            .accessibilityLabel(isRex ? "Open in Rex" : "Open in T3")
        }
        .fixedSize()
    }
}

/// The gray line at the bottom of a card.
enum CardDetails {
    static func text(_ card: Card) -> String {
        var parts: [String] = []
        if let id = card.linearIssue?.identifier { parts.append(id) }
        if card.priority != .none { parts.append(card.priority.label) }
        if let due = card.dueDate { parts.append("Due " + DueFormat.text(due)) }
        parts += card.labels.prefix(2)
        if card.agent?.isSettled == true { parts.append("settled") }
        return parts.joined(separator: " · ")
    }
}

/// Starts an agent on a card that has none. Keeps its room and shows on hover, so a full backlog isn't a wall of buttons.
private struct StartButton: View {
    @Environment(\.rowHovered) private var hovered
    var action: () -> Void

    var body: some View {
        Button("Start", action: action)
            .buttonStyle(CardButtonStyle())
            .padding(.vertical, -5)  // The line stays as tall as its text.
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
            .help("Start an agent on this card in T3 Code")
    }
}

/// A card's frame: background, border and the hover lift. Owns the hover state so that moving the pointer
/// across a board re-renders this thin layer only.
private struct CardChrome: ViewModifier {
    var floating: Bool
    var isSelected: Bool
    var special: Color?
    var working: Bool
    /// The card's column color, used only when Settings → "Color by status" is on.
    var statusTint: Color?
    @AppStorage(Theme.statusColorsKey) private var statusColors = false
    @AppStorage(Theme.loudWorkingKey) private var loudWorking = false
    @State private var hovering = false
    @Environment(\.clawGrip) private var grip

    func body(content: Content) -> some View {
        let lift = hovering && !floating
        let tint = statusColors ? statusTint : nil
        // Opt-in: a light runs around the card's border while an agent works. Not while the claw holds it (the outline is dented).
        let orbit = working && loudWorking && special == nil && !isSelected && grip == nil
        let border = special ?? (isSelected ? Theme.accent
                                 : working ? Theme.working.opacity(hovering ? 0.6 : 0.4)
                                 : tint.map { $0.opacity(hovering ? 0.65 : 0.4) }
                                 ?? (hovering ? Theme.hairlineStrong : Theme.cardBorder))
        let lineWidth = special != nil || isSelected ? 1.5 : 1
        content
            .environment(\.rowHovered, lift)
            .background {
                DentedCardShape(grip: grip ?? 0).fill(lift ? Theme.cardHover : Theme.card)
                    .shadow(color: .black.opacity(Theme.shadowOpacity(hovering ? 0.42 : 0.24)), radius: hovering ? 9 : 3.5, y: hovering ? 4 : 1.5)
                if let tint, !working {
                    DentedCardShape(grip: grip ?? 0)
                        .fill(LinearGradient(colors: [tint.opacity(0.17), tint.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                }
                if working {
                    DentedCardShape(grip: grip ?? 0)
                        .fill(LinearGradient(colors: [Theme.working.opacity(0.16), Theme.working.opacity(0.02)],
                                             startPoint: .top, endPoint: .bottom))
                }
                if let grip { DentShade(grip: grip) }
            }
            .overlay {
                if orbit {
                    // A comet circling the border. It runs as a Core Animation layer, so it costs no main-thread frames.
                    RunningBorder(color: Theme.working)
                } else if let grip {
                    // Twice the width, clipped to the outline: a border that stays inside and follows the dents.
                    DentedCardShape(grip: grip).stroke(border, lineWidth: lineWidth * 2).clipShape(DentedCardShape(grip: grip))
                } else {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(border, lineWidth: lineWidth)
                }
            }
            .offset(y: lift ? -1 : 0)
            // One shape for hover hit-testing: without it every pointer move tested each text run and chip.
            .contentShape(RoundedRectangle(cornerRadius: 9))
            .onHover { hovering = $0 }
            .animation(Theme.snappy, value: hovering)
    }
}

/// The parts of a card's agent that change how the card looks.
struct AgentLook: Equatable {
    var status: AgentStatus
    var needsInput: Bool
    var waitingRequest: String?
    var waitingKind: T3RequestKind?
    var failed: Bool
    var settled: Bool
    var holding: Bool
    var prs: [String]

    init(_ a: CardAgent) {
        status = a.status
        needsInput = a.needsInput
        waitingRequest = a.waitingRequest
        waitingKind = a.waitingKind
        failed = a.failure != nil
        settled = a.isSettled
        holding = a.backgroundWork != nil
        prs = a.pullRequests.map { "\($0.number):\($0.state ?? "")" }
    }
}

/// "PR #31 open, approved": the card's pull requests in words. Click for the list.
struct CardPRLine: View {
    @Environment(AgentMonitor.self) private var agents
    var card: Card
    @State private var showing = false

    var body: some View {
        let prs = card.agent?.pullRequests ?? []
        let text = PRLogic.cardLine(prs.map { ($0, agents.prs.box($0.url).details) })
        Button { showing.toggle() } label: {
            Text(verbatim: text).lineLimit(2).multilineTextAlignment(.leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(prs.count > 1 ? "Show the \(prs.count) pull requests" : "Show the pull request")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            CardPRPopover(card: card).environment(agents)
        }
    }
}

// MARK: Skeleton

struct SkeletonColumns: View {
    @Environment(\.uiTextScale) private var textScale
    var body: some View {
        ForEach(0..<4, id: \.self) { col in
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 4).fill(Theme.ink.opacity(0.07)).frame(width: 90, height: 12)
                    .padding(.horizontal, 4).padding(.vertical, 6)
                ForEach(0..<(3 - col % 2), id: \.self) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 3).fill(Theme.ink.opacity(0.08)).frame(height: 11)
                        RoundedRectangle(cornerRadius: 3).fill(Theme.ink.opacity(0.06)).frame(width: 140 - CGFloat(row * 20), height: 11)
                        HStack(spacing: 5) {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 3).fill(Theme.ink.opacity(0.05)).frame(width: 42, height: 14)
                            }
                        }
                    }
                    .padding(11)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairline))
                }
            }
            .padding(8)
            .frame(width: 292 * textScale)  // Wider with ⌘+ so cards keep their shape
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.column, in: RoundedRectangle(cornerRadius: 10))
            .shimmer(cornerRadius: 10)
        }
    }
}

// MARK: Context menu

struct CardMenu: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var card: Card
    var board: Board

    /// "Move to Board": see `AppStore.movedToBoard` for what happens to the card's Linear ticket.
    private func moveToBoard(_ target: Board) {
        do {
            try withAnimation(Theme.springy) { try store.moveCard(card.id, toBoard: target.id) }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Can't move \u{201C}\(card.title)\u{201D} to \(target.name)"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    var body: some View {
        Menu("Move to") {
            ForEach(board.columns.filter { $0.id != card.columnID }) { col in
                Button(col.name) { withAnimation(Theme.springy) { store.moveCard(card.id, toColumn: col.id, byUser: true) } }
            }
        }
        let otherBoards = store.allBoardIDs.compactMap(store.board).filter {
            $0.id != board.id && $0.dueToday == nil && !$0.isCompleted
        }
        if !otherBoards.isEmpty {
            Menu("Move to Board") {
                ForEach(otherBoards) { target in
                    Button(target.name, systemImage: target.isLinear ? "arrow.triangle.2.circlepath" : "square.grid.3x1.below.line.grid.1x2") {
                        moveToBoard(target)
                    }
                }
            }
        }
        Menu("Priority") {
            ForEach(Priority.allCases) { p in
                Button { var c = card; c.priority = p; store.updateCard(c) } label: {
                    Label(p.label, systemImage: p.symbol)
                }
            }
        }
        Divider()
        Toggle(isOn: Binding(get: { card.isHandsOff }, set: { on in
            var c = card; c.mateHandsOff = on ? true : nil; store.updateCard(c)
        })) { Label("Mate hands-off (I handle this)", systemImage: "hand.raised") }
        if card.agent != nil {
            Toggle(isOn: Binding(get: { card.movesWithAgent }, set: { store.setAutoMove($0, cardID: card.id) })) {
                Label("Auto-move with agent", systemImage: "arrow.right.circle")
            }
            .disabled(!CardDetailView.boardAllowsAutoMove(card: card, board: board))
        }
        if AppStore.effectiveWorkspaceRoot(card, board) != nil || card.agent != nil {
            if let a = card.agent {
                let isRex = a.effectiveRuntime == .rex
                Button(isRex ? "Open Pane in Rex" : "Open Thread in T3 Code") {
                    let store = store
                    Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                }
                if !isRex {
                    Button("Switch Thread…", systemImage: "arrow.triangle.swap") {
                        NotificationCenter.default.post(name: .switchCardThread, object: card.id)
                    }
                }
                if store.awaitsUser(card) {
                    Button("Dismiss \u{201C}Your Turn\u{201D}", systemImage: "bell.slash") { store.setTurnDismissed(true, cardID: card.id) }
                } else if a.turnDismissed == true {
                    Button("Restore \u{201C}Your Turn\u{201D}", systemImage: "bell") { store.setTurnDismissed(false, cardID: card.id) }
                }
                if isRex {
                    if !a.isSettled {
                        Button("Settle Pane") { Task { await agents.setSettled(true, cardID: card.id) } }
                            .disabled(a.status.isActive)
                    }
                } else if a.isSettled {
                    Button("Unsettle Thread") { Task { await agents.setSettled(false, cardID: card.id) } }
                } else {
                    Button("Settle Thread") { Task { await agents.setSettled(true, cardID: card.id) } }
                        .disabled(a.status.isActive)
                }
            } else {
                let startRex = card.rex != nil || (card.t3 == nil && board.rex != nil)
                Button(startRex ? "Start Agent in Rex" : "Start Agent in T3 Code") {
                    Task { await agents.startAgent(cardID: card.id) }
                }
            }
            Button("PR Labels…", systemImage: "tag") {
                NotificationCenter.default.post(name: .editCardPRLabels, object: card.id)
            }
        }
        if board.isLinear && card.isLocalOnly && card.linear == nil {
            Button("Create Linear Ticket", systemImage: "icloud.and.arrow.up") { store.createLinearTicket(for: card.id) }
        }
        if card.canLinkLinearIssue {
            Button("Link Linear Ticket…", systemImage: "link") {
                NotificationCenter.default.post(name: .linkLinearIssue, object: card.id)
            }
        }
        if let l = card.linearIssue, URL(string: l.url) != nil {
            Button(LinearOpener.currentTarget == .donzo && LinearOpener.donzoInstalled
                   ? "Open \(l.identifier) in Donzo" : "Open \(l.identifier) in Linear") {
                LinearOpener.open(url: l.url, identifier: l.identifier)
            }
            Button("Open \(l.identifier) on linear.app") { LinearOpener.openInLinear(l.url) }
            Button("Copy \(l.identifier)") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(l.identifier, forType: .string)
            }
        }
        Divider()
        Button(card.linear != nil ? "Delete (archives in Linear)" : "Delete", role: .destructive) {
            withAnimation(Theme.springy) { store.deleteCard(card.id) }
        }
    }
}


/// "Review" on a card: the shared `PRReviewButton` (one open PR opens directly; several show a picker).
struct ReviewButton: View {
    var pullRequests: [PullRequestRef]

    var body: some View {
        PRReviewButton(pullRequests: pullRequests)
    }
}
