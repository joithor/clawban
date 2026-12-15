import AppKit
import SwiftUI

/// One transcript item. Equatable so SwiftUI skips rows whose item didn't change between polls.
struct TranscriptRow: View, Equatable {
    var item: TranscriptItem
    var onOpenImage: (TranscriptImage) -> Void

    static func == (a: TranscriptRow, b: TranscriptRow) -> Bool { a.item == b.item }

    var body: some View {
        switch item.kind {
        case .message(let isUser, let text, let images, let fromAgent):
            if isUser, images.isEmpty, let note = ChatNote.classify(text, fromAgent: fromAgent) {
                ChatNoteRow(note: note)
            } else {
                // What's left from Clawban is the user's own message, typed in the panel's composer.
                MessageBubble(text: text, isUser: isUser, images: images,
                              streaming: item.streaming || item.status == .running, onOpenImage: onOpenImage)
            }
        case .reasoning(let text):
            ReasoningRow(text: text, live: item.streaming || item.status.isLive)
        case .tool(let tool):
            ToolRow(tool: tool, status: item.status)
        case .request(let text, let pending):
            RequestRow(text: text, waiting: item.status == .waiting, pending: pending)
        case .notice(let text, let isError):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(isError ? Theme.red : Theme.textFaint)
                Text(text).foregroundStyle(isError ? Theme.red.opacity(0.9) : Theme.textDim).textSelection(.enabled)
            }
            .font(.system(size: 11))
            .padding(.leading, 4)
        }
    }
}

