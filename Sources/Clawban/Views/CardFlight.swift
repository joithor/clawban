import SwiftUI
import AppKit

// Cards that change column without the user dragging them (auto-moves, Linear, the mate, "Move to") are carried there
// by the claw: it comes down from the top of the board, takes the card, runs along and puts it in its new place.
// The store has already moved the card; this only shows it. The card's real row waits, invisible, at the far end.

/// A card that changed column, as the store saw it.
struct CardRelocation {
    var old: Card
    var new: Card
    /// The cards that were below it in its old column: where the gap it leaves goes.
    var following: Set<UUID>
}

/// One card on its way.
@MainActor
@Observable
final class CardFlight: Identifiable {
    let id = UUID()
    let cardID: UUID
    /// The column it leaves and the cards that were below it there.
    let source: UUID
    let following: Set<UUID>
    let size: CGSize
    /// Top-left of the card in board space. Apart, because the trolley and the winch each move at their own pace.
    var x: CGFloat
    var y: CGFloat
    /// How far the claw hangs above the card.
    var reach: CGFloat
    var held = false
    var lifted = false
    var tilt: Double = 0
    /// The card is drawn here, not yet (or no longer) in its column.
    var shown: Bool
    /// The claw left its old column, which closes up.
    var departed = false
    /// It's in its new row; only the claw is still here.
    var landed = false
    /// It goes somewhere that can't show it (a collapsed column, or a row scrolled out of sight): shrinks away there.
    var vanishing = false
    /// Where it goes; nil when that isn't on this board.
    @ObservationIgnored var destination: UUID?
    @ObservationIgnored var task: Task<Void, Never>?

    init(_ move: CardRelocation, from frame: CGRect?, size: CGSize, destination: UUID?) {
        cardID = move.new.id
        source = move.old.columnID
        following = move.following
        self.size = size
        self.destination = destination
        x = frame?.minX ?? 0
        y = frame?.minY ?? FlightPlan.above(height: size.height)
        reach = frame.map { FlightPlan.raised(above: $0.minY) } ?? 0
        shown = frame != nil
        departed = frame == nil
        if frame == nil { held = true; lifted = true }
    }
}

/// Where a carried card goes and how long that takes; no state.
enum FlightPlan {
    struct Landing: Equatable {
        var origin: CGPoint
        /// False when the card's row isn't in sight there.
        var visible: Bool
    }

    /// A column's header: cards start below it.
    static let header: CGFloat = 44

    /// The card's frame when it's really in sight in its column (a lazy column keeps rows just outside it).
    static func inSight(card: CGRect?, column: CGRect?) -> CGRect? {
        guard let card, let column, card.midY > column.minY + header, card.midY < column.maxY,
              card.midX > column.minX, card.midX < column.maxX else { return nil }
        return card
    }

    /// Nil when the column isn't on screen.
    static func landing(card: CGRect?, column: CGRect?, size: CGSize) -> Landing? {
        guard let column else { return nil }
        if let card = inSight(card: card, column: column) { return Landing(origin: card.origin, visible: true) }
        // Moved cards arrive at the top, so a row with no frame is up there.
        let below = card.map { $0.midY >= column.maxY } ?? false
        return Landing(origin: CGPoint(x: column.midX - size.width / 2,
                                       y: below ? column.maxY - size.height : column.minY + header), visible: false)
    }

    /// How high a card is carried: clear of both ends, and low enough to keep the claw's fingers on the board.
    static func carryHeight(from: CGFloat, to: CGFloat) -> CGFloat { max(min(from, to) - 34, 36) }

    /// Out of sight above the board: the card, and the claw over a card that's at `y`.
    static func above(height: CGFloat) -> CGFloat { -height - 30 }
    static func raised(above y: CGFloat) -> CGFloat { max(y, 0) + CarryingClaw.grip + 10 }

    static func duration(distance: CGFloat) -> Double { min(0.24 + abs(distance) / 2200, 0.7) }
}

