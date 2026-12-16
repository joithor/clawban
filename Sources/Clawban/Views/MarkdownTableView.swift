import SwiftUI

/// Inline markdown (bold, code, links) with the text's own line breaks kept.
enum InlineMarkdown {
    static func render(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }

    /// `render`, with `code` spans set in a monospaced font a little smaller than `size` on a faint backing.
    @MainActor
    static func styled(_ s: String, size: CGFloat) -> AttributedString {
        var out = render(s)
        guard s.contains("`") else { return out }
        for run in out.runs where run.inlinePresentationIntent?.contains(.code) == true {
            out[run.range].swiftUI.font = .system(size: size * 0.9, design: .monospaced)
            out[run.range].swiftUI.backgroundColor = Theme.ink.opacity(0.08)
            out[run.range].swiftUI.foregroundColor = Theme.codeForeground
        }
        return out
    }
}

/// Message text drawn like a chat transcript: headings, lists, code blocks, quotes, rules and GFM tables,
/// with inline markdown inside each.
struct MarkdownMessageText: View {
    var text: String
    @Environment(\.chatLinkIndex) private var linkIndex

    static let bodySize: CGFloat = 13.5
    static let lineSpacing: CGFloat = 3

    var body: some View {
        let linked = linkIndex.map { ChatAutoLink.link(text, index: $0) } ?? text
        let blocks = MarkdownBlocks.parse(linked)
        if blocks.count == 1, case .text(let s) = blocks[0] {
            RichMarkdownView(blocks: RichMarkdown.parse(s))
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .text(let s): RichMarkdownView(blocks: RichMarkdown.parse(s))
                    case .table(let t): MarkdownTableView(table: t)
                    }
                }
            }
        }
    }
}

/// The blocks of one run of markdown text. A lone paragraph is a single `Text`.
struct RichMarkdownView: View {
    @Environment(\.uiTextScale) private var textScale
    var blocks: [RichBlock]

    private var size: CGFloat { MarkdownMessageText.bodySize }

    var body: some View {
        if blocks.count == 1, case .paragraph(let s) = blocks[0] {
            paragraph(s)
        } else if blocks.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                    view(block, first: i == 0)
                }
            }
        }
    }

    @ViewBuilder
    private func view(_ block: RichBlock, first: Bool) -> some View {
        switch block {
        case .paragraph(let s):
            paragraph(s)
        case .heading(let level, let s):
            Text(InlineMarkdown.styled(s, size: headingSize(level) * textScale))
                .uiFont(size: headingSize(level), weight: .semibold)
                .foregroundStyle(level >= 4 ? Theme.text.opacity(0.85) : Theme.text)
                .lineSpacing(2)
                .textSelection(.enabled)
                .padding(.top, first ? 0 : (level <= 2 ? 6 : 3))
        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in listRow(item) }
            }
        case .code(let language, let code):
            CodeBlockView(language: language, code: code)
        case .quote(let s):
            Text(InlineMarkdown.styled(s, size: size * textScale))
                .uiFont(size: size)
                .foregroundStyle(Theme.textDim)
                .lineSpacing(MarkdownMessageText.lineSpacing)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.25).fill(Theme.accent.opacity(0.55)).frame(width: 2.5)
                }
        case .rule:
            Rectangle().fill(Theme.hairlineStrong).frame(height: 1).padding(.vertical, 3)
        }
    }

    private func paragraph(_ s: String) -> some View {
        Text(InlineMarkdown.styled(s, size: size * textScale))
            .uiFont(size: size)
            .foregroundStyle(Theme.text)
            .lineSpacing(MarkdownMessageText.lineSpacing)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 17
        case 2: 15.5
        case 3: 14.5
        default: size
        }
    }

    private func listRow(_ item: RichListItem) -> some View {
        let marker: String
        switch item.marker {
        case .bullet: marker = ["•", "◦", "▪"][item.level % 3]
        case .number(let n): marker = "\(n)."
        }
        let numbered: Bool = { if case .number = item.marker { return true }; return false }()
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .uiFont(size: size, weight: numbered ? .medium : .bold) { $0.monospacedDigit() }
                .foregroundStyle(Theme.textDim)
                .frame(width: numbered ? 20 : 12, alignment: numbered ? .trailing : .center)
            Text(InlineMarkdown.styled(item.text, size: size * textScale))
                .uiFont(size: size)
                .foregroundStyle(Theme.text)
                .lineSpacing(MarkdownMessageText.lineSpacing)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(item.level) * 16)
    }
}

