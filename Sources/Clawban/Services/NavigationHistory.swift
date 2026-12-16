import AppKit
import SwiftUI

/// Where the user is: the board on show and the card panel open on it, if any.
struct NavLocation: Equatable {
    var boardID: UUID?
    var cardID: UUID?
}

/// A browser's back/forward list over `NavLocation`s. Pure, so it's testable.
struct NavStack {
    /// The most places kept.
    static let limit = 100

    private(set) var entries: [NavLocation] = []
    private(set) var index = -1

    var current: NavLocation? { entries.indices.contains(index) ? entries[index] : nil }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index >= 0 && index < entries.count - 1 }

    /// Notes that the user is now at `location`. Where it's already the current place (what happens after a
    /// back or forward lands), nothing changes; anywhere else drops the forward list, as a browser does.
    mutating func visit(_ location: NavLocation) {
        if location == current { return }
        if index < entries.count - 1 { entries.removeSubrange((index + 1)...) }
        entries.append(location)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        index = entries.count - 1
    }

    /// Moves one place back, skipping places `resolve` has no answer for (a deleted board) and places that
    /// resolve to where the user already is. `resolve` may also adjust a place (a card that's gone is dropped).
    /// Returns where it landed, or nil, staying put, when there's nowhere to go.
    mutating func back(resolve: (NavLocation) -> NavLocation?) -> NavLocation? {
        step(-1, resolve: resolve)
    }

    mutating func forward(resolve: (NavLocation) -> NavLocation?) -> NavLocation? {
        step(1, resolve: resolve)
    }

    private mutating func step(_ direction: Int, resolve: (NavLocation) -> NavLocation?) -> NavLocation? {
        let here = current
        var i = index + direction
        while entries.indices.contains(i) {
            if let place = resolve(entries[i]), place != here {
                entries[i] = place
                index = i
                return place
            }
            i += direction
        }
        return nil
    }
}

/// The main window's back/forward history. ContentView records every change of board or card panel; Back and
/// Forward (toolbar buttons, ⌘[ and ⌘], the mouse's side buttons) move through it.
@MainActor @Observable
final class NavigationHistory {
    private var stack = NavStack()

    var canGoBack: Bool { stack.canGoBack }
    var canGoForward: Bool { stack.canGoForward }

    func record(_ location: NavLocation) { stack.visit(location) }

    func goBack(in store: AppStore) {
        guard let place = stack.back(resolve: { Self.resolve($0, in: store) }) else { return }
        show(place, in: store)
    }

    func goForward(in store: AppStore) {
        guard let place = stack.forward(resolve: { Self.resolve($0, in: store) }) else { return }
        show(place, in: store)
    }

    /// The place as it can be shown now: nil when its board is gone, without its card when that's gone.
    static func resolve(_ place: NavLocation, in store: AppStore) -> NavLocation? {
        guard let boardID = place.boardID, store.board(boardID) != nil else { return nil }
        var place = place
        if let cardID = place.cardID, store.card(cardID)?.boardID != boardID { place.cardID = nil }
        return place
    }

    private func show(_ place: NavLocation, in store: AppStore) {
        store.selectedBoardID = place.boardID
        store.selectedCardID = place.cardID
    }
}

extension Notification.Name {
    /// Back or Forward in the main window's history (menu, mouse buttons).
    static let navigateBack = Notification.Name("clawban.navigateBack")
    static let navigateForward = Notification.Name("clawban.navigateForward")
}

/// Turns the mouse's side buttons into Back and Forward in its window, as in a browser.
struct MouseNavigationMonitor: NSViewRepresentable {
    /// `NSEvent.buttonNumber` of the back and forward buttons.
    static let backButton = 3
    static let forwardButton = 4

    var back: () -> Void
    var forward: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.back = back
        view.forward = forward
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.removeMonitor() }

    @MainActor
    final class MonitorView: NSView {
        var back: () -> Void = {}
        var forward: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
                guard let self else { return event }
                return MainActor.assumeIsolated { self.handle(event) ? nil : event }
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// True when the click was a side button on this window, with no sheet over it.
        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil else { return false }
            switch event.buttonNumber {
            case MouseNavigationMonitor.backButton: back()
            case MouseNavigationMonitor.forwardButton: forward()
            default: return false
            }
            return true
        }
    }
}