/// The cards the claw is carrying on one board.
@MainActor
@Observable
final class CardFlights {
    private(set) var flights: [CardFlight] = []
    /// How many cards have come to rest in each column while the board was on screen, carried or dropped there by the user.
    private(set) var arrivals: [UUID: Int] = [:]

    /// A sync can move a whole column at once. More than this many just slide, like they always did.
    static let limit = 6
    /// Between one claw setting off and the next.
    private static let stagger = 0.45

    @ObservationIgnored private let frames: BoardFrameRegistry

    init(frames: BoardFrameRegistry) { self.frames = frames }

    /// The card is in the air: its row keeps its place but doesn't draw it.
    func carries(_ cardID: UUID) -> Bool { flights.contains { $0.cardID == cardID && !$0.landed } }

    /// The room `column` keeps for cards the claw hasn't lifted yet, by the card each gap is above (nil: the end).
    func gaps(in column: UUID, cardIDs: [UUID]) -> [UUID?: CGFloat] {
        var out: [UUID?: CGFloat] = [:]
        for f in flights where f.source == column && !f.departed {
            out[cardIDs.first(where: f.following.contains), default: 0] += f.size.height + BoardDragController.spacing
        }
        return out
    }

    /// Cards just changed column. Runs before SwiftUI lays out the change, so the frames are still the old ones.
    func cardsMoved(_ moves: [CardRelocation], boardID: UUID, dragged: UUID?) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              frames.board?.window?.occlusionState.contains(.visible) == true else { return }
        var waiting = 0
        for move in moves.sorted(by: { $0.old.sortOrder < $1.old.sortOrder }) {
            let destination = move.new.boardID == boardID && !move.new.pendingArchive ? move.new.columnID : nil
            if move.new.id == dragged { arrived(in: destination); continue }
            if let i = flights.firstIndex(where: { $0.cardID == move.new.id }) {
                // Moved again on the way: it goes on from where it is.
                if !flights[i].landed { flights[i].destination = destination; continue }
                flights[i].task?.cancel()
                flights.remove(at: i)
            }
            guard flights.count < Self.limit else { arrived(in: destination); continue }
            let here = move.old.boardID == boardID
            let from = here ? FlightPlan.inSight(card: frames.frame(card: move.old.id),
                                                 column: frames.frame(column: move.old.columnID)) : nil
            guard from != nil || destination.flatMap(frames.frame(column:)) != nil else { continue }
            let flight = CardFlight(move, from: from, size: from?.size ?? CGSize(width: 276, height: 80), destination: destination)
            flights.append(flight)
            let delay = Double(waiting) * Self.stagger
            waiting += 1
            flight.task = Task { [weak self] in
                try? await self?.fly(flight, after: delay)
                // Cancelled: `cancel` (or the card's next flight) already took it off.
                if !Task.isCancelled { self?.flights.removeAll { $0 === flight } }
            }
        }
    }

    func arrived(in column: UUID?) {
        if let column { arrivals[column, default: 0] += 1 }
    }

    /// The board went off screen: every card is simply where it belongs.
    func cancel() {
        guard !flights.isEmpty else { return }
        flights.forEach { $0.task?.cancel() }
        flights = []
    }

    private func landing(_ f: CardFlight) -> FlightPlan.Landing? {
        guard let column = f.destination else { return nil }
        return FlightPlan.landing(card: frames.frame(card: f.cardID), column: frames.frame(column: column), size: f.size)
    }

    private func wait(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    private func fly(_ f: CardFlight, after delay: Double) async throws {
        try await wait(delay)
        if f.shown {
            let down = FlightPlan.duration(distance: f.reach)
            withAnimation(.easeOut(duration: down)) { f.reach = 0 }
            try await wait(down)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.62)) { f.held = true }
            try await wait(0.14)
            withAnimation(Theme.springy) { f.departed = true; f.lifted = true }
        } else {
            // It comes from somewhere that isn't on screen: down from above, once its new row is laid out.
            try await wait(0.35)
            guard let target = landing(f) else { return }
            f.x = target.origin.x
            f.shown = true
        }

        // Scrolling, or another move, can take the landing place away while the card is in the air: follow it.
        for _ in 0..<3 {
            guard let target = landing(f) else { return try await flyAway(f) }
            if abs(f.x - target.origin.x) > 1 { try await carry(f, to: target) }
            guard let target = landing(f) else { return try await flyAway(f) }
            let down = FlightPlan.duration(distance: target.origin.y - f.y)
            withAnimation(.smooth(duration: down)) {
                f.x = target.origin.x
                f.y = target.origin.y
                f.lifted = false
                f.vanishing = !target.visible
            }
            try await wait(down)
            guard let now = landing(f), now.visible != target.visible || abs(now.origin.x - f.x) + abs(now.origin.y - f.y) > 40
            else { break }
            withAnimation(Theme.springy) { f.lifted = true; f.vanishing = false }
        }

        withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) { f.held = false }
        try await wait(0.12)
        var t = Transaction(animation: nil)
        t.disablesAnimations = true
        withTransaction(t) { f.landed = true }
        arrived(in: f.destination)
        let up = FlightPlan.duration(distance: f.y)
        withAnimation(.easeIn(duration: up)) { f.reach = FlightPlan.raised(above: f.y) }
        try await wait(up)
    }

    /// Up, then along, leaning back like a card hanging from a moving trolley.
    private func carry(_ f: CardFlight, to target: FlightPlan.Landing) async throws {
        let height = FlightPlan.carryHeight(from: f.y, to: target.origin.y)
        let up = FlightPlan.duration(distance: f.y - height)
        withAnimation(.easeInOut(duration: up)) { f.y = height }
        try await wait(up * 0.75)
        let dx = target.origin.x - f.x
        let along = FlightPlan.duration(distance: dx) + 0.1
        withAnimation(.easeInOut(duration: along)) { f.x = target.origin.x }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { f.tilt = dx > 0 ? 8 : -8 }
        try await wait(along * 0.6)
        withAnimation(.spring(response: 0.6, dampingFraction: 0.32)) { f.tilt = 0 }
        try await wait(along * 0.4)
    }

    /// Its new place isn't on screen (a hidden column, another board): up and out.
    private func flyAway(_ f: CardFlight) async throws {
        let up = FlightPlan.duration(distance: f.y + f.size.height)
        withAnimation(.easeIn(duration: up)) { f.y = FlightPlan.above(height: f.size.height) }
        try await wait(up)
    }
}

