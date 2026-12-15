import AppKit
import SwiftUI

/// ⌘V on the board (no text field focused) with a GitHub PR link or a Linear issue on the clipboard: opens the one
/// T3 session that has it, else opens ⌘K with the link filled in. Anything else pastes as usual.
struct PastedLinkRouter: NSViewRepresentable {
    var store: AppStore
    /// Opens ⌘K with this text in it.
    var openSearch: (String) -> Void

    func makeNSView(context: Context) -> RouterView { RouterView() }

    func updateNSView(_ view: RouterView, context: Context) {
        view.store = store
        view.openSearch = openSearch
    }

    static func dismantleNSView(_ view: RouterView, coordinator: ()) { view.removeMonitor() }

    /// What a paste does: the T3 thread or Rex pane to open, the card to show (no open target), or ⌘K with the text.
    enum Action: Equatable {
        case openThread(String)
        case openRex(sessionID: String, blockID: String)
        case showCard(UUID)
        case search(String)
    }

    /// Pure, so it's testable: nil when the clipboard isn't a PR or Linear link (paste as usual).
    static func action(for text: String, cards: [Card]) -> Action? {
        guard let ref = AgentSearch.PastedReference.parse(text) else { return nil }
        let matches = AgentSearch.agentCards(for: ref, in: cards)
        if matches.count == 1, let card = matches.first {
            if card.agent?.effectiveRuntime == .rex, let rex = card.agent?.rex {
                return .openRex(sessionID: rex.sessionID, blockID: rex.blockID)
            }
            if let link = card.agent?.link { return .openThread(link) }
            return .showCard(card.id)
        }
        return .search(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A click on something that isn't a text input (or sits inside one) lets go of the focused text.
    static func clickReleasesTextFocus(hit: NSView?) -> Bool {
        var view = hit
        while let v = view {
            if v is NSText || v is NSTextField { return false }
            if let scroll = v as? NSScrollView, scroll.documentView is NSText { return false }
            view = v.superview
        }
        return true
    }

    @MainActor
    final class RouterView: NSView {
        var store: AppStore?
        var openSearch: ((String) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                guard let self else { return event }
                if event.type == .leftMouseDown {
                    MainActor.assumeIsolated { self.releaseTextFocus(for: event) }
                    return event
                }
                guard MainActor.assumeIsolated({ self.handle(event) }) else { return event }
                return nil
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// Clicking the board doesn't move focus off the mate chat's text view (SwiftUI views don't take it), so ⌘V
        /// would keep pasting into the chat. A click outside every text input lets go of it.
        private func releaseTextFocus(for event: NSEvent) {
            guard let window, event.window === window, window.firstResponder is NSText,
                  let content = window.contentView else { return }
            let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
            if PastedLinkRouter.clickReleasesTextFocus(hit: hit) { window.makeFirstResponder(nil) }
        }

        /// True when the paste was handled here.
        private func handle(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil,
                  !(window.firstResponder is NSText),
                  let store, let text = NSPasteboard.general.string(forType: .string),
                  let action = PastedLinkRouter.action(for: text, cards: store.cardsWithAgents) else { return false }
            switch action {
            case .openThread(let link):
                if let card = store.cardsWithAgents.first(where: { $0.agent?.link == link }),
                   card.agent?.hasUnreadFinish() == true {
                    store.markFinishRead(cardID: card.id)
                }
                AgentOpener.openT3Link(link)
            case .openRex(let sessionID, let blockID):
                if let card = store.cardsWithAgents.first(where: { $0.agent?.rex?.sessionID == sessionID && $0.agent?.rex?.blockID == blockID }),
                   card.agent?.hasUnreadFinish() == true {
                    store.markFinishRead(cardID: card.id)
                }
                Task { @MainActor in
                    if let warning = await AgentOpener.openRex(sessionID: sessionID, blockID: blockID), !warning.isEmpty {
                        store.notice = warning
                    }
                }
            case .showCard(let id):
                if let card = store.card(id) {
                    store.selectedBoardID = card.boardID
                    store.selectedCardID = card.id
                }
            case .search(let query):
                openSearch?(query)
            }
            return true
        }
    }
}
