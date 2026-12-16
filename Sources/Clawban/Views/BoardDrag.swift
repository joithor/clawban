import SwiftUI
import AppKit

/// In-app card dragging. The system drag preview can't animate, so cards are dragged by hand:
/// the card lifts and tilts under the cursor, the other cards slide apart to open a gap where
/// it will land, and on release it springs into that gap.
@MainActor
@Observable
final class BoardDragController {
    var cardID: UUID?
    /// Top-left of the floating card, in board space.
    var origin: CGPoint = .zero
    var cardSize: CGSize = .zero
    var targetColumn: UUID?
    var targetIndex = 0
    var settling = false
    /// How far the carried card leans, in degrees: it hangs from the claw and trails behind the pointer.
    var tilt: Double = 0

    @ObservationIgnored private var swing = CardSwing()
    @ObservationIgnored private var swingRest: Task<Void, Never>?
    @ObservationIgnored var grabOffset: CGSize = .zero
    @ObservationIgnored var startFrame: CGRect = .zero
    /// Cards and columns on screen register a probe view here; their frames are measured only when a
    /// drag needs them, so scrolling the board costs no per-frame geometry reporting.
    @ObservationIgnored let frames = BoardFrameRegistry()
    @ObservationIgnored var placeholderFrame: CGRect?
    /// Cards that moved without the user, on their way with the claw.
    @ObservationIgnored private(set) lazy var flights = CardFlights(frames: frames)

    func cardFrame(_ id: UUID) -> CGRect? { frames.frame(card: id) }
    func columnFrame(_ id: UUID) -> CGRect? { frames.frame(column: id) }

    var isDragging: Bool { cardID != nil }
    static let spacing: CGFloat = 8
    static let columnSpacing: CGFloat = 10
    static let space = "board"

    // Column drag (by the header). Never active together with a card drag.
    var columnID: UUID?
    /// Left edge of the floating column, in board space.
    var columnX: CGFloat = 0
    /// Where the dragged column sits among the other shown columns.
    var columnTarget = 0
    var columnSettling = false

    @ObservationIgnored var columnStart: CGRect = .zero
    @ObservationIgnored private var columnSource = 0
    @ObservationIgnored private var columnGrabX: CGFloat = 0
    @ObservationIgnored private var shownColumns: [UUID] = []
    @ObservationIgnored private var columnLocation: CGPoint = .zero
    @ObservationIgnored private var columnGestureStart: CGPoint?
    @ObservationIgnored private var columnCancelled = false
    @ObservationIgnored private var scrollStartX: CGFloat = 0
    @ObservationIgnored private var autoScroll: Timer?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var cursorPushed = false
    /// The board's horizontal scroll view, for edge auto-scroll.
    @ObservationIgnored weak var scrollView: NSScrollView?

    var isDraggingColumn: Bool { columnID != nil }
    var isDraggingAnything: Bool { cardID != nil || columnID != nil }

    /// Called with the ordered cards each column shows (search applied).
    func begin(card: Card, sourceIndex: Int, location: CGPoint) {
        guard columnID == nil, let frame = cardFrame(card.id) else { return }
        startFrame = frame
        grabOffset = CGSize(width: location.x - frame.minX, height: location.y - frame.minY)
        cardSize = frame.size
        origin = frame.origin
        settling = false
        swing = CardSwing()
        tilt = 0
        withAnimation(Theme.springy) {
            cardID = card.id
            targetColumn = card.columnID
            targetIndex = sourceIndex
        }
    }

