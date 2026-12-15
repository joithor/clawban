import SwiftUI

/// Frames of the board canvas and its safe area, for the mate panel to dock to.
@MainActor
@Observable
final class CardPanelLayout {
    /// Global frames reported by BoardView: the board canvas, and the safe frame below the stats bar.
    var canvas: CGRect = .zero
    var safe: CGRect = .zero
    /// The visible board area the panel docks to: never under the stats bar, banners or mate panel.
    var area: CGRect {
        let r = canvas.intersection(safe)
        return r.isNull ? .zero : r
    }
}

/// Escape closes the mate panel when it's open. (An open card popover handles Escape itself.) It only exists
/// while the panel is open, so Escape keeps its usual meaning everywhere else. Its own view, so selection
/// changes don't re-evaluate ContentView.
struct CloseCardPanelShortcut: View {
    @Environment(AppStore.self) private var store
    var body: some View {
        if store.selectedCardID == nil, store.matePanelOpen {
            Button("Close Mate") { withAnimation(Theme.springy) { store.matePanelOpen = false } }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// MARK: Lazy menus

/// One entry of a menu built on click. The panel's pickers are themed buttons that build a native
/// NSMenu only when pressed, so opening the panel creates no popup-button controls.
struct MenuChoice {
    var title: String
    var image: NSImage? = nil
    var checked = false
    var action: () -> Void

    /// The board's columns as a card's statuses. `move` gets the picked column, unless the card is already in it.
    @MainActor
    static func statuses(_ card: Card, _ board: Board, move: @escaping (UUID) -> Void) -> [MenuChoice] {
        board.columns.map { c in
            MenuChoice(title: c.name, image: .tinted("circle.fill", Theme.accent(for: c), pointSize: 9),
                       checked: c.id == card.columnID) {
                if c.id != card.columnID { move(c.id) }
            }
        }
    }

    /// Pops the menu up under the pointer with the checked item aligned to it, like a popup button.
    @MainActor
    static func popUp(_ choices: [MenuChoice]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var selected: NSMenuItem?
        for choice in choices {
            let item = ClosureMenuItem(title: choice.title, handler: choice.action)
            item.image = choice.image
            item.state = choice.checked ? .on : .off
            if choice.checked { selected = item }
            menu.addItem(item)
        }
        menu.popUp(positioning: selected, at: NSEvent.mouseLocation, in: nil)
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private var handler: () -> Void = {}

    convenience init(title: String, handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.handler = handler
        target = self
    }

    @objc private func fire() { handler() }
}

extension NSImage {
    /// An SF Symbol drawn in one color, for menu items.
    static func tinted(_ symbol: String, _ color: Color, pointSize: CGFloat = 12) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(.init(paletteColors: [NSColor(color)]))
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }
}

/// The up/down chevron that marks a button as a menu.
struct MenuChevron: View {
    var body: some View {
        Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(Theme.textFaint)
    }
}