/// A fenced code block: monospaced, on a darker backing, scrolling sideways instead of wrapping.
struct CodeBlockView: View {
    var language: String?
    var code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language {
                Text(language)
                    .uiFont(size: 10.5, weight: .medium, design: .monospaced)
                    .foregroundStyle(Theme.textFaint)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code.isEmpty ? " " : code)
                    .uiFont(size: 12, design: .monospaced)
                    .foregroundStyle(Theme.text.opacity(0.9))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.top, language == nil ? 8 : 4)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
        .overlay(alignment: .topTrailing) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .uiFont(size: 10, weight: .medium)
                    .foregroundStyle(copied ? Theme.green : Theme.textDim)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .padding(5)
            .help("Copy this code")
        }
    }
}

/// A table that wraps its cells to fit the width it's offered, and scrolls sideways only when even
/// narrow columns don't fit.
struct MarkdownTableView: View {
    @Environment(\.uiTextScale) private var textScale
    var table: MarkdownTable

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid(cap: nil)
            ScrollView(.horizontal) { grid(cap: 240) }
        }
    }

    private func grid(cap: CGFloat?) -> some View {
        let rows = [table.header] + table.rows
        let n = table.header.count
        return TableGridLayout(columns: n, cap: cap) {
            ForEach(rows.indices, id: \.self) { r in
                ForEach(0..<n, id: \.self) { c in
                    cell(rows[r][c], row: r, column: c)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
    }

    private func cell(_ s: String, row: Int, column: Int) -> some View {
        let align = table.alignments[column]
        return Text(InlineMarkdown.styled(s, size: 12.5 * textScale))
            .uiFont(size: 12.5, weight: row == 0 ? .semibold : .regular)
            .foregroundStyle(Theme.text)
            .multilineTextAlignment(align == .center ? .center : align == .trailing ? .trailing : .leading)
            .textSelection(.enabled)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: align == .center ? .top : align == .trailing ? .topTrailing : .topLeading)
            .background(row == 0 ? Theme.ink.opacity(0.04) : .clear)
            .overlay(alignment: .top) {
                if row > 0 { Rectangle().fill(row == 1 ? Theme.hairlineStrong : Theme.hairline).frame(height: 0.75) }
            }
            .overlay(alignment: .leading) {
                if column > 0 { Rectangle().fill(Theme.hairline).frame(width: 0.75) }
            }
    }
}

/// Lays cells out row-major in `columns` columns, every cell in a row as tall as the row's tallest.
/// Without `cap` columns share the offered width (see `MarkdownTable.columnWidths`); its ideal width is the
/// narrowest it can go, so `ViewThatFits` picks scrolling only when that doesn't fit. With `cap` (inside a
/// scroll view) each column takes its natural width up to `cap` and wraps past it.
struct TableGridLayout: Layout {
    var columns: Int
    var cap: CGFloat?
    static let floor: CGFloat = 64

    struct Cache { var ideal: [CGFloat] }

    func makeCache(subviews: Subviews) -> Cache { Cache(ideal: idealWidths(subviews)) }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache.ideal = idealWidths(subviews) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let w = widths(proposal.width, cache)
        return CGSize(width: w.reduce(0, +), height: rowHeights(w, subviews).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let w = widths(proposal.width == nil ? nil : bounds.width, cache)
        let h = rowHeights(w, subviews)
        var y = bounds.minY
        for r in h.indices {
            var x = bounds.minX
            for c in 0..<columns {
                let i = r * columns + c
                guard i < subviews.count else { break }
                subviews[i].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: w[c], height: h[r]))
                x += w[c]
            }
            y += h[r]
        }
    }

    private func idealWidths(_ subviews: Subviews) -> [CGFloat] {
        var w = Array(repeating: CGFloat(0), count: max(columns, 1))
        for (i, s) in subviews.enumerated() {
            w[i % w.count] = max(w[i % w.count], ceil(s.sizeThatFits(.unspecified).width))
        }
        return w
    }

    private func widths(_ available: CGFloat?, _ cache: Cache) -> [CGFloat] {
        if let cap { return cache.ideal.map { min($0, cap) } }
        guard let available else { return cache.ideal.map { min($0, Self.floor) } }
        return MarkdownTable.columnWidths(ideal: cache.ideal, available: available, floor: Self.floor)
    }

    private func rowHeights(_ w: [CGFloat], _ subviews: Subviews) -> [CGFloat] {
        let count = (subviews.count + columns - 1) / max(columns, 1)
        return (0..<count).map { r in
            (0..<columns).reduce(CGFloat(0)) { m, c in
                let i = r * columns + c
                guard i < subviews.count else { return m }
                return max(m, ceil(subviews[i].sizeThatFits(ProposedViewSize(width: w[c], height: nil)).height))
            }
        }
    }
}
