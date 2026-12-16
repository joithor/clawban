import AppKit

/// Markdown niceties for the chat composer. The draft stays plain markdown: this only colours and sets fonts on the
/// text already there (bullets, numbers, `inline code`, fenced code blocks) and decides what Shift+Return inserts.
enum ComposerMarkdown {
    /// A text change `smartNewline` wants made: replace `range` with `replacement`, then put the cursor at `cursor`.
    struct Edit: Equatable {
        var range: NSRange
        var replacement: String
        var cursor: Int
    }

    private static let fenceLine = try! NSRegularExpression(pattern: #"^[ \t]*```[\w+#.-]*[ \t]*$"#)
    private static let bulletLine = try! NSRegularExpression(pattern: #"^([ \t]*)([-*•]|\d{1,3}[.)])([ \t]+)"#)
    private static let inlineCode = try! NSRegularExpression(pattern: #"`[^`\n]+`"#)

    private static func isFence(_ line: String) -> Bool {
        fenceLine.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    /// Every line's range (without its newline) in `text`.
    private static func lines(_ text: String) -> [NSRange] {
        let ns = text as NSString
        var out: [NSRange] = []
        var start = 0
        while start <= ns.length {
            let r = ns.range(of: "\n", range: NSRange(location: start, length: ns.length - start))
            if r.location == NSNotFound { out.append(NSRange(location: start, length: ns.length - start)); break }
            out.append(NSRange(location: start, length: r.location - start))
            start = r.location + 1
        }
        return out
    }

    /// Whether `offset` sits inside a fenced code block (after an opening fence that isn't closed yet).
    static func isInsideFence(_ text: String, at offset: Int) -> Bool {
        let ns = text as NSString
        var inside = false
        for r in lines(text) where r.location + r.length < offset {
            if isFence(ns.substring(with: r)) { inside.toggle() }
        }
        return inside
    }

    /// What Shift+Return should do at `cursor` (a UTF-16 offset), or nil for a plain new line.
    /// - After a line that is only an opening ``` (optionally with a language): open the block with its closing
    ///   fence and put the cursor between them.
    /// - On a bullet or numbered line: continue the list; on an empty one, end it.
    static func smartNewline(in text: String, cursor: Int) -> Edit? {
        let ns = text as NSString
        guard cursor >= 0, cursor <= ns.length else { return nil }
        let lineStart = ns.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: cursor)).location
        let start = lineStart == NSNotFound ? 0 : lineStart + 1
        let nextBreak = ns.range(of: "\n", range: NSRange(location: cursor, length: ns.length - cursor)).location
        let end = nextBreak == NSNotFound ? ns.length : nextBreak
        let before = ns.substring(with: NSRange(location: start, length: cursor - start))
        let after = ns.substring(with: NSRange(location: cursor, length: end - cursor))
        let inside = isInsideFence(text, at: start)

        if !inside, isFence(before), after.trimmingCharacters(in: .whitespaces).isEmpty {
            return Edit(range: NSRange(location: cursor, length: end - cursor), replacement: "\n\n```", cursor: cursor + 1)
        }
        if inside { return nil }
        let lineRange = NSRange(location: 0, length: (before as NSString).length)
        guard let m = bulletLine.firstMatch(in: before, range: lineRange) else { return nil }
        let indent = (before as NSString).substring(with: m.range(at: 1))
        let marker = (before as NSString).substring(with: m.range(at: 2))
        let rest = (before as NSString).substring(from: m.range.location + m.range.length)
        if rest.trimmingCharacters(in: .whitespaces).isEmpty && after.trimmingCharacters(in: .whitespaces).isEmpty {
            // An empty item: drop the marker and end the list.
            return Edit(range: NSRange(location: start, length: end - start), replacement: "", cursor: start)
        }
        var next = marker
        if let digits = Int(marker.filter(\.isNumber)) { next = "\(digits + 1)" + (marker.last.map(String.init) ?? ".") }
        let insert = "\n\(indent)\(next) "
        return Edit(range: NSRange(location: cursor, length: 0), replacement: insert, cursor: cursor + (insert as NSString).length)
    }

    /// Marks the characters of a fenced code block (fences included). `ComposerNSTextView` draws one dark rounded
    /// box behind each run of it, like T3 and Claude, instead of a highlight behind every line.
    static let codeBlockKey = NSAttributedString.Key("clawban.codeBlock")
    /// Room between a code block's box and its text.
    static let codeBlockInset: CGFloat = 10

    /// Each fenced block's character range, fences included; an unclosed block runs to the end.
    static func codeBlockRanges(in storage: NSAttributedString) -> [NSRange] {
        var out: [NSRange] = []
        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(codeBlockKey, in: full) { value, range, _ in
            if value != nil { out.append(range) }
        }
        return out
    }

    /// Re-apply fonts and colours across the whole draft. Pills (attachments) keep their attachment attribute.
    static func style(_ storage: NSTextStorage, font: NSFont, color: NSColor, accent: NSColor) {
        let full = NSRange(location: 0, length: storage.length)
        guard full.length > 0 else { return }
        let ns = storage.string as NSString
        let mono = NSFont.monospacedSystemFont(ofSize: max(font.pointSize - 0.5, 9), weight: .regular)
        let codeBG = color.withAlphaComponent(0.10)
        storage.beginEditing()
        // addAttributes, not setAttributes: a pill is an attachment attribute that must survive.
        storage.removeAttribute(.backgroundColor, range: full)
        storage.removeAttribute(codeBlockKey, range: full)
        storage.removeAttribute(.paragraphStyle, range: full)
        storage.addAttributes(ComposerPills.baseAttributes(font: font, color: color), range: full)
        // Block lines are inset on both sides so the text sits inside the box; the fences get a little air above
        // and below so the box doesn't touch the text around it.
        func blockStyle(before: CGFloat = 0, after: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.firstLineHeadIndent = codeBlockInset
            p.headIndent = codeBlockInset
            p.tailIndent = -codeBlockInset
            p.paragraphSpacingBefore = before
            p.paragraphSpacing = after
            return p
        }
        var inFence = false
        for r in lines(storage.string) {
            let line = ns.substring(with: r)
            // The block's attribute covers the newline too, so its lines join into one box.
            let withBreak = NSRange(location: r.location, length: min(r.length + 1, ns.length - r.location))
            if isFence(line) {
                let opening = !inFence
                storage.addAttributes([.font: mono, .foregroundColor: color.withAlphaComponent(0.35), codeBlockKey: true,
                                       .paragraphStyle: blockStyle(before: opening ? 10 : 0, after: opening ? 0 : 10)],
                                      range: opening ? withBreak : r)
                inFence.toggle()
                continue
            }
            if inFence {
                storage.addAttributes([.font: mono, codeBlockKey: true, .paragraphStyle: blockStyle()], range: withBreak)
                continue
            }
            if let m = bulletLine.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                let marker = m.range(at: 2)
                storage.addAttributes([.foregroundColor: accent, .font: NSFont.systemFont(ofSize: font.pointSize, weight: .bold)],
                                      range: NSRange(location: r.location + marker.location, length: marker.length))
            }
            for c in inlineCode.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                storage.addAttributes([.font: mono, .backgroundColor: codeBG],
                                      range: NSRange(location: r.location + c.range.location, length: c.range.length))
            }
        }
        storage.endEditing()
    }
}
