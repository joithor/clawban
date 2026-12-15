import AppKit
import Foundation

/// `clawban://board/<id>`, `clawban://board/<id>/mate`, `clawban://board/<id>/inbox` and `clawban://card/<id>`.
enum DeepLink: Equatable {
    case board(UUID)
    case mate(UUID)
    /// The board's mate panel with its inbox tray open.
    case inbox(UUID)
    case card(UUID)

    static let scheme = "clawban"

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        // clawban://board/<id> parses as host "board", path "/<id>".
        var parts = url.pathComponents.filter { $0 != "/" }
        if let host = url.host, !host.isEmpty { parts.insert(host, at: 0) }
        guard parts.count >= 2, let id = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0].lowercased() {
        case "board":
            switch parts.count >= 3 ? parts[2].lowercased() : "" {
            case "mate", "master": self = .mate(id)  // master: links from before the rename
            case "inbox": self = .inbox(id)
            default: self = .board(id)
            }
        case "card": self = .card(id)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case .board(let id): URL(string: "clawban://board/\(id.uuidString)")!
        case .mate(let id): URL(string: "clawban://board/\(id.uuidString)/mate")!
        case .inbox(let id): URL(string: "clawban://board/\(id.uuidString)/inbox")!
        case .card(let id): URL(string: "clawban://card/\(id.uuidString)")!
        }
    }

    var string: String { url.absoluteString }

    /// What a bare link to it reads as in chat.
    var label: String {
        switch self {
        case .board: "Open board"
        case .mate: "Open mate"
        case .inbox: "Open inbox"
        case .card: "Open card"
        }
    }

    /// Markdown link for agents to hand back to the user.
    var markdown: String { "[Open in Clawban](\(string))" }
}

/// Applies deep links to the UI: selects the board or card and brings the main window forward.
@MainActor
enum Navigator {
    /// Set by the main window so code outside views can reopen it after it was closed.
    static var openMainWindow: (() -> Void)?
    /// The app's store, for URLs that arrive through the app delegate.
    static weak var store: AppStore?

    /// Opens a clawban:// URL. A link that arrives before the main window exists is applied once it appears.
    @discardableResult
    static func handle(_ url: URL) -> Bool {
        guard let link = DeepLink(url: url), let store else { return false }
        if openMainWindow == nil {
            // Cold launch: the window hasn't appeared yet. Select now; bring it forward when it shows.
            pending = link
        }
        return open(link, store: store)
    }

    /// A link to re-apply when the main window first appears.
    static var pending: DeepLink?

    static func mainWindowAppeared() {
        guard let link = pending, let store else { return }
        pending = nil
        open(link, store: store)
    }

    @discardableResult
    static func open(_ link: DeepLink, store: AppStore) -> Bool {
        switch link {
        case .board(let id):
            guard store.board(id) != nil else { return false }
            store.selectedBoardID = id
            store.selectedCardID = nil
        case .mate(let id):
            guard store.board(id) != nil else { return false }
            store.selectedBoardID = id
            store.selectedCardID = nil
            store.matePanelOpen = true
        case .inbox(let id):
            guard store.board(id) != nil else { return false }
            store.selectedBoardID = id
            store.selectedCardID = nil
            store.openMatePanel(for: id, tab: .chat)
            store.inboxExpandRequest = id
        case .card(let id):
            guard let card = store.card(id) else { return false }
            store.selectedBoardID = card.boardID
            store.selectedCardID = id
        }
        bringForward()
        return true
    }

    static func bringForward() {
        let hasMain = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        if !hasMain { openMainWindow?() }
        NSApp.activate()
        NSApp.windows.first { $0.canBecomeMain && $0.isVisible }?.makeKeyAndOrderFront(nil)
        // openWindow presents asynchronously: raise it once it exists.
        if !hasMain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApp.activate()
                NSApp.windows.first { $0.canBecomeMain && $0.isVisible }?.makeKeyAndOrderFront(nil)
            }
        }
    }
}
