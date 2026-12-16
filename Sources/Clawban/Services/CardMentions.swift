import Foundation

/// `@` completion in the mate chat: find the `@word` being typed, rank the cards it could mean, and write the
/// reference the mate reads (a markdown link to the card, so it resolves exactly and the user can click it).
enum CardMentions {
    struct Token: Equatable {
        var range: NSRange
        var query: String
    }

    /// A match for the picker: the card, and what matched when it wasn't the title.
    struct Match: Identifiable, Equatable {
        var card: Card
        var detail: String?
        /// The column the card sits in, and that column's place on its board (0 = first).
        var column: BoardColumn?
        var rank: Int = 0
        var id: UUID { card.id }
    }

    /// The `@query` ending at `cursor`: the `@` starts the text or follows whitespace, and the query has no
    /// line break. Spaces are allowed (titles have them); the picker simply closes when nothing matches.
    static func token(in text: String, cursor: Int) -> Token? {
        let ns = text as NSString
        guard cursor >= 1, cursor <= ns.length else { return nil }
        let at = UInt16(UInt8(ascii: "@"))
        var i = cursor - 1
        while i >= 0 {
            let c = ns.character(at: i)
            if c == at { break }
            if c == 10 || c == 13 || cursor - i > 60 { return nil }
            i -= 1
        }
        guard i >= 0 else { return nil }
        if i > 0, let prev = Unicode.Scalar(ns.character(at: i - 1)), !CharacterSet.whitespacesAndNewlines.contains(prev) {
            return nil
        }
        return Token(range: NSRange(location: i, length: cursor - i),
                     query: ns.substring(with: NSRange(location: i + 1, length: cursor - i - 1)))
    }

    /// Cards matching `query` by Linear identifier, title words, PR number, URL or title, or branch. Cards on
    /// `boardID` come first; an empty query lists that board's cards.
    static func search(_ cards: [Card], query: String, boardID: UUID?, details: (String) -> PRDetails?,
                       column: (Card) -> (index: Int, column: BoardColumn)? = { _ in nil },
                       limit: Int = 8) -> [Match] {
        func make(_ card: Card, _ detail: String? = nil) -> Match {
            let c = column(card)
            return Match(card: card, detail: detail, column: c?.column, rank: c?.index ?? 0)
        }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let words = q.split(separator: " ").map(String.init)
        var scored: [(match: Match, score: Int)] = []
        for card in cards where !card.pendingArchive {
            let home = card.boardID == boardID ? 0 : 1000
            if q.isEmpty {
                if home == 0 { scored.append((make(card), home)) }
                continue
            }
            let title = card.title.lowercased()
            let ident = card.linearIssue?.identifier.lowercased()
            var best: (score: Int, detail: String?)?
            func consider(_ score: Int, _ detail: String?) { if best == nil || score < best!.score { best = (score, detail) } }
            if let ident {
                if ident == q { consider(0, nil) } else if ident.hasPrefix(q) { consider(1, nil) } else if ident.contains(q) { consider(3, nil) }
            }
            if title.hasPrefix(q) { consider(2, nil) }
            else if words.allSatisfy({ title.contains($0) }) { consider(4, nil) }
            let digits = q.hasPrefix("#") ? String(q.dropFirst()) : q
            for pr in card.agent?.pullRequests ?? [] {
                let d = details(pr.url)
                let label = "PR #\(pr.number)" + (d.map { " " + $0.title } ?? "")
                if !digits.isEmpty, digits.allSatisfy(\.isNumber), String(pr.number) == digits { consider(1, label) }
                else if pr.url.lowercased().contains(q) { consider(2, label) }
                else if let d, words.allSatisfy({ d.title.lowercased().contains($0) }) { consider(5, label) }
                else if let b = d?.headRefName?.lowercased(), b.contains(q) { consider(6, label) }
            }
            if let b = card.agent?.branch?.lowercased(), b.contains(q) { consider(6, "branch \(card.agent?.branch ?? "")") }
            if let best { scored.append((make(card, best.detail), best.score + home)) }
        }
        // Best match first; among equally good matches (and for an empty query) the card further left on its
        // board comes first, so Triage and To Do rise and Done sinks.
        return scored.sorted {
            if $0.score != $1.score { return $0.score < $1.score }
            if $0.match.rank != $1.match.rank { return $0.match.rank < $1.match.rank }
            return $0.match.card.sortOrder < $1.match.card.sortOrder
        }.prefix(limit).map(\.match)
    }

    /// What goes in the message, e.g. `[PLA-12 Fix export](clawban://card/<id>)`.
    static func reference(for card: Card) -> String {
        let label = (card.linearIssue.map { $0.identifier + " " } ?? "") + MateNotifications.oneLine(card.title, limit: 60)
        let safe = label.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "[\(safe)](\(DeepLink.card(card.id).string))"
    }

    /// `text` with the card's reference put at `cursor` (⌘-click on a card), spaced from the words around it, and the
    /// cursor after it. A cursor past the end (or none) appends.
    static func insert(_ card: Card, into text: String, at cursor: Int?) -> (text: String, cursor: Int) {
        let ns = text as NSString
        let at = min(max(cursor ?? ns.length, 0), ns.length)
        func isSpace(_ i: Int) -> Bool {
            guard let u = UnicodeScalar(ns.character(at: i)) else { return false }
            return CharacterSet.whitespacesAndNewlines.contains(u)
        }
        let before = at > 0 && !isSpace(at - 1) ? " " : ""
        let after = at < ns.length && isSpace(at) ? "" : " "
        let insertion = before + reference(for: card) + after
        let result = ns.replacingCharacters(in: NSRange(location: at, length: 0), with: insertion)
        return (result, at + (insertion as NSString).length)
    }

    /// `text` with the `@query` at `range` replaced by the reference and a space, and the cursor after it.
    static func insert(_ card: Card, into text: String, replacing range: NSRange) -> (text: String, cursor: Int) {
        let ns = text as NSString
        let insertion = reference(for: card) + " "
        var end = range.location + range.length
        if end < ns.length, ns.character(at: end) == UInt16(UInt8(ascii: " ")) { end += 1 }
        let result = ns.replacingCharacters(in: NSRange(location: range.location, length: end - range.location), with: insertion)
        return (result, range.location + (insertion as NSString).length)
    }
}