struct MessageBubble: View {
    var text: String
    var isUser: Bool
    var images: [TranscriptImage] = []
    var fromClawban = false
    var streaming = false
    var onOpenImage: (TranscriptImage) -> Void = { _ in }

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 40) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                if fromClawban {
                    Label("Clawban", systemImage: "bolt.horizontal.circle")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textFaint)
                }
                if !images.isEmpty {
                    ImageStrip(images: images, alignTrailing: isUser, onOpen: onOpenImage)
                }
                if !text.isEmpty || streaming {
                    HStack(alignment: .lastTextBaseline, spacing: 4) {
                        MarkdownMessageText(text: text)
                            .tint(Theme.accent)
                            .environment(\.openURL, OpenURLAction { ChatLinks.open($0) })
                        if streaming { PulseDot(color: Theme.accent, size: 5) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(isUser ? Theme.accent.opacity(fromClawban ? 0.12 : 0.22) : Theme.card,
                                in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(isUser ? Theme.accent.opacity(0.38) : Theme.hairline, lineWidth: 0.75))
                }
            }
            if !isUser { Spacer(minLength: 40) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}

/// A note between the board's threads or from Clawban (`ChatNote`): one slim line, expanded on click.
struct ChatNoteRow: View {
    var note: ChatNote.Note
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).frame(width: 9)
                    Label(note.kind.label, systemImage: note.kind.symbol)
                        .font(.system(size: 11, weight: .medium)).fixedSize()
                    if !expanded {
                        Text(note.summary).lineLimit(1).truncationMode(.tail).foregroundStyle(Theme.textFaint)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.textDim)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse" : "Show the whole message")
            if expanded {
                MarkdownMessageText(text: note.body)
                    .tint(Theme.cyan)
                    .environment(\.openURL, OpenURLAction { ChatLinks.open($0) })
                    .padding(.leading, 15)
                    .opacity(0.85)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.textFaint.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Links in chat messages: T3 thread links open in the T3 Code app (not the browser); the rest go to the system.
enum ChatLinks {
    static func isT3(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.scheme == "https" || url.scheme == "http" else { return false }
        return host == "t3.codes" || host.hasSuffix(".t3.codes")
    }

    @MainActor
    static func open(_ url: URL) -> OpenURLAction.Result {
        // Card links go straight to the board; no round trip through the system.
        if DeepLink(url: url) != nil { return Navigator.handle(url) ? .handled : .discarded }
        return openExternal(url) ? .handled : .systemAction
    }

    /// GitHub PR links follow the user's PR opener setting (e.g. Donzo Code); T3 links open the T3 app. Returns
    /// false for anything else, which the caller hands to the system.
    @MainActor @discardableResult
    static func openExternal(_ url: URL) -> Bool {
        if PROpener.parse(url.absoluteString) != nil {
            PROpener.open(url.absoluteString)
            return true
        }
        if LinearOpener.identifier(fromURL: url.absoluteString) != nil {
            LinearOpener.open(url: url.absoluteString)
            return true
        }
        guard isT3(url) else { return false }
        T3Client.open(link: url.absoluteString)
        return true
    }
}

struct ImageStrip: View {
    var images: [TranscriptImage]
    var alignTrailing: Bool
    var onOpen: (TranscriptImage) -> Void

    var body: some View {
        VStack(alignment: alignTrailing ? .trailing : .leading, spacing: 3) {
            HStack(spacing: 6) {
                ForEach(images) { img in
                    Button { onOpen(img) } label: {
                        Group {
                            if let ns = Thumbnails.image(for: img.url) {
                                Image(nsImage: ns).resizable().scaledToFit()
                            } else {
                                VStack(spacing: 3) {
                                    Image(systemName: "photo")
                                    Text(img.name).lineLimit(1).font(.system(size: 9))
                                }
                                .foregroundStyle(Theme.textFaint)
                                .frame(width: 90, height: 70)
                            }
                        }
                        .frame(maxWidth: 160, maxHeight: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .help(img.name)
                }
            }
            if images.contains(where: \.sentAsPath) {
                Text("sent as file path").font(.system(size: 9.5)).foregroundStyle(Theme.textFaint)
                    .help("T3's CLI can't attach images, so Clawban saved the image and put its path in the message for the agent to open.")
            }
        }
    }
}

struct ReasoningRow: View {
    var text: String
    var live: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(Theme.snappy) { expanded.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Image(systemName: "brain").font(.system(size: 10))
                    Text(live ? "Thinking…" : "Thought").font(.system(size: 11, weight: .medium))
                    if live { Spinner(color: Theme.purple, size: 8) }
                }
                .foregroundStyle(Theme.purple.opacity(0.85))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .shimmer(live && !expanded, cornerRadius: 4)
            if expanded && !text.isEmpty {
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Theme.purple.opacity(0.3)).frame(width: 1.5).padding(.leading, 4)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ToolRow: View {
    var tool: TranscriptTool
    var status: TranscriptItemStatus
    @State private var expanded = false

    private var icon: String {
        switch tool.kind {
        case .command: "terminal"
        case .edit: "pencil.line"
        case .mcp: "wrench.and.screwdriver"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .subagent: "person.2"
        case .other: "gearshape"
        }
    }

    private var summary: AttributedString {
        (try? AttributedString(markdown: tool.summary)) ?? AttributedString(tool.summary)
    }

    private var hasDetail: Bool { tool.output != nil || (tool.input.map { $0 != tool.summary } ?? false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { if hasDetail { withAnimation(Theme.snappy) { expanded.toggle() } } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .opacity(hasDetail ? 1 : 0)
                    Image(systemName: icon).font(.system(size: 10)).frame(width: 12)
                    Text(summary).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    statusMark
                }
                .foregroundStyle(status.isBad ? Theme.red.opacity(0.9) : Theme.textDim)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Theme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.75))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    if let input = tool.input, !input.isEmpty, tool.kind != .edit || tool.output == nil {
                        detail(input, dim: false)
                    }
                    if let output = tool.output { detail(output, dim: true) }
                }
                .padding(.leading, 18)
            }
        }
    }

    @ViewBuilder private var statusMark: some View {
        switch status {
        case .running, .pending: Spinner(color: Theme.blue, size: 9)
        case .waiting: PulseDot(color: Theme.amber, size: 6)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.red).font(.system(size: 10))
        case .interrupted, .cancelled: Image(systemName: "stop.circle").foregroundStyle(Theme.textFaint).font(.system(size: 10))
        default: Image(systemName: "checkmark").foregroundStyle(Theme.green.opacity(0.7)).font(.system(size: 9, weight: .bold))
        }
    }

    private func detail(_ s: String, dim: Bool) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(s)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(dim ? Theme.textDim : Theme.text)
                .textSelection(.enabled)
                .fixedSize()
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct RequestRow: View {
    var text: String
    var waiting: Bool
    /// The request's form, docked at the bottom of the chat while it waits; nil (or `.inT3`) when only T3 can answer.
    var pending: T3PendingRequest?

    private var kind: T3RequestKind { pending?.kind ?? .question }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(waiting ? Self.waitingLabel(kind) : Self.doneLabel(kind, text: text), systemImage: kind.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(waiting ? Theme.amber : Theme.textDim)
            if waiting, let pending, pending.canAnswerHere {
                // The form below shows the details; don't repeat them here.
                Label(Self.answerBelow(pending), systemImage: "arrow.down")
                    .font(.system(size: 12)).foregroundStyle(Theme.text)
            } else {
                Text(text).font(.system(size: 12)).foregroundStyle(Theme.text).textSelection(.enabled)
                if waiting {
                    Text("This one can only be answered in T3.").font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.amber.opacity(waiting ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(waiting ? 0.4 : 0.15), lineWidth: 0.75))
    }

    static func waitingLabel(_ kind: T3RequestKind) -> String {
        switch kind {
        case .approval: return "Waiting for your approval"
        case .question: return "Waiting for your answer"
        case .secret: return "Waiting for a secret"
        case .link: return "Waiting for a linked environment"
        }
    }

    static func doneLabel(_ kind: T3RequestKind, text: String = "") -> String {
        switch kind {
        case .approval: return "Asked for approval"
        case .question:
            let answered = text.split(separator: "\n").contains { $0.hasPrefix("✓ ") || $0.hasPrefix("✎ ") }
            return answered ? "Asked · answered" : "Asked"
        case .secret: return "Asked for a secret"
        case .link: return "Asked to link"
        }
    }

    static func answerBelow(_ r: T3PendingRequest) -> String {
        switch r.form {
        case .question(let q):
            return q.questions.count == 1 ? "Answer the question below" : "Answer the \(q.questions.count) questions below"
        case .approval: return "Approve or decline below"
        case .secret: return "Enter it below"
        case .inT3: return ""
        }
    }
}

/// A larger view of an image, opened by clicking a thumbnail.
struct ImagePreviewSheet: View {
    var url: URL
    var name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(name).font(.headline).lineLimit(1)
                Spacer()
                Button("Open in Preview") { NSWorkspace.shared.open(url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let img = NSImage(contentsOf: url) {
                Image(nsImage: img).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("The image file is missing:\n\(url.path)").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .frame(minWidth: 520, idealWidth: 820, minHeight: 380, idealHeight: 620)
    }
}

struct PreviewTarget: Identifiable {
    var url: URL
    var name: String
    var id: String { url.path }
}