    func move(to location: CGPoint, visibleCards: (UUID) -> [Card]) {
        guard let id = cardID, !settling else { return }
        origin = CGPoint(x: location.x - grabOffset.width, y: location.y - grabOffset.height)
        lean(x: location.x)
        let center = CGPoint(x: origin.x + cardSize.width / 2, y: origin.y + cardSize.height / 2)

        // Column under the card's center, or the nearest one within reach.
        let column = frames.columnFrames()
            .map { (id: $0.key, frame: $0.value, dist: abs($0.value.midX - center.x) - $0.value.width / 2) }
            .filter { $0.dist < 120 }
            .min { $0.dist < $1.dist }?.id

        var index = 0
        if let column {
            let list = visibleCards(column).filter { $0.id != id }
            let gap = cardSize.height + Self.spacing
            var seenFrame = false
            for (i, c) in list.enumerated() {
                // Lazy columns only have frames for cards on screen. Ones before the first on-screen card are
                // scrolled off above the pointer; the ones after the last are below it and don't count.
                guard var f = cardFrame(c.id) else {
                    if !seenFrame { index = i + 1 }
                    continue
                }
                seenFrame = true
                // Measure against the layout without the current gap, so the gap doesn't flicker.
                if column == targetColumn && i >= targetIndex { f.origin.y -= gap }
                if center.y > f.midY { index = i + 1 }
            }
        }
        if column != targetColumn || index != targetIndex {
            withAnimation(Theme.springy) {
                targetColumn = column
                targetIndex = index
            }
        }
    }

    /// Leans the card with the pointer's speed. A pointer that stops sends no more moves, so a moment without one
    /// lets the card swing back to hanging straight.
    private func lean(x: CGFloat) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        tilt = swing.moved(to: x, at: CACurrentMediaTime())
        swingRest?.cancel()
        swingRest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            self?.tilt = 0
        }
    }

    /// The spring the lean follows: tight while the pointer moves, loose enough to swing a few times once it stops,
    /// and the landing's own when the card is let go.
    var swingAnimation: Animation {
        if settling { return .spring(response: 0.26, dampingFraction: 0.82) }
        return tilt == 0 ? .spring(response: 0.6, dampingFraction: 0.32) : .spring(response: 0.28, dampingFraction: 0.7)
    }

    /// Springs the card into its gap (or back home), then commits.
    func end(commit: @escaping (UUID, UUID, Int) -> Void) {
        guard let id = cardID else { return }
        let landing = targetColumn != nil ? (placeholderFrame ?? startFrame) : startFrame
        swingRest?.cancel()
        tilt = 0
        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
            settling = true
            origin = landing.origin
        }
        let column = targetColumn, index = targetIndex
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            var t = Transaction(animation: nil)
            t.disablesAnimations = true
            withTransaction(t) {
                if let column { commit(id, column, index) }
                self.cardID = nil
                self.targetColumn = nil
                self.settling = false
                self.placeholderFrame = nil
            }
        }
    }
}

/// Turns the pointer's sideways speed into the angle a hanging card leans: moving right leaves its bottom behind on
/// the left, which is a clockwise (positive) turn.
struct CardSwing {
    static let maxTilt: Double = 13
    private static let degreesPerSpeed = 0.011  // per pt/s
    private var last: (x: CGFloat, time: TimeInterval)?
    private var speed: Double = 0

    mutating func moved(to x: CGFloat, at time: TimeInterval) -> Double {
        defer { last = (x, time) }
        guard let last else { return 0 }
        let dt = time - last.time
        // After a pause the old speed means nothing.
        if dt > 0.1 { speed = 0 }
        // Pointer events come in uneven bursts: smooth them, and don't let two close ones read as a jump.
        speed += (Double(x - last.x) / max(dt, 1.0 / 120) - speed) * 0.3
        return min(max(speed * Self.degreesPerSpeed, -Self.maxTilt), Self.maxTilt)
    }
}

// MARK: Column drag

