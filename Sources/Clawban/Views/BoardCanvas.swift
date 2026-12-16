import SwiftUI

extension Board {
    /// Columns on screen: not hidden, and not Done/Canceled when "Show Done" is off.
    func visibleColumns(showDone: Bool) -> [BoardColumn] {
        columns.filter { !$0.hidden && (showDone || ($0.role != .done && $0.role != .canceled)) }
    }
}

/// One drag controller per alive canvas: two canvases never share scroll view or frame state.
@MainActor
final class BoardDragRegistry {
    private var drags: [UUID: BoardDragController] = [:]

    func drag(for boardID: UUID) -> BoardDragController {
        if let d = drags[boardID] { return d }
        let d = BoardDragController()
        drags[boardID] = d
        return d
    }

    func retain(_ ids: Set<UUID>) {
        drags = drags.filter { ids.contains($0.key) }
    }
}

private struct CanvasActiveKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    /// False on a kept-alive canvas that isn't the selected board.
    var canvasActive: Bool {
        get { self[CanvasActiveKey.self] }
        set { self[CanvasActiveKey.self] = newValue }
    }
}

/// Runs `cancel` when the canvas goes hidden. Its own view, so the environment change re-evaluates only this.
struct CancelWhenInactive: View {
    @Environment(\.canvasActive) private var active
    var cancel: () -> Void
    var body: some View {
        Color.clear.onChange(of: active) { _, now in if !now { cancel() } }
    }
}

/// A board's columns and the floating drag card/column. Kept alive (hidden) after you leave the board,
/// so coming back doesn't rebuild it. The toolbar, sheets and panels live in BoardView and act on the
/// selected board only.
struct BoardCanvas: View, Equatable {
    @Environment(AppStore.self) private var liveStore
    var board: Board
    var drag: BoardDragController
    var search: String
    var showDone: Bool
    /// "Show on board": only this mission's cards (nil: all). Columns stay; their counts follow.
    var missionFilter: UUID? = nil
    var isActive: Bool
    @Binding var addRequest: UUID?
    var onImport: (UUID) -> Void
    var onNewSession: (UUID) -> Void
    var onImportSession: (UUID) -> Void
    var onImportT3Session: (UUID) -> Void = { _ in }

    /// The last size this canvas had while active. A hidden canvas keeps it as a fixed frame, so the
    /// window or the mate panel changing the board's width never re-lays out its columns.
    @State private var activeSize: CGSize?
    /// What a hidden canvas reads instead of the live store: a copy taken when it was hidden, so the
    /// agent polling that mutates `AppStore.data` every few seconds doesn't re-evaluate it.
    @State private var frozenStore: AppStore?

    /// Hidden canvases are equal to themselves (the parent re-evaluating can't touch them); an active
    /// one is never equal, as before. Closures and bindings can't be compared anyway.
    nonisolated static func == (a: BoardCanvas, b: BoardCanvas) -> Bool {
        !a.isActive && !b.isActive && a.board.id == b.board.id
    }

    private var store: AppStore { isActive ? liveStore : (frozenStore ?? liveStore) }

    private var visibleColumns: [BoardColumn] { board.visibleColumns(showDone: showDone) }

