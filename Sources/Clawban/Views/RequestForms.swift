import AppKit
import SwiftUI

/// The form for one request a thread waits on: a question, an approval or a secret.
struct RequestForm: View {
    var request: T3PendingRequest
    /// "mate", "minion" or "agent".
    var who: String
    var maxHeight: CGFloat
    var send: (T3RequestResponse) async throws -> Void
    var openInT3: (() -> Void)?
    var writeMessage: (() -> Void)? = nil

    var body: some View {
        switch request.form {
        case .question(let q):
            QuestionForm(request: q, who: who, maxHeight: maxHeight, connected: T3Server.hasToken || ClawbanApp.isDemo,
                         send: { try await send(.answers($0)) }, openInT3: openInT3, writeMessage: writeMessage)
        case .approval(let a):
            ApprovalForm(approval: a, who: who, maxHeight: maxHeight, send: send, openInT3: openInT3, writeMessage: writeMessage)
        case .secret(let s):
            SecretForm(prompt: s, who: who, send: send, openInT3: openInT3)
        case .inT3:
            VStack(alignment: .leading, spacing: 6) {
                Label(request.title, systemImage: request.kind.symbol)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.amber)
                HStack {
                    Text("This one can only be answered in T3.").font(.system(size: 11)).foregroundStyle(Theme.textDim)
                    Spacer(minLength: 4)
                    if let openInT3 { Button("Answer in T3", action: openInT3).buttonStyle(CardButtonStyle(tint: Theme.amber)) }
                }
            }
            .padding(10)
            .requestFormChrome()
        }
    }
}

private extension View {
    func requestFormChrome() -> some View {
        background(Theme.amber.opacity(0.08))
            .overlay(alignment: .top) { Rectangle().fill(Theme.amber.opacity(0.6)).frame(height: 1.5) }
    }
}

private struct FormError: View {
    var text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 10.5)).foregroundStyle(Theme.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A command or tool call the agent couldn't run without the user's OK: shows what and why, then Approve / Decline
/// (T3's own options), with an optional note for the agent on a decline.
struct ApprovalForm: View {
    var approval: T3Approval
    var who: String
    var maxHeight: CGFloat
    var send: (T3RequestResponse) async throws -> Void
    var openInT3: (() -> Void)?
    var writeMessage: (() -> Void)?

    @State private var feedback = ""
    @State private var busy: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The \(who) needs your approval to continue", systemImage: T3RequestKind.approval.symbol)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.amber)
            Text(approval.question).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text)
            if !approval.prompt.isEmpty {
                ScrollView {
                    Text(approval.prompt)
                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: max(60, min(maxHeight * 0.6, 220)))
                .fixedSize(horizontal: false, vertical: true)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
            }
            if let reason = approval.reason {
                Text(reason).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if approval.options.contains(where: \.declines) {
                TextField("Why not? (optional, sent with Decline)", text: $feedback, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 11.5)).lineLimit(1...3)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            if let error { FormError(text: error) }
            HStack(spacing: 8) {
                if let openInT3 { Button("Open in T3", action: openInT3).buttonStyle(CardButtonStyle()) }
                if let writeMessage {
                    Button("Write a message instead", action: writeMessage)
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
                }
                Spacer(minLength: 4)
                // Decline first, the main approval last (rightmost), as macOS places a default button.
                let shown = approval.options.filter(\.declines) + approval.options.filter { !$0.declines }.reversed()
                ForEach(Array(shown.enumerated()), id: \.offset) { i, option in
                    let primary = !option.declines && i == shown.count - 1
                    Button { choose(option) } label: {
                        HStack(spacing: 5) {
                            if busy == option.decision { Spinner(color: primary ? Theme.onColor(Theme.amber) : Theme.textDim, size: 9) }
                            Text(option.label)
                        }
                    }
                    .buttonStyle(CardButtonStyle(tint: primary ? Theme.amber : option.declines ? nil : Theme.amber,
                                                 prominent: primary))
                    .disabled(busy != nil)
                    .help(option.warning ?? (option.declines ? "Tell the \(who) not to do it" : "Let the \(who) go ahead"))
                }
            }
        }
        .padding(10)
        .requestFormChrome()
    }

    private func choose(_ option: T3Approval.Option) {
        guard busy == nil else { return }
        busy = option.decision
        error = nil
        let note = feedback
        Task { @MainActor in
            do { try await send(.decision(option, feedback: note)) } catch { self.error = error.localizedDescription }
            busy = nil
        }
    }
}