extension BoardDragController {
    /// Drag-gesture change on a column header. `shown` is the on-screen column order.
    func columnDragChanged(_ id: UUID, shown: [UUID], start: CGPoint, location: CGPoint) {
        if columnGestureStart != start {  // A new gesture: forget an Escape from the last one.
            columnGestureStart = start
            columnCancelled = false
        }
        guard !columnCancelled, cardID == nil else { return }
        if columnID == nil {
            guard let frame = columnFrame(id), let source = shown.firstIndex(of: id) else { return }
            columnStart = frame
            columnGrabX = start.x - frame.minX
            columnX = frame.minX
            columnSource = source
            shownColumns = shown
            scrollStartX = scrollView?.contentView.bounds.minX ?? 0
            columnSettling = false
            columnTarget = source
            withAnimation(Theme.springy) { columnID = id }
            NSCursor.closedHand.push()
            cursorPushed = true
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event }  // Escape
                MainActor.assumeIsolated { self?.cancelColumnDrag() }
                return nil
            }
        }
        guard columnID == id else { return }
        columnLocation = location
        retargetColumn()
        updateAutoScroll()
    }

    /// Drag-gesture end on a column header. `commit` gets the column and its new index among the shown ones.
    func columnDragEnded(commit: @escaping (UUID, Int) -> Void) {
        columnGestureStart = nil
        if columnCancelled { columnCancelled = false; return }
        if isOutsideBoard(columnLocation) { columnTarget = columnSource }
        settleColumn(commit: commit)
    }

    private func cancelColumnDrag() {
        guard columnID != nil, !columnSettling else { return }
        columnCancelled = true
        withAnimation(Theme.springy) { columnTarget = columnSource }
        settleColumn(commit: { _, _ in })
    }

    private func retargetColumn() {
        guard let id = columnID, !columnSettling else { return }
        columnX = columnLocation.x - columnGrabX
        var index = columnSource
        if !isOutsideBoard(columnLocation) {
            let center = columnX + columnStart.width / 2
            let gap = columnStart.width + Self.columnSpacing
            index = 0
            for (i, c) in shownColumns.filter({ $0 != id }).enumerated() {
                guard var f = columnFrame(c) else { continue }
                // Measure against the layout without the gap, so the gap doesn't flicker.
                if i >= columnTarget { f.origin.x -= gap }
                if center > f.midX { index = i + 1 }
            }
        }
        if index != columnTarget {
            withAnimation(Theme.springy) { columnTarget = index }
        }
    }

    /// Springs the column into its gap (or back home), then commits.
    private func settleColumn(commit: @escaping (UUID, Int) -> Void) {
        guard let id = columnID else { return }
        stopColumnTracking()
        let index = columnTarget
        let scrolled = (scrollView?.contentView.bounds.minX ?? 0) - scrollStartX
        // At home the gap's frame may not be laid out yet; the start frame shifted by the scroll is exact.
        let landing = index == columnSource ? columnStart.minX - scrolled : (columnFrame(id)?.minX ?? columnStart.minX)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
            columnSettling = true
            columnX = landing
        }
        let source = columnSource
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            var t = Transaction(animation: nil)
            t.disablesAnimations = true
            withTransaction(t) {
                if index != source { commit(id, index) }
                self.columnID = nil
                self.columnSettling = false
            }
        }
    }

    private func stopColumnTracking() {
        autoScroll?.invalidate()
        autoScroll = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
    }

    private func isOutsideBoard(_ p: CGPoint) -> Bool {
        guard let sv = scrollView else { return false }
        return !CGRect(origin: .zero, size: sv.frame.size).insetBy(dx: -24, dy: -24).contains(p)
    }

    // Edge auto-scroll: within `edge` points of either side, scroll faster the closer the pointer is.
    private static let edge: CGFloat = 56

    private func autoScrollSpeed() -> CGFloat {
        guard let sv = scrollView, columnID != nil, !columnSettling, !isOutsideBoard(columnLocation) else { return 0 }
        let x = columnLocation.x, width = sv.frame.width
        if x < Self.edge { return -18 * (Self.edge - max(x, 0)) / Self.edge }
        if x > width - Self.edge { return 18 * (min(x, width) - (width - Self.edge)) / Self.edge }
        return 0
    }

    private func updateAutoScroll() {
        if autoScrollSpeed() == 0 {
            autoScroll?.invalidate()
            autoScroll = nil
        } else if autoScroll == nil {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.autoScrollTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            autoScroll = timer
        }
    }

    private func autoScrollTick() {
        let speed = autoScrollSpeed()
        guard speed != 0, let sv = scrollView, let doc = sv.documentView else { updateAutoScroll(); return }
        let clip = sv.contentView
        let maxX = max(0, doc.frame.width - clip.bounds.width)
        let x = min(max(clip.bounds.minX + speed, 0), maxX)
        guard x != clip.bounds.minX else { return }
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        sv.reflectScrolledClipView(clip)
        retargetColumn()
    }
}

