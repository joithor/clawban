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
            // The canvas's ScrollView stretches under the stats bar (safe-area expansion), so its own frame
            // is too big; the card panel docks to this area (minus the mate panel), clipped to the safe frame.
            .background {
                Color.clear
                    .padding(.trailing, mateInset)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Perf.hit("geo.canvas"); panelLayout.canvas = $0 }
            }
            .transaction(value: store.matePanelOpen) { $0.animation = nil }
            .overlay(alignment: .trailing) {
                if store.matePanelOpen {
                    MatePanelColumn(board: board, editingBoard: $editingBoard, layout: panelLayout)
                        .frame(maxHeight: .infinity)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { [boardID = board.id] w in
                            Perf.hit("geo.mateWidth")
                            mateRoom = MateRoom(board: boardID, width: w)
                        }
                        .transition(.move(edge: .trailing))
                }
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
                BoardStatsBar(board: board)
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
                Toggle(isOn: Binding(get: { store.matePanelOpen }, set: { v in withAnimation(Theme.springy) { store.matePanelOpen = v } })) {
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
                    // Each canvas runs in its own view graph, so animations elsewhere (the mate panel
                    // sliding) don't tick the hidden canvases' attributes every frame.
                    IsolatedCanvasHost(active: active, content:
                        BoardCanvas(board: b, drag: drags.drag(for: id),
                                    search: f.search, showDone: f.showDone, isActive: active,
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
                .font(.callout)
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
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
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

// MARK: Stats bar

struct BoardStatsBar: View {
    @Environment(AppStore.self) private var store
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Environment(ThemeStore.self) private var themes
    var board: Board

    var body: some View {
        let summary = store.summary(for: board.id)
        let running = summary.activeIDs.union(agents.startingCardIDs.intersection(summary.cardIDs)).count
        let waiting = summary.needingUserIDs
        let open = summary.openCount

        ScrollView(.horizontal) {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                if running > 0 { PulseDot(color: Theme.blue, size: 6) } else { Circle().fill(Theme.textFaint).frame(width: 6, height: 6) }
                Text("Running").foregroundStyle(Theme.textDim)
                Text("\(running)").fontWeight(.semibold).foregroundStyle(running > 0 ? Theme.blue : Theme.textDim)
                    .contentTransition(.numericText())
            }
            if !waiting.isEmpty {
                Button {
                    store.selectedCardID = waiting.first
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "questionmark.bubble.fill")
                        Text("Needs you: \(waiting.count)").fontWeight(.semibold)
                    }
                    .foregroundStyle(Theme.amber)
                }
                .buttonStyle(.plain)
                .help("Cards whose agent needs input or finished without a PR (your turn). Click to open the first.")
                .transition(.scale.combined(with: .opacity))
            }
            Text("\(open) open").foregroundStyle(Theme.textDim)
                .contentTransition(.numericText())

            if let l = board.linear {
                Divider().frame(height: 14)
                HStack(spacing: 6) {
                    if linear.isSyncing {
                        Spinner(color: Theme.indigo, size: 10)
                        Text("Syncing…").foregroundStyle(Theme.textDim)
                    } else if l.lastSyncError != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                        Text("Sync failed").foregroundStyle(Theme.amber)
                            .help(l.lastSyncError ?? "")
                    } else {
                        if let at = l.lastSyncedAt {
                            TimelineView(.periodic(from: .now, by: 15)) { _ in
                                Text("Linear synced \(at.formatted(.relative(presentation: .named)))")
                            }
                            .foregroundStyle(Theme.textDim)
                        } else {
                            Text("Linear").foregroundStyle(Theme.textDim)
                        }
                    }
                    Chip(text: l.projectName ?? l.teamName)
                }
            }
            if let t = board.t3 {
                Divider().frame(height: 14)
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(Theme.textDim)
                    Text(t.projectTitle).foregroundStyle(Theme.text)
                    Chip(text: t.baseBranch, mono: true, symbol: "arrow.triangle.branch")
                    if t.autoMoveCards { Chip(text: "auto-move") }
                }
            } else if let r = board.rex {
                Divider().frame(height: 14)
                HStack(spacing: 6) {
                    RexLogo(size: 12)
                    Text(r.repoTitle).foregroundStyle(Theme.text)
                    Chip(text: r.baseBranch, mono: true, symbol: "arrow.triangle.branch")
                    if r.autoMoveCards { Chip(text: "auto-move", tint: Theme.green) }
                }
            }
            if !board.linkedCanvases.isEmpty {
                Divider().frame(height: 14)
                BoardCanvasChips(board: board)
            }
        }
        // Every item keeps its natural width on one line; when the window is too narrow the
        // bar scrolls sideways instead of wrapping or truncating.
        .lineLimit(1)
        .fixedSize()
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(Theme.canvas)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            ZStack {
                Rectangle().fill(Theme.toolbarBorder).frame(height: 1)
                if linear.isSyncing && board.isLinear { LoadingBar(color: Theme.accent) }
            }
        }
        .animation(Theme.springy, value: running)
        .animation(Theme.springy, value: waiting.count)
        .modifier(MateStatusPolling(threadID: board.mate?.threadID))
    }
}

