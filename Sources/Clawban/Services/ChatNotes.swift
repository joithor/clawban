import Foundation

/// Messages Clawban puts into a mate's or minion's chat that aren't the user talking: the other thread's
/// `[Minion]` / `[Mate]` notes, `[Clawban]` events and updates, `[Inbox]` items the user brought to discuss, and the
/// starting instructions. The chat shows them
/// as one slim collapsed row instead of a user bubble, so the conversation with the user stays readable.
enum ChatNote {
    enum Kind: Equatable {
        case minion, mate, clawban, inbox, instructions

        var label: String {
            switch self {
            case .minion: return "Minion"
            case .mate: return "Mate"
            case .clawban: return "Clawban"
            case .inbox: return "Inbox"
            case .instructions: return "Starting instructions"
            }
        }

        var symbol: String {
            switch self {
            case .minion: return "cpu"
            case .mate: return "sailboat"
            case .clawban: return "bolt.horizontal.circle"
            case .inbox: return "tray"
            case .instructions: return "doc.text"
            }
        }
    }

    struct Note: Equatable {
        var kind: Kind
        /// The message without its prefix and Clawban's trailing hint for the receiving thread.
        var body: String
        /// One line for the collapsed row.
        var summary: String
    }

    /// Hints `clawban_tell_mate` / `clawban_tell_minion` append for the receiving thread; not shown.
    static let hints = [
        " (From the board's minion. Tell the user only what is theirs to know, decide or do; answer it with clawban_tell_minion.)",
        " (Do it; report back with clawban_tell_mate only what the user needs to know.)",
        " (Do it; put only what the user needs in their inbox with clawban_tell_mate.)",
    ]

    /// The note for a message, or nil for a message the user typed (in T3, or in Clawban's composer: those reach T3
    /// through Clawban, so `fromAgent` alone doesn't tell them apart).
    static func classify(_ text: String, fromAgent: Bool) -> Note? {
        guard fromAgent else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes: [(String, Kind)] = [("[Minion]", .minion), ("[Mate]", .mate), ("[Master]", .mate), ("[Clawban]", .clawban), ("[Inbox]", .inbox)]
        for (prefix, kind) in prefixes where trimmed.hasPrefix(prefix) {
            var body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            for hint in hints where body.hasSuffix(hint) { body = String(body.dropLast(hint.count)) }
            if kind == .inbox, let r = body.range(of: InboxActions.discussHintMarker) { body = String(body[..<r.lowerBound]) }
            return Note(kind: kind, body: body, summary: summary(body))
        }
        if trimmed.hasPrefix("You are the **mate**") || trimmed.hasPrefix("You are the **master**") || trimmed.hasPrefix("You are the **minion**") {
            return Note(kind: .instructions, body: trimmed, summary: summary(trimmed))
        }
        return nil
    }

    static func summary(_ body: String) -> String {
        MateNotifications.oneLine(body.replacingOccurrences(of: "**", with: ""), limit: 160)
    }
}