/// Hands the enclosing NSScrollView (SwiftUI's ScrollView on macOS) to the drag controller.
struct EnclosingScrollViewReader: NSViewRepresentable {
    var found: (NSScrollView) -> Void

    func makeNSView(context: Context) -> NSView { Probe(found: found) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        let found: (NSScrollView) -> Void
        init(found: @escaping (NSScrollView) -> Void) { self.found = found; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let sv = enclosingScrollView { found(sv) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Where the dragged column will land.
struct ColumnDropGap: View {
    var color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(color.opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.55), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
            .transition(.opacity)
    }
}

// MARK: Frame lookup

/// Probe views of the cards and columns on screen, by id, and the board's own probe. Frames are converted to
/// board space (top-left origin, y down, like `.named("board")`) only when asked, i.e. during a drag.
@MainActor
final class BoardFrameRegistry {
    /// Every live probe per id. A card that moves between columns briefly has two (the old row is still being
    /// removed while the new one appears, and SwiftUI may refresh either after the other registers), so the
    /// lookup picks whichever is on screen rather than trusting the last one to register.
    private var cards: [UUID: [WeakView]] = [:]
    private var columns: [UUID: [WeakView]] = [:]
    /// Fills the board's coordinate space (the canvas ZStack).
    weak var board: NSView?

    private struct WeakView { weak var view: NSView? }

    private static func add(_ view: NSView, to list: inout [UUID: [WeakView]], id: UUID) {
        var views = (list[id] ?? []).filter { $0.view != nil }
        if !views.contains(where: { $0.view === view }) { views.append(WeakView(view: view)) }
        list[id] = views
    }

    private static func remove(_ view: NSView, from list: inout [UUID: [WeakView]], id: UUID) {
        let views = (list[id] ?? []).filter { $0.view != nil && $0.view !== view }
        list[id] = views.isEmpty ? nil : views
    }

    func register(_ view: NSView, role: FrameProbe.Role) {
        switch role {
        case .card(let id): Self.add(view, to: &cards, id: id)
        case .column(let id): Self.add(view, to: &columns, id: id)
        case .board: board = view
        }
    }

    /// Forgets `view` only; another probe for the same id stays.
    func unregister(_ view: NSView, role: FrameProbe.Role) {
        switch role {
        case .card(let id): Self.remove(view, from: &cards, id: id)
        case .column(let id): Self.remove(view, from: &columns, id: id)
        case .board: if board == nil || board === view { board = nil }
        }
    }

    func frame(card id: UUID) -> CGRect? { cards[id].flatMap(frame(of:)) }
    func frame(column id: UUID) -> CGRect? { columns[id].flatMap(frame(of:)) }

    private func frame(of views: [WeakView]) -> CGRect? {
        for w in views.reversed() { if let v = w.view, let f = frame(of: v) { return f } }
        return nil
    }

    func columnFrames() -> [UUID: CGRect] {
        columns.compactMapValues { frame(of: $0) }
    }

    /// `view`'s bounds in board space, or nil if it isn't in the board's view tree. Hidden probes don't count:
    /// a lazy column keeps some scrolled-off cards' views around hidden, and their frames may be stale.
    func frame(of view: NSView) -> CGRect? {
        guard let board, view.window === board.window, !view.isHiddenOrHasHiddenAncestor,
              view.ancestorShared(with: board) != nil else { return nil }
        return Self.rect(of: view, in: board)
    }

    /// `view`'s bounds in `board`'s coordinates with a top-left origin, whether or not either view is flipped.
    static func rect(of view: NSView, in board: NSView) -> CGRect {
        let r = view.convert(view.bounds, to: board)
        let b = board.bounds
        let y = board.isFlipped ? r.minY - b.minY : b.maxY - r.maxY
        return CGRect(x: r.minX - b.minX, y: y, width: r.width, height: r.height)
    }
}

/// A marker view behind a card, column or the board: registers itself so its frame can be measured on
/// demand. It never hit-tests or draws, and reports nothing while the board scrolls.
struct FrameProbe: NSViewRepresentable {
    enum Role: Equatable { case card(UUID), column(UUID), board }
    var registry: BoardFrameRegistry
    var role: Role

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        if let old = view.registered, old.registry !== registry || old.role != role {
            old.registry.unregister(view, role: old.role)
        }
        view.registered = (registry, role)
        registry.register(view, role: role)
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        if let old = view.registered { old.registry.unregister(view, role: old.role) }
        view.registered = nil
    }

    final class ProbeView: NSView {
        var registered: (registry: BoardFrameRegistry, role: Role)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// The drop gap's frame. It only exists during a drag, so reporting it continuously is cheap.
struct PlaceholderFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

extension View {
    func reportFrame<K: PreferenceKey>(_ key: K.Type, _ make: @escaping (CGRect) -> K.Value) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: key, value: make(g.frame(in: .named(BoardDragController.space))))
        })
    }
}

