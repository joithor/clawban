import AppKit
import SwiftUI

/// A card ⌘-clicked on the board, for the open mate chat to mention at its cursor.
struct MateMentionRequest: Equatable {
    var id = UUID()
    var cardID: UUID
}

/// Whether ⌘ is held, app-wide. One monitor for the whole board; only a hovered card reads it.
@MainActor @Observable
final class CommandKey {
    static let shared = CommandKey()
    private(set) var isDown = false
    @ObservationIgnored private var monitor: Any?

    private init() {
        isDown = NSEvent.modifierFlags.contains(.command)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let down = event.modifierFlags.contains(.command)
            if self?.isDown != down { self?.isDown = down }
            return event
        }
        // ⌘ released while another app was in front never sends us a flagsChanged.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { CommandKey.shared.isDown = false }
        }
    }
}

/// Holding ⌘ over a card while the mate panel is open fades in "Click to add to the mate chat".
struct MateMentionHint: ViewModifier {
    var active: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        // `hovering` first: cards the pointer isn't on never read the ⌘ state, so pressing ⌘ redraws one card.
        let show = active && hovering && CommandKey.shared.isDown
        return content
            .onHover { h in if active || !h { hovering = h } }
            .overlay {
                if show {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9).fill(Theme.card.opacity(0.88))
                        RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.accent.opacity(0.7), lineWidth: 1.5)
                        Label("Click to add to the mate chat", systemImage: "at")
                            .uiFont(size: 12.5, weight: .semibold)
                            .foregroundStyle(Theme.accent)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: show)
    }
}

extension Navigator {
    /// ⌘-click on a card link (in the chat, a canvas or the inbox) with the mate panel open: mention the card in the
    /// composer instead of opening it. Returns true when it did.
    @discardableResult
    static func mentionIfCommandHeld(_ url: URL, store: AppStore? = nil) -> Bool {
        guard let store = store ?? Self.store, store.matePanelOpen,
              NSEvent.modifierFlags.contains(.command),
              case .card(let id)? = DeepLink(url: url), let card = store.card(id) else { return false }
        mention(card.id, boardID: card.boardID, store: store)
        return true
    }

    /// Asks the open chat to mention the card at its cursor; the Canvas tab has no composer, so it shows the chat.
    static func mention(_ cardID: UUID, boardID: UUID, store: AppStore) {
        if store.matePanel(for: boardID).tab == .canvas {
            store.updateMatePanel(for: boardID) { $0.tab = .chat }
        }
        store.mateMentionRequest = MateMentionRequest(cardID: cardID)
    }
}