/// A secret the agent asked for (a password, a token). The value goes from the field straight to T3, which saves it to
/// an owner-only file for the agent; Clawban doesn't log, keep or show it, and the field is cleared once it's sent.
struct SecretForm: View {
    var prompt: T3SecretPrompt
    var who: String
    var send: (T3RequestResponse) async throws -> Void
    var openInT3: (() -> Void)?

    @State private var secret = ""
    @State private var busy: String?
    @State private var error: String?

    private var hasValue: Bool { !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The \(who) needs a secret to continue", systemImage: T3RequestKind.secret.symbol)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.amber)
            Text(prompt.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text)
                .textSelection(.enabled)
            if !prompt.reason.isEmpty {
                Text(prompt.reason).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let url = prompt.url {
                Button { NSWorkspace.shared.open(url) } label: {
                    Label("Get it at \(url.host ?? url.absoluteString)", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.accent)
                .help(url.absoluteString)
            }
            SecureField(prompt.placeholder ?? "Paste the secret", text: $secret)
                .textFieldStyle(.plain).font(.system(size: 12))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
                .privacySensitive()
                .disabled(busy != nil)
                .onSubmit { submit(save: true) }
            Text("Goes straight to T3, which saves it to a private file for the \(who). Clawban doesn't keep it.")
                .font(.system(size: 10)).foregroundStyle(Theme.textFaint)
            if let error { FormError(text: error) }
            HStack(spacing: 8) {
                if let openInT3 { Button("Open in T3", action: openInT3).buttonStyle(CardButtonStyle()) }
                Spacer(minLength: 4)
                Button { submit(save: false) } label: {
                    HStack(spacing: 5) {
                        if busy == "decline" { Spinner(color: Theme.textDim, size: 9) }
                        Text("Decline")
                    }
                }
                .buttonStyle(CardButtonStyle())
                .disabled(busy != nil)
                .help("Tell the \(who) you won't give it")
                Button { submit(save: true) } label: {
                    HStack(spacing: 5) {
                        if busy == "save" { Spinner(color: Theme.onColor(Theme.amber), size: 9) }
                        Text("Save for the \(who)")
                    }
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .disabled(busy != nil || !hasValue)
                .opacity(hasValue ? 1 : 0.5)
            }
        }
        .padding(10)
        .requestFormChrome()
        .onDisappear { secret = "" }
    }

    private func submit(save: Bool) {
        guard busy == nil, !save || hasValue else { return }
        busy = save ? "save" : "decline"
        error = nil
        Task { @MainActor in
            do {
                try await send(.secret(save ? secret : nil))
                secret = ""
            } catch {
                self.error = error.localizedDescription
            }
            busy = nil
        }
    }
}

/// Every request a card's thread waits on, each with its form; polls T3 while shown. Used in the card popover and the
/// inbox tray.
struct ThreadRequestsView: View {
    var threadID: String
    var link: String?
    var maxHeight: CGFloat = 320
    /// The most the whole list may take before it scrolls (several requests at once); nil grows freely.
    var listMaxHeight: CGFloat?
    /// Called after an answer goes through (the card refreshes its agent).
    var onAnswered: () -> Void = {}

    @State private var model: ThreadRequests
    @State private var contentHeight: CGFloat = 0

    init(threadID: String, link: String?, maxHeight: CGFloat = 320, listMaxHeight: CGFloat? = nil,
         onAnswered: @escaping () -> Void = {}) {
        self.threadID = threadID
        self.link = link
        self.maxHeight = maxHeight
        self.listMaxHeight = listMaxHeight
        self.onAnswered = onAnswered
        _model = State(initialValue: ThreadRequests.forThread(threadID))
    }

    private var openInT3: (() -> Void)? { link.map { l in { T3Client.open(link: l) } } }

    var body: some View {
        Group {
            if let listMaxHeight {
                ScrollView {
                    list.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(contentHeight, 1), listMaxHeight))
            } else {
                list
            }
        }
        .task(id: threadID) {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.loaded {
                HStack(spacing: 6) { Spinner(color: Theme.amber, size: 10); Text("Reading what the agent asked…") }
                    .font(.system(size: 11)).foregroundStyle(Theme.textDim)
            } else if model.requests.isEmpty {
                Label("Nothing waiting any more", systemImage: "checkmark.circle")
                    .font(.system(size: 11)).foregroundStyle(Theme.textDim)
            }
            ForEach(model.requests) { request in
                RequestForm(request: request, who: "agent", maxHeight: maxHeight,
                            send: { response in
                                try await model.respond(request, response)
                                onAnswered()
                            },
                            openInT3: openInT3)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .id(request.id)
            }
        }
    }
}
