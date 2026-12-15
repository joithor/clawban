import Foundation

/// A board's mate thread is titled `[⚓ mate]: <name>`, so it stands out in T3 Code.
enum MateTitle {
    static let marker = "[⚓ mate]"

    static func isMarked(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(marker)
    }

    /// The title Clawban gives a mate it starts: the mark, then the board's name.
    static func title(board: Board) -> String { "\(marker): \(board.name)" }

    /// `title` without older styles from when the mate was called the master: a leading `[👑 master]` mark, a
    /// leading 👑, and a leading "Clawban master:" / "master:".
    static func legacyStripped(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("[👑 master]") { t = String(t.dropFirst("[👑 master]".count)) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix(":") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        while t.hasPrefix("👑") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let r = t.range(of: #"^(clawban\s+)?master\s*[:\-–—]\s*"#, options: [.regularExpression, .caseInsensitive]) {
            t = String(t[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return t
    }

    /// A mate thread's title with the mark: `current` kept (minus any card mark such as `[🦞 …]`) when it has a
    /// real name, else the board's name. Nil when it's already marked.
    static func reconciled(current: String?, board: Board) -> String? {
        let raw = current ?? ""
        if isMarked(raw) { return nil }
        let name = legacyStripped(ThreadTitle.stripped(raw))
        return name.isEmpty ? title(board: board) : "\(marker): \(name)"
    }
}

/// T3 thread titles Clawban starts are marked `[🦞 <board name>] …` so they stand out in T3 Code.
/// Card titles never carry the mark: compare and copy thread titles through `stripped`.
enum ThreadTitle {
    static let marker = "🦞"

    /// The board name as it goes in the mark: brackets become parentheses and whitespace runs one space, so
    /// `stripped` can always find the end of the mark whatever the board is called.
    static func safeBoardName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return cleaned.isEmpty ? "Clawban" : cleaned
    }

    static func prefix(board: String) -> String { "[\(marker) \(safeBoardName(board))] " }

    /// `title` with the board's mark, replacing any mark it already has.
    static func prefixed(_ title: String, board: String) -> String {
        prefix(board: board) + stripped(title)
    }

    /// `title` without any leading `[🦞 …]` marks or Markdown heading `#`s (prompts start with `# <title>`, and
    /// T3 names a CLI thread from the prompt's first line), trimmed.
    static func stripped(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = "[\(marker)"
        while t.hasPrefix(head), let close = t.firstIndex(of: "]") {
            t = String(t[t.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let hashes = t.prefix { $0 == "#" }
        if !hashes.isEmpty, t.dropFirst(hashes.count).first?.isWhitespace == true {
            t = String(t.dropFirst(hashes.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return t
    }

    static func isPrefixed(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[\(marker)")
    }
}