// MARK: Views

/// The cards in the air, over the board's columns. Clipped to the board, whose top edge is where the cables come from.
struct CardFlightsLayer: View {
    var flights: CardFlights
    var board: Board

    var body: some View {
        if !flights.flights.isEmpty {
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(flights.flights) { FlyingCard(flight: $0, board: board) }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Its own view, so a card in the air re-renders only this and not the board.
private struct FlyingCard: View {
    @Environment(AppStore.self) private var store
    var flight: CardFlight
    var board: Board

    var body: some View {
        if let card = store.card(flight.cardID) {
            CardView(card: card, board: board, floating: true, relations: store.summary(for: board.id).relations[card.id])
                .environment(\.clawGrip, flight.held ? 1 : 0)
                .frame(width: flight.size.width)
                .scaleEffect(flight.vanishing ? 0.3 : 1, anchor: .top)
                .opacity(flight.landed || flight.vanishing ? 0 : 1)
                .overlay(alignment: .top) {
                    CarryingClaw(open: flight.held ? CarryingClaw.holding : 1, hoisted: true).offset(y: -flight.reach)
                }
                .scaleEffect(flight.lifted ? 1.045 : 1)
                .rotationEffect(.degrees(flight.tilt), anchor: CarryingClaw.pivot(cardHeight: flight.size.height))
                .shadow(color: .black.opacity(Theme.shadowOpacity(flight.lifted ? 0.6 : 0)),
                        radius: flight.lifted ? 24 : 3, y: flight.lifted ? 16 : 1)
                .overlay(alignment: .top) { HoistCable().offset(y: -flight.reach) }
                .opacity(flight.shown ? 1 : 0)
                .offset(x: flight.x)
                .offset(y: flight.y)
        }
    }
}
