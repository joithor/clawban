import AppKit

/// Card mentions in the composer: the draft stays plain markdown (`[PLA-1 Title](clawban://card/<id>)`, what the
/// master receives), but the text view shows each link as one rounded pill, a single attachment character.
enum ComposerPills {
    /// Matches the link `CardMentions.reference(for:)` writes.
    static let linkPattern = try! NSRegularExpression(
        pattern: #"\[([^\[\]\n]*)\]\(clawban://card/([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\)"#)

    /// An attachment that remembers the markdown it stands for.
    final class Attachment: NSTextAttachment {
        var markdown = ""
    }

    static func baseAttributes(font: NSFont, color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color]
    }

    /// `markdown` with every card link turned into a pill attachment.
    static func attributed(from markdown: String, font: NSFont, color: NSColor,
                           accent: NSColor = NSColor(red: 0.42, green: 0.45, blue: 0.95, alpha: 1)) -> NSAttributedString {
        let base = baseAttributes(font: font, color: color)
        let ns = markdown as NSString
        let out = NSMutableAttributedString()
        var last = 0
        for m in linkPattern.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > last {
                out.append(NSAttributedString(string: ns.substring(with: NSRange(location: last, length: m.range.location - last)), attributes: base))
            }
            let att = Attachment()
            att.markdown = ns.substring(with: m.range)
            let image = pillImage(label: ns.substring(with: m.range(at: 1)), font: font, textColor: color, accent: accent)
            att.image = image
            att.bounds = CGRect(x: 0, y: -4, width: image.size.width, height: image.size.height)
            let piece = NSMutableAttributedString(attachment: att)
            piece.addAttributes(base, range: NSRange(location: 0, length: piece.length))
            out.append(piece)
            last = m.range.location + m.range.length
        }
        if last < ns.length {
            out.append(NSAttributedString(string: ns.substring(from: last), attributes: base))
        }
        return out
    }

    /// The plain markdown for `text`: each pill written back as its link.
    static func markdown(from text: NSAttributedString) -> String {
        var out = ""
        let full = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.attachment, in: full) { value, range, _ in
            if let att = value as? Attachment {
                out += att.markdown
            } else {
                out += (text.string as NSString).substring(with: range)
            }
        }
        return out
    }

    /// Markdown offset for a text-view offset (a pill counts as its whole link).
    static func plainOffset(in text: NSAttributedString, at offset: Int) -> Int {
        var result = offset
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: min(offset, text.length))) { value, _, _ in
            if let att = value as? Attachment { result += (att.markdown as NSString).length - 1 }
        }
        return result
    }

    /// Text-view offset for a markdown offset; one inside a link snaps to after the pill.
    static func viewOffset(in text: NSAttributedString, plain: Int) -> Int {
        var consumed = 0, i = 0
        while i < text.length, consumed < plain {
            if let att = text.attribute(.attachment, at: i, effectiveRange: nil) as? Attachment {
                consumed += (att.markdown as NSString).length
            } else {
                consumed += 1
            }
            i += 1
        }
        return i
    }

    // MARK: drawing

    static func pillImage(label: String, font: NSFont,
                          textColor: NSColor = NSColor(white: 1, alpha: 0.92),
                          accent: NSColor = NSColor(red: 0.42, green: 0.45, blue: 0.95, alpha: 1)) -> NSImage {
        var ident = "", rest = label
        if let space = label.firstIndex(of: " "), label[..<space].contains("-"),
           label[..<space].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
            ident = String(label[..<space]); rest = String(label[label.index(after: space)...])
        }
        let size = font.pointSize - 1
        let bold = NSFont.systemFont(ofSize: size, weight: .semibold)
        let regular = NSFont.systemFont(ofSize: size, weight: .regular)
        let color = textColor
        let text = NSMutableAttributedString()
        let limit = 40
        var shownRest = rest
        let total = ident.count + (ident.isEmpty ? 0 : 1) + rest.count
        if total > limit { shownRest = String(rest.prefix(max(limit - ident.count - 2, 6))) + "…" }
        if !ident.isEmpty {
            text.append(NSAttributedString(string: ident, attributes: [.font: bold, .foregroundColor: color]))
            if !shownRest.isEmpty { text.append(NSAttributedString(string: " ", attributes: [.font: regular])) }
        }
        text.append(NSAttributedString(string: shownRest, attributes: [.font: regular, .foregroundColor: color.withAlphaComponent(0.78)]))
        let padX: CGFloat = 7
        let textSize = text.size()
        let imageSize = NSSize(width: ceil(textSize.width) + padX * 2, height: ceil(font.pointSize) + 5)
        return NSImage(size: imageSize, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            accent.withAlphaComponent(0.24).setFill()
            path.fill()
            accent.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 0.75
            path.stroke()
            text.draw(at: NSPoint(x: padX, y: (rect.height - textSize.height) / 2))
            return true
        }
    }
}