// MARK: Column

struct ColumnView: View {
    @Environment(AppStore.self) private var store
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

    private var accent: Color { Theme.accent(for: column) }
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
                    let dragPosition = dragID.flatMap { id in cardIDs.firstIndex(of: id) }
                    ForEach(Array(cardIDs.enumerated()), id: \.element) { position, cardID in
                        // Index among the cards without the dragged one: what the drop gap is measured in.
                        let sourceIndex = position - ((dragPosition ?? Int.max) < position ? 1 : 0)
                        if gapIndex >= 0, cardID != dragID, sourceIndex == gapIndex {
                            DropGap(height: drag.cardSize.height, color: accent).padding(.bottom, BoardDragController.spacing)
                        }
                        CardRowView(cardID: cardID, board: board, drag: drag, floating: floating, sourceIndex: sourceIndex,
                                   visibleCards: visibleCards)
                    }
                    if isTarget && gapIndex >= otherCount {
                        DropGap(height: drag.cardSize.height, color: accent).padding(.bottom, BoardDragController.spacing)
                    }
                    if cardIDs.isEmpty && !isTarget {
                        emptyHint
                    }
                    addCard
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
                .animation(Theme.springy, value: cardIDs)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 292)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.column)
        .overlay(alignment: .top) { accent.frame(height: 2) }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isTarget ? accent.opacity(0.55) : Theme.hairline, lineWidth: isTarget ? 1.2 : 1))
        .animation(Theme.snappy, value: isTarget)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Circle().fill(accent).frame(width: 7, height: 7)
            if let target = renaming {
                InlineNameField(placeholder: "Column name", name: column.name) { name in
                    renaming = nil
                    if let name { target.renameColumn(column.id, boardID: board.id, to: name) }
                }
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                .padding(.vertical, -3)  // Same header height as the plain name.
            } else {
                Text(column.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            }
            Text("\(cardIDs.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textFaint)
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
        .padding(.bottom, 10)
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
            Circle().fill(accent).frame(width: 7, height: 7)
            Text("\(cardIDs.count)").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textDim)
            Text(column.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text)
                .fixedSize()
                .frame(width: 18, height: 140, alignment: .center)
                .rotationEffect(.degrees(90))
            Spacer()
        }
        .padding(.top, 12)
        .frame(width: 42)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.column)
        .overlay(alignment: .top) { accent.frame(height: 2) }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isTarget ? accent.opacity(0.7) : Theme.hairline, lineWidth: isTarget ? 1.4 : 1))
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
            .font(.system(size: 12))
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
                .font(.system(size: 13))
                .lineLimit(1...4)
                .padding(10)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(0.6), lineWidth: 1))
                .focused($fieldFocused)
                .onAppear { fieldFocused = true }
                .onSubmit {
                    withAnimation(Theme.springy) {
                        if store.addCard(title: newTitle, boardID: board.id, columnID: column.id) != nil { newTitle = "" }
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
            CardView(card: card, board: board, isSelected: store.selectedCardID == cardID,
                     relations: store.summary(for: board.id).relations[cardID])
                .equatable()
                .background { if !floating { FrameProbe(registry: drag.frames, role: .card(cardID)) } }
                .opacity(isDragged ? 0 : 1)
                .frame(height: isDragged ? 0 : nil, alignment: .top)
                .padding(.bottom, isDragged ? 0 : BoardDragController.spacing)
                .transition(.asymmetric(insertion: .scale(scale: 0.94).combined(with: .opacity),
                                        removal: .scale(scale: 0.94).combined(with: .opacity)))
                .onTapGesture { if store.editingTitleCardID != cardID { store.selectedCardID = cardID } }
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
                .font(.system(size: 11, weight: .semibold))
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
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                    Text("Add card").font(.system(size: 12.5))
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
                        .font(.system(size: 11, weight: .semibold))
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
        VStack(alignment: .leading, spacing: 8) {
            titleRow
            if let relations { HStack(spacing: 5) { SubtaskChips(relations: relations) } }
            chips
            if hasProject || card.agent != nil { StagePipeline(card: card, role: role, starting: starting, yourTurn: yourTurn) }
            statusLine
            actions
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Hover state lives in the chrome, so pointer moves restyle only the card's frame: the content
        // above isn't re-evaluated, and the shadow is on the plain background shape, not on the content.
        .modifier(CardChrome(floating: floating, failed: failed, isSelected: isSelected, special: specialBorder))
        .shimmer(starting)
        .contentShape(RoundedRectangle(cornerRadius: 9))
        // Animate only what the card shows changing, not every polled field (last message, visit times…): an
        // animated transaction re-lays out the whole canvas every frame for its duration.
        .animation(.smooth(duration: 0.35), value: card.agent.map(AgentLook.init))
        .animation(.smooth(duration: 0.35), value: starting)
        .contextMenu { CardMenu(card: card, board: board) }
    }

    /// The border for states that override the plain hover/selection one; nil for a plain card.
    private var specialBorder: AnyView? {
        if failed {
            return AnyView(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.red.opacity(0.75), lineWidth: 1.5))
        } else if card.agent?.needsInput == true || yourTurn {
            return AnyView(BreathingGlow(color: Theme.amber))
        } else if starting {
            return AnyView(RunningBorder(color: Theme.indigo))
        } else if card.agent?.status.isActive == true {
            return AnyView(RunningBorder(color: Theme.blue))
        }
        return nil
    }

    private var titleRow: some View {
        HStack(alignment: .top, spacing: 6) {
            CardTitle(card: card, board: board, isDone: isDone)
            if card.isHandsOff {
                Chip(text: "You", symbol: "hand.raised")
                    .help("Hands-off: you handle this card; the mate leaves it alone")
            }
            if card.agent != nil && !card.movesWithAgent && autoMove {
                Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Theme.textFaint)
                    .help(card.autoMoveOffByMove == true ? "Auto-move off: this card was reopened out of Done, so it goes back to Done only by hand"
                                                          : "Auto-move off: this card stays where you put it")
            }
            if let col = AppStore.pinnedLinearColumn(card, board) {
                Chip(text: "Linear: \(col.name)", tint: Theme.textFaint, symbol: "pin")
                    .help("Auto-move is off, so Clawban kept this card here. Linear has it in \(col.name). "
                          + "Move the card to set Linear, or turn auto-move back on to follow Linear.")
            }
            if let l = card.linearIssue, URL(string: l.url) != nil {
                Button { LinearOpener.open(url: l.url, identifier: l.identifier) } label: {
                    Image(systemName: "arrow.up.right.square").font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                }
                .buttonStyle(.plain)
                .opacity(0.6)
            } else if card.isLocalOnly && board.isLinear {
                Chip(text: "Local", symbol: "icloud.slash")
                    .help("Not synced to Linear")
            } else if card.dirty && board.isLinear {
                Image(systemName: "icloud.and.arrow.up").font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .help("Not yet in Linear")
            }
        }
    }

    @ViewBuilder
    private var chips: some View {
        let settled = card.agent?.isSettled == true
        let hasChips = card.priority != .none || card.dueDate != nil || !card.labels.isEmpty || !card.notes.isEmpty || settled
        if hasChips {
            HStack(spacing: 5) {
                if settled { Chip(text: "settled", symbol: "checkmark.seal") }
                if card.priority != .none {
                    Chip(text: card.priority.label.lowercased(),
                         tint: card.priority == .urgent || card.priority == .high ? card.priority.tint : nil,
                         symbol: card.priority.symbol)
                }
                ForEach(card.labels.prefix(3), id: \.self) { Chip(text: $0) }
                if let due = card.dueDate {
                    Chip(text: DueFormat.text(due), tint: DueFormat.isOverdue(due) && !isDone ? Theme.red : nil, symbol: "calendar")
                }
                if !card.notes.isEmpty {
                    Image(systemName: "text.alignleft").font(.system(size: 10)).foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if starting {
            HStack(spacing: 6) {
                Spinner(color: Theme.indigo, size: 10)
                Text((card.effectiveRuntime ?? board.effectiveRuntime) == .rex
                     ? "Starting agent in Rex…" : "Starting agent in T3…")
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.indigo)
        } else if let a = card.agent {
            Group {
                if a.status == .failed {
                    Label(T3Failures.summary(a.failure), systemImage: "xmark.octagon.fill")
                        .fontWeight(failed ? .semibold : .regular)
                        .lineLimit(2)
                        .foregroundStyle(Theme.red)
                        .help((a.failure ?? T3Failures.genericMessage) + "\n\n" + T3Failures.suggestedFix(a.failure, branch: a.branch))
                } else if a.needsInput {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(a.waitingKind?.headline ?? "Waiting for you",
                              systemImage: a.waitingKind?.symbol ?? "hand.raised.fill").fontWeight(.semibold)
                        if let what = a.waitingRequest {
                            Text(what).lineLimit(2).foregroundStyle(Theme.amber.opacity(0.85))
                        }
                    }
                    .foregroundStyle(Theme.amber)
                } else if let hold = AgentHold.reason(a, column: board.columns.first { $0.id == card.columnID }?.name,
                                                      nextColumn: AgentHold.nextColumn(a, board: board, autoMove: autoMove && card.movesWithAgent)) {
                    // Still working (running, or T3 holds the thread, e.g. watching its PR): say why the card
                    // hasn't moved on, ahead of the PR line.
                    VStack(alignment: .leading, spacing: 4) {
                        AgentHoldLine(reason: hold, startedAt: a.startedAt)
                        if let summary = PRLogic.statusSummary(a.pullRequests) { prLine(summary, a) }
                    }
                } else if a.status.isFinishedBadly {
                    Text(a.status == .missing
                         ? (a.effectiveRuntime == .rex ? "Pane missing in Rex" : "Thread missing in T3")
                         : "Agent stopped · \(a.status.rawValue)")
                        .foregroundStyle(Theme.red)
                } else if yourTurn {
                    Label("Your turn · agent finished\(a.updatedAt.map { " " + $0.formatted(.relative(presentation: .named)) } ?? "")",
                          systemImage: "arrowshape.turn.up.left.fill")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.amber)
                        .help(YourTurn.help)
                } else if let summary = PRLogic.statusSummary(a.pullRequests) {
                    prLine(summary, a)
                } else {
                    Text("Agent finished\(a.updatedAt.map { " · " + $0.formatted(.relative(presentation: .named)) } ?? "")")
                        .foregroundStyle(Theme.textDim)
                }
            }
            .font(.system(size: 12))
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

    private func prLine(_ summary: (text: String, anyOpen: Bool), _ a: CardAgent) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: summary.text).foregroundStyle(summary.anyOpen ? Theme.green : Theme.purple)
            if summary.anyOpen { PRBadgeChips(pullRequests: a.pullRequests) }
        }
    }

    @ViewBuilder
    private var actions: some View {
        if let a = card.agent {
            let isRex = a.effectiveRuntime == .rex
            HStack(spacing: 6) {
                if isRex && a.needsInput {
                    Button {
                        let store = store
                        Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                    } label: {
                        Label("Answer", systemImage: "hand.raised.fill")
                    }
                    .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                    .help("Open this waiting agent in Rex")
                } else if !isRex && a.waitingRequest != nil {
                    // Opens the card's popover, which holds the request's form.
                    Button { store.selectedCardID = card.id } label: {
                        Label("Answer", systemImage: a.waitingKind?.symbol ?? "hand.raised.fill")
                    }
                    .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                    .help(Self.answerHelp(a.waitingKind))
                }
                ReviewButton(pullRequests: a.pullRequests)
                Button {
                    let store = store
                    Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                } label: {
                    AgentRuntimeLogo(runtime: a.effectiveRuntime, size: 15)
                }
                .buttonStyle(CardButtonStyle(tint: failed ? Theme.red : a.needsInput || yourTurn ? Theme.amber : nil))
                .help(isRex
                      ? (failed ? "Open the pane in Rex to see the error" : "Open in Rex")
                      : (failed ? "Open the thread in T3 Code to see the error and Retry" : "Open in T3"))
                .accessibilityLabel(isRex ? "Open in Rex" : "Open in T3")
            }
        } else if hasProject && !isDone && !starting {
            Button { Task { await agents.startAgent(cardID: card.id) } } label: {
                Label("Start", systemImage: "play.fill")
            }
            .buttonStyle(CardButtonStyle())
        }
    }
}