    private func matches(_ card: Card) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return card.title.localizedCaseInsensitiveContains(q) || card.notes.localizedCaseInsensitiveContains(q)
            || (card.linearIssue?.identifier.localizedCaseInsensitiveContains(q) ?? false)
            || card.labels.contains { $0.localizedCaseInsensitiveContains(q) }
    }

    /// Shown columns, with a dragged column moved to where it would land.
    private var displayedColumns: [BoardColumn] {
        guard let id = drag.columnID, let moving = visibleColumns.first(where: { $0.id == id }) else { return visibleColumns }
        var list = visibleColumns.filter { $0.id != id }
        list.insert(moving, at: min(max(drag.columnTarget, 0), list.count))
        return list
    }

    private func visibleCards(_ columnID: UUID) -> [Card] {
        Missions.filter(cards: store.cards(in: board.id, column: columnID), missionID: missionFilter).filter(matches)
    }

    /// A column's card ids: only the board's layout is read (a mission filter included), unless a search needs the
    /// cards' text.
    private func cardIDs(_ columnID: UUID) -> [UUID] {
        if search.trimmingCharacters(in: .whitespaces).isEmpty {
            return store.cardIDs(in: board.id, column: columnID, mission: missionFilter)
        }
        return visibleCards(columnID).map(\.id)
    }

    var body: some View {
        let _ = Perf.hit("body.BoardCanvas")
        // The clear base takes whatever room the board has; the content hangs off it, so a fixed-size
        // hidden canvas never changes the size the parent sees.
        Color.clear
            .onGeometryChange(for: CGSize.self) { $0.size } action: { Perf.hit("geo.activeSize"); if isActive { activeSize = $0 } }
            .overlay(alignment: .topLeading) {
                content
                    .frame(width: isActive ? nil : activeSize?.width, height: isActive ? nil : activeSize?.height)
            }
            .environment(store)
            .environment(\.canvasActive, isActive)
            .onChange(of: isActive) { _, now in
                frozenStore = now ? nil : AppStore(frozenCopyOf: liveStore)
            }
            // Only the board on screen shows its cards being carried.
            .onChange(of: isActive, initial: true) { _, now in
                let id = board.id
                liveStore.cardMoveObservers[id] = now ? { [weak drag] moves in
                    drag?.flights.cardsMoved(moves, boardID: id, dragged: drag?.cardID)
                } : nil
                if !now { drag.flights.cancel() }
            }
            // Hidden canvases stay built but invisible, inert and out of the accessibility tree.
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
            .zIndex(isActive ? 1 : 0)
    }

    private var content: some View {
        ZStack(alignment: .topLeading) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 10) {
                        if board.columns.isEmpty {
                            SkeletonColumns()
                        } else {
                            let shown = visibleColumns.map(\.id)
                            ForEach(displayedColumns) { column in
                                let isDragged = drag.columnID == column.id
                                ColumnView(board: board, column: column, cardIDs: cardIDs(column.id), drag: drag,
                                           visibleCards: visibleCards, shownColumnIDs: shown, addRequest: $addRequest,
                                           onImport: onImport, onNewSession: onNewSession,
                                           onImportSession: onImportSession, onImportT3Session: onImportT3Session)
                                    .opacity(isDragged ? 0 : 1)
                                    .overlay { if isDragged { ColumnDropGap(color: Theme.accent(for: column)) } }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(EnclosingScrollViewReader { drag.scrollView = $0 })
                    .background(BoardScrollMemoryReader(boardID: board.id))
                    .background { closeCardTarget }
                }
            }
            .scrollIndicators(.automatic)
            .background { closeCardTarget }

            CardFlightsLayer(flights: drag.flights, board: board).zIndex(9)

            if let id = drag.cardID, let card = store.card(id) {
                CardView(card: card, board: board, floating: true, relations: store.summary(for: board.id).relations[id])
                    .frame(width: drag.cardSize.width)
                    .modifier(CarriedByClaw(releasing: drag.settling))
                    .scaleEffect(drag.settling ? 1 : 1.045)
                    .animation(drag.swingAnimation) {
                        $0.rotationEffect(.degrees(drag.tilt), anchor: CarryingClaw.pivot(cardHeight: drag.cardSize.height))
                    }
                    .shadow(color: .black.opacity(Theme.shadowOpacity(drag.settling ? 0.25 : 0.6)),
                            radius: drag.settling ? 3 : 24, y: drag.settling ? 1 : 16)
                    .offset(x: drag.origin.x, y: drag.origin.y)
                    .allowsHitTesting(false)
                    .zIndex(10)
            }

            if let id = drag.columnID, let column = board.columns.first(where: { $0.id == id }) {
                FloatingColumn(board: board, column: column, cardIDs: cardIDs(id), drag: drag, visibleCards: visibleCards)
                    .zIndex(10)
            }
        }
        // The board's own probe: card and column frames are measured against it, only during a drag.
        .background(FrameProbe(registry: drag.frames, role: .board))
        .coordinateSpace(name: BoardDragController.space)
        .onPreferenceChange(PlaceholderFrameKey.self) { drag.placeholderFrame = $0 }
    }

    /// Clicking empty board space (behind the columns) closes the card panel.
    private var closeCardTarget: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { if store.selectedCardID != nil { store.selectedCardID = nil } }
    }
}

/// Hosts a board canvas in its own `NSHostingView`, i.e. its own view graph. Hidden canvases then cost
/// nothing while the main graph animates. Environment objects don't cross the boundary: pass them in.
struct IsolatedCanvasHost<Content: View>: NSViewRepresentable {
    /// Whether this is the board on screen. A hidden canvas keeps what it last drew and isn't touched again
    /// until it's shown, so polling updates elsewhere don't re-inject its environment each time.
    var active: Bool
    var content: Content

    final class Coordinator { var wasActive = false }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let host = CanvasHostingView(rootView: content)
        host.sizingOptions = []      // take the frame it's given; no intrinsic size constraints
        // A hidden host is skipped by AppKit's hit-testing and display, so pointer moves over the board don't
        // walk every kept-alive canvas's view tree.
        host.isHidden = !active
        context.coordinator.wasActive = active
        return host
    }

    func updateNSView(_ host: NSHostingView<Content>, context: Context) {
        defer { context.coordinator.wasActive = active }
        // Going hidden needs one last update (so it can cancel editing); after that, skip.
        if !active && !context.coordinator.wasActive {
            if !host.isHidden { host.isHidden = true }
            return
        }
        host.rootView = content
        if host.isHidden == active { host.isHidden = !active }
    }
}

/// A canvas's hosting view. AppKit asks every opaque view under the full-size title bar whether it accepts first
/// responder each time it recomputes the window's draggable regions (every display cycle that dirties them), and
/// SwiftUI answers by walking the whole focus graph: every card. The answer rarely changes, so reuse it briefly.
final class CanvasHostingView<Content: View>: NSHostingView<Content> {
    private var cachedAccepts = false
    private var cachedAt: CFAbsoluteTime = 0

    override var acceptsFirstResponder: Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if now - cachedAt > 1 {
            cachedAccepts = super.acceptsFirstResponder
            cachedAt = now
        }
        return cachedAccepts
    }
}
