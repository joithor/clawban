import Foundation
import SwiftUI

/// What a chat message can link to: the board's cards by Linear identifier and by the PRs their agents opened.
struct ChatLinkIndex: Equatable {
    /// Uppercased Linear identifier -> card.
    private(set) var linear: [String: UUID] = [:]
    /// PR number -> cards with a PR of that number.
    private(set) var byNumber: [Int: Set<UUID>] = [:]
    /// "repo#N" and "owner/repo#N" (lowercased) -> cards.
    private(set) var byRepoNumber: [String: Set<UUID>] = [:]

    /// "<card id>#<number>" -> the PR's URL, so a PR mention opens the PR (in the user's PR opener), not the card.
    private(set) var prURL: [String: String] = [:]

    var isEmpty: Bool { linear.isEmpty && byNumber.isEmpty }

    init() {}

    init(cards: [Card]) {
        for card in cards {
            if let id = card.linearIssue?.identifier, !id.isEmpty {
                linear[id.uppercased()] = card.id
            }
            for pr in card.agent?.pullRequests ?? [] {
                byNumber[pr.number, default: []].insert(card.id)
                if !pr.url.isEmpty { prURL["\(card.id.uuidString)#\(pr.number)"] = pr.url }
                guard let repo = Self.repository(of: pr) else { continue }
                let lower = repo.lowercased()
                byRepoNumber["\(lower)#\(pr.number)", default: []].insert(card.id)
                if let name = lower.split(separator: "/").last {
                    byRepoNumber["\(name)#\(pr.number)", default: []].insert(card.id)
                }
            }
        }
    }

    /// "owner/repo" from the PR's own field, else its GitHub URL.
    static func repository(of pr: PullRequestRef) -> String? {
        if let r = pr.repository, !r.isEmpty { return r }
        return PRLabelLogic.repository(pr.url)
    }

    func card(linear identifier: String) -> UUID? { linear[identifier.uppercased()] }

    /// The card with a PR numbered `n`, only when exactly one card has one.
    func uniqueCard(number n: Int) -> UUID? {
        guard let set = byNumber[n], set.count == 1 else { return nil }
        return set.first
    }

    func uniqueCard(repo: String, number n: Int) -> UUID? {
        guard let set = byRepoNumber["\(repo.lowercased())#\(n)"], set.count == 1 else { return nil }
        return set.first
    }
}

extension EnvironmentValues {
    /// Set on the master chat transcript so message text can link card and PR mentions.
    @Entry var chatLinkIndex: ChatLinkIndex? = nil
}

/// Sets `chatLinkIndex` from the board's cards. A modifier of its own so only it (not the chat) re-evaluates
/// when a card changes.
struct ChatLinkScope: ViewModifier {
    var boardID: UUID
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        let index = ChatLinkIndex(cards: store.cards(in: boardID))
        content.environment(\.chatLinkIndex, index.isEmpty ? nil : index)
    }
}

/// Turns bare card and PR mentions in a chat message into markdown links: card mentions to `clawban://card/<id>`, PR mentions to the PR's URL.
enum ChatAutoLink {
    // One alternation, tried left to right at each position. Spans that must stay untouched come first so
    // they swallow anything inside them: code spans, markdown links, autolinks, bare URLs.
    // Capture groups: 1 a bare clawban:// link, 2-3 `repo#N` / `owner/repo#N` (repo, number), 4 Linear identifier, 5 `#N` number.
    private static let tokenPattern = [
        #"(?:`+)[^`]*(?:`+)"#,                                  // inline code
        #"\[[^\]\n]*\]\([^)\n]*\)"#,                            // [text](url)
        #"<[A-Za-z][A-Za-z0-9+.-]*:[^>\s]*>"#,                  // <https://…>
        #"(?:https?|ftp)://[^\s<>)\]]+"#,                       // bare URL
        #"(clawban://[^\s<>)\]]+)"#,                            // bare clawban:// link (group 1)
        #"(?<![\w/.&-])((?:[\w.-]+/)?[\w.-]+)#(\d+)(?!\w)"#,    // repo#N (groups 1, 2)
        #"(?<![\w/.#-])([A-Za-z][A-Za-z0-9]{1,9}-\d+)(?!\w|-\w)"#, // PLA-1868 (group 3)
        #"(?<![\w/&#.-])#(\d{3,})(?!\w)"#,                      // #N (group 4)
    ].joined(separator: "|")