/// A card's frame: background, border and the hover lift. Owns the hover state so that moving the pointer
/// across a board re-renders this thin layer only.
private struct CardChrome: ViewModifier {
    var floating: Bool
    var failed: Bool
    var isSelected: Bool
    var special: AnyView?
    @State private var hovering = false

    func body(content: Content) -> some View {
        let lift = hovering && !floating
        content
            .environment(\.rowHovered, lift)
            .background {
                RoundedRectangle(cornerRadius: 9).fill(lift ? Theme.cardHover : Theme.card)
                    .overlay { if failed { RoundedRectangle(cornerRadius: 9).fill(Theme.red.opacity(0.07)) } }
                    .shadow(color: .black.opacity(Theme.shadowOpacity(hovering ? 0.42 : 0.24)), radius: hovering ? 9 : 3.5, y: hovering ? 4 : 1.5)
            }
            .overlay {
                if let special { special } else {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(isSelected ? Theme.accent : (hovering ? Theme.hairlineStrong : Theme.cardBorder),
                                      lineWidth: isSelected ? 1.5 : 1)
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

/// Todo · Agent · PR · Merged, like Yardmaster's Plan · Build · AI review · Human · Done.
struct StagePipeline: View {
    var card: Card
    var role: ColumnRole?
    var starting: Bool
    var yourTurn = false

    enum S { case pending, active, done, attention, failed, open }

    private var stages: [(String, S)] {
        let done = role == .done
        guard let a = card.agent else {
            if starting { return [("Todo", .done), ("Agent", .active), ("PR", .pending), ("Merged", .pending)] }
            return [("Todo", done ? .done : .open), ("Agent", .pending), ("PR", .pending), ("Merged", done ? .done : .pending)]
        }
        let agent: S = a.needsInput || yourTurn ? .attention : a.status.isActive ? .active : a.status.isFinishedBadly ? .failed : .done
        let pr: S = a.allPRsDone ? .done : a.hasOpenPR ? .open : a.hasMergedPR ? .done : .pending
        let merged: S = a.allPRsDone || done ? .done : .pending
        return [("Todo", .done), ("Agent", agent), ("PR", pr), ("Merged", merged)]
    }

    var body: some View {
        HStack(spacing: 5) {
            ForEach(Array(stages.enumerated()), id: \.offset) { i, stage in
                if i > 0 { Text("·").foregroundStyle(Theme.textFaint) }
                if stage.0 == "PR", let prs = card.agent?.pullRequests, !prs.isEmpty {
                    PRStageButton(card: card)
                } else {
                    HStack(spacing: 4) {
                        indicator(stage.1)
                        Text(stage.0).foregroundStyle(color(stage.1))
                            .fontWeight(stage.1 == .active || stage.1 == .attention ? .semibold : .regular)
                    }
                }
            }
        }
        .font(.system(size: 11))
    }

    @ViewBuilder
    private func indicator(_ s: S) -> some View {
        switch s {
        case .pending: Circle().strokeBorder(Theme.textFaint, lineWidth: 1).frame(width: 7, height: 7)
        case .done: Circle().fill(Theme.green.opacity(0.85)).frame(width: 7, height: 7)
        case .open: Circle().strokeBorder(Theme.green, lineWidth: 1.5).frame(width: 7, height: 7)
        case .active: Spinner(color: Theme.blue, size: 8, lineWidth: 1.5)
        case .attention: PulseDot(color: Theme.amber, size: 6)
        case .failed: Image(systemName: "xmark").font(.system(size: 7, weight: .black)).foregroundStyle(Theme.red)
        }
    }

    private func color(_ s: S) -> Color {
        switch s {
        case .pending: Theme.textFaint
        case .done: Theme.textDim
        case .open: Theme.green
        case .active: Theme.blue
        case .attention: Theme.amber
        case .failed: Theme.red
        }
    }
}

/// The pipeline's PR stage once the agent has opened PRs: "PR" or "3 PRs", colored by all of them together
/// (failing checks red, all merged purple, open green, drafts gray). Click for the list.
struct PRStageButton: View {
    @Environment(AgentMonitor.self) private var agents
    var card: Card
    @State private var showing = false

    var body: some View {
        let prs = card.agent?.pullRequests ?? []
        let agg = PRLogic.aggregate(prs.map { ($0, agents.prs.box($0.url).details) })
        let color = Theme.prColor(agg)
        Button { showing.toggle() } label: {
            HStack(spacing: 4) {
                Group {
                    switch agg {
                    case .failing: Image(systemName: "xmark").font(.system(size: 7, weight: .black)).foregroundStyle(color)
                    case .merged: Circle().fill(color).frame(width: 7, height: 7)
                    case .draft: Circle().strokeBorder(color, style: StrokeStyle(lineWidth: 1.2, dash: [1.6, 1.4])).frame(width: 7, height: 7)
                    default: Circle().strokeBorder(color, lineWidth: 1.5).frame(width: 7, height: 7)
                    }
                }
                .frame(width: 8, height: 8)
                Text(prs.count > 1 ? "\(prs.count) PRs" : "PR")
                    .foregroundStyle(color)
                    .fontWeight(agg == .failing || prs.count > 1 ? .semibold : .regular)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(prs.count > 1 ? "\(prs.count) pull requests" : "Pull request " + PRLogic.numberLabel(prs.first?.number ?? 0))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            CardPRPopover(card: card).environment(agents)
        }
    }
}

// MARK: Skeleton

struct SkeletonColumns: View {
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
            .frame(width: 292)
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

    var body: some View {
        Menu("Move to") {
            ForEach(board.columns.filter { $0.id != card.columnID }) { col in
                Button(col.name) { withAnimation(Theme.springy) { store.moveCard(card.id, toColumn: col.id, byUser: true) } }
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