/// The dashed outline of a card that's on its way.
struct LandingOutline: View {
    var color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 9)
            .fill(color.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(color.opacity(0.55), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
    }
}

/// Where the dragged card will land.
struct DropGap: View {
    var height: CGFloat
    var color: Color

    var body: some View {
        LandingOutline(color: color)
            .frame(height: height)
            .reportFrame(PlaceholderFrameKey.self) { $0 }
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
    }
}

/// Remembers a board's horizontal scroll offset (`BoardScrollStore`) and puts it back when the board
/// is shown again. Restores once per appearance: as soon as the columns have laid out wide enough,
/// or never if the user starts scrolling first. Recording only starts after that, so the initial
/// layout at x = 0 can't overwrite the saved offset.
struct BoardScrollMemoryReader: NSViewRepresentable {
    var boardID: UUID

    func makeNSView(context: Context) -> NSView { Probe(boardID: boardID) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        let boardID: UUID
        private weak var scrollView: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var target: Double = 0
        private var restoring = false
        private var deadline: Task<Void, Never>?

        init(boardID: UUID) { self.boardID = boardID; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, scrollView == nil, let sv = enclosingScrollView else { return }
            attach(to: sv)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { detach() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func attach(to sv: NSScrollView) {
            scrollView = sv
            let clip = sv.contentView
            clip.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            target = MainActor.assumeIsolated { BoardScrollStore.shared.offset(for: boardID) }
            restoring = target > 0
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.boundsChanged() }
            })
            if let doc = sv.documentView {
                doc.postsFrameChangedNotifications = true
                observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.tryRestore() }
                })
            }
            // The user took over: leave their scrolling alone.
            observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: sv, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishRestoring() }
            })
            guard restoring else { return }
            tryRestore()
            deadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.tryRestore(force: true)
            }
        }

        /// Scrolls to the saved offset if the content is wide enough (or `force`, clamped, when we give up waiting).
        private func tryRestore(force: Bool = false) {
            guard restoring, let sv = scrollView, let doc = sv.documentView else { return }
            let clip = sv.contentView
            let content = Double(doc.frame.width), viewport = Double(clip.bounds.width)
            guard force || BoardScrollOffsets.isReachable(target, contentWidth: content, viewportWidth: viewport) else { return }
            let x = BoardScrollOffsets.clamp(target, contentWidth: content, viewportWidth: viewport)
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
            sv.reflectScrolledClipView(clip)
            finishRestoring()
        }

        private func finishRestoring() {
            restoring = false
            deadline?.cancel()
            deadline = nil
        }

        private func boundsChanged() {
            guard !restoring, let clip = scrollView?.contentView else { return }
            BoardScrollStore.shared.set(Double(clip.bounds.minX), for: boardID)
        }

        private func detach() {
            if !restoring, let clip = scrollView?.contentView {
                MainActor.assumeIsolated {
                    BoardScrollStore.shared.set(Double(clip.bounds.minX), for: boardID)
                    BoardScrollStore.shared.flush()
                }
            }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            deadline?.cancel()
            scrollView = nil
        }
    }
}
