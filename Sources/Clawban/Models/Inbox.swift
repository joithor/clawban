import Foundation

/// Something a board's minion brought to the user with `clawban_tell_mate`: a decision, an action or an FYI.
/// Open items wait in the mate panel's inbox tray until the user answers or dismisses them.
struct InboxItem: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case decision, action, fyi

        var label: String {
            switch self {
            case .decision: return "Decision"
            case .action: return "Action"
            case .fyi: return "FYI"
            }
        }

        var symbol: String {
            switch self {
            case .decision: return "arrow.triangle.branch"
            case .action: return "hand.point.right.fill"
            case .fyi: return "info.circle"
            }
        }

        /// Decisions and actions need the user; an FYI doesn't.
        var needsUser: Bool { self != .fyi }
    }

    /// One answer the user can pick with a click.
    struct Option: Codable, Hashable {
        var label: String
        var detail: String?
    }

    /// A short id the mate can pass to `clawban_inbox_resolve`.
    var id: String = InboxItem.newID()
    var kind: Kind
    /// One line.
    var summary: String
    /// The minion's full message, markdown.
    var detail: String
    var cardID: UUID?
    /// A small HTML page (or fragment) the minion drew for the item; the tray shows it inline. Preferred over `detail`.
    var html: String?
    var options: [Option]?
    /// Index into `options` of the minion's recommendation.
    var pick: Int?
    var createdAt: Date = .now
    /// Set once the user answered or dismissed it.
    var resolvedAt: Date?
    /// What happened: the answer, or "Dismissed".
    var resolution: String?
    /// When it went out in an `[Clawban] Inbox while it was quiet` digest to the mate.
    var digestedAt: Date?
    /// When the user was notified about it (decisions and actions only, and only if the mate didn't settle it).
    var notifiedAt: Date?
    /// When the user took it to the mate to talk through (or the mate raised it with them in chat). While set the
    /// item is still open, but the mate has it: it leaves the user's count and notifications until it's resolved.
    var discussedAt: Date?

    /// The card it's about: `cardID`, else the first `clawban://card/<id>` link in the message (the minion often
    /// leaves `card` out and just links it).
    var linkedCardID: UUID? {
        if let cardID { return cardID }
        for text in [detail, summary] {
            guard let r = text.range(of: "clawban://card/") else { continue }
            let id = text[r.upperBound...].prefix(36)
            if let uuid = UUID(uuidString: String(id)) { return uuid }
        }
        return nil
    }

    /// The summary without a leading "[decision]" tag (older items have one).
    var displaySummary: String { InboxActions.stripKindTag(summary) }

    var isOpen: Bool { resolvedAt == nil }
    /// Open, and being talked through with the mate.
    var isHeld: Bool { resolvedAt == nil && discussedAt != nil }
    var choices: [Option] { options ?? [] }

    static func newID() -> String { "ib-" + String(UUID().uuidString.lowercased().prefix(6)) }
}

extension Board {
    /// Open inbox items, oldest first.
    var openInbox: [InboxItem] { (inbox ?? []).filter(\.isOpen) }
    /// Resolved inbox items, newest first.
    var resolvedInbox: [InboxItem] {
        (inbox ?? []).filter { !$0.isOpen }.sorted { ($0.resolvedAt ?? .distantPast) > ($1.resolvedAt ?? .distantPast) }
    }
    /// Open items the mate doesn't have, FYIs included.
    var openInboxCount: Int { inbox?.reduce(0) { $0 + ($1.isOpen && !$1.isHeld ? 1 : 0) } ?? 0 }
    /// The sidebar's badge: the open decisions and actions, read from the board value the row already has. FYIs
    /// wait in the tray without one, since they ask nothing of the user.
    var inboxNeedsUserCount: Int {
        inbox?.reduce(0) { $0 + ($1.isOpen && !$1.isHeld && $1.kind.needsUser ? 1 : 0) } ?? 0
    }
}