    private static let tokens = try! NSRegularExpression(pattern: tokenPattern)

    /// `markdown` with mentions of the index's cards and PRs made into links. Everything else is byte-identical.
    static func link(_ markdown: String, index: ChatLinkIndex) -> String {
        guard markdown.contains("clawban://") || (!index.isEmpty && markdown.utf8.contains(where: { $0 == 0x23 || $0 == 0x2D }))
        else { return markdown }

        var out = ""
        out.reserveCapacity(markdown.utf8.count + 64)
        var run = ""            // consecutive non-fence lines, linked together
        var fence: Character?   // the fence character while inside a fenced block
        var changed = false

        func flush() {
            guard !run.isEmpty else { return }
            let linked = linkRun(run, index: index)
            if linked != run { changed = true }
            out += linked
            run = ""
        }

        var start = markdown.startIndex
        while start < markdown.endIndex {
            let end = markdown[start...].firstIndex(of: "\n").map { markdown.index(after: $0) } ?? markdown.endIndex
            let line = markdown[start..<end]
            if let f = fence {
                out += line
                if isFence(line, char: f, closing: true) { fence = nil }
            } else if let f = fenceOpener(line) {
                flush()
                out += line
                fence = f
            } else {
                run += line
            }
            start = end
        }
        flush()
        return changed ? out : markdown
    }

    private static func fenceOpener(_ line: Substring) -> Character? {
        for c in ["`", "~"] as [Character] where isFence(line, char: c, closing: false) { return c }
        return nil
    }

    /// A line of 3+ `char`s after up to 3 spaces; an opening fence may carry an info string, a closing one may not.
    private static func isFence(_ line: Substring, char: Character, closing: Bool) -> Bool {
        var i = line.startIndex
        var spaces = 0
        while i < line.endIndex, line[i] == " ", spaces < 4 { i = line.index(after: i); spaces += 1 }
        guard spaces < 4 else { return false }
        var n = 0
        while i < line.endIndex, line[i] == char { i = line.index(after: i); n += 1 }
        guard n >= 3 else { return false }
        let rest = line[i...].trimmingCharacters(in: .whitespacesAndNewlines)
        if closing { return rest.isEmpty }
        return char == "~" || !rest.contains("`")
    }

    private static func linkRun(_ text: String, index: ChatLinkIndex) -> String {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var result = ""
        var last = 0
        tokens.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
            guard let m else { return }
            let id: UUID?
            var prNumber: Int?
            let r = m.range
            if m.range(at: 1).location != NSNotFound {            // a bare clawban:// link
                var raw = ns.substring(with: m.range(at: 1))
                while let c = raw.last, ".,;:!?".contains(c) { raw.removeLast() }   // sentence punctuation isn't the link's
                guard let url = URL(string: raw), let link = DeepLink(url: url) else { return }
                result += ns.substring(with: NSRange(location: last, length: r.location - last))
                result += "[\(link.label)](\(link.string))"
                last = r.location + (raw as NSString).length
                return
            } else if m.range(at: 2).location != NSNotFound {     // repo#N
                guard let n = Int(ns.substring(with: m.range(at: 3))) else { return }
                id = index.uniqueCard(repo: ns.substring(with: m.range(at: 2)), number: n)
                prNumber = n
            } else if m.range(at: 4).location != NSNotFound {     // Linear
                id = index.card(linear: ns.substring(with: m.range(at: 4)))
            } else if m.range(at: 5).location != NSNotFound {     // #N
                prNumber = Int(ns.substring(with: m.range(at: 5)))
                id = prNumber.flatMap { index.uniqueCard(number: $0) }
            } else {
                return                                           // a protected span: leave as is
            }
            guard let id else { return }
            result += ns.substring(with: NSRange(location: last, length: r.location - last))
            // A PR mention links to the PR itself (ChatLinks opens it per the PR opener setting); the rest to the card.
            let target = prNumber.flatMap { index.prURL["\(id.uuidString)#\($0)"] } ?? DeepLink.card(id).string
            result += "[\(ns.substring(with: r))](\(target))"
            last = r.location + r.length
        }
        guard last > 0 else { return text }
        result += ns.substring(from: last)
        return result
    }
}
