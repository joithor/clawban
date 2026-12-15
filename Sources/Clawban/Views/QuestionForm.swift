import SwiftUI

/// The agent's pending questions, docked where the composer normally is: pick or type an answer and send it.
/// It takes the composer's place because a chat message doesn't answer a question; T3 only queues it.
struct QuestionForm: View {
    var request: UserQuestions
    /// "mate" or "minion".
    var who: String
    var maxHeight: CGFloat
    var connected: Bool
    /// Sends the answers to T3; returns once the question is no longer pending.
    var send: ([String: Any]) async throws -> Void
    var openInT3: (() -> Void)?
    /// Sets the form aside for the composer; nil where there's no composer (a card, the inbox).
    var writeMessage: (() -> Void)?

    @State private var answers: QuestionAnswers
    @State private var contentHeight: CGFloat = 0
    @State private var busy = false
    @State private var error: String?

    init(request: UserQuestions, who: String, maxHeight: CGFloat, connected: Bool,
         send: @escaping ([String: Any]) async throws -> Void, openInT3: (() -> Void)?,
         writeMessage: (() -> Void)? = nil) {
        self.request = request
        self.who = who
        self.maxHeight = maxHeight
        self.connected = connected
        self.send = send
        self.openInT3 = openInT3
        self.writeMessage = writeMessage
        _answers = State(initialValue: QuestionAnswers(request.questions))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                Text("The \(who) needs your answer to continue")
                Spacer(minLength: 4)
                if request.questions.count > 1 {
                    Text("\(answers.answeredCount) of \(request.questions.count) answered")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.amber)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(request.questions.indices, id: \.self) { question($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, maxHeight))
            .disabled(busy)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if let openInT3 {
                    Button("Answer in T3", action: openInT3).buttonStyle(CardButtonStyle())
                }
                if let writeMessage {
                    Button("Write a message instead", action: writeMessage)
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
                        .help("Show the message box. Messages wait until this question is answered.")
                }
                Spacer(minLength: 4)
                Button(action: submit) {
                    HStack(spacing: 5) {
                        if busy { Spinner(color: Theme.onColor(Theme.amber), size: 9) }
                        Text(busy ? "Sending…" : connected ? "Send answer" : "Connect to T3 and send")
                    }
                }
                .buttonStyle(CardButtonStyle(tint: Theme.amber, prominent: true))
                .disabled(busy || !answers.isComplete)
                .opacity(answers.isComplete ? 1 : 0.5)
                .help(!answers.isComplete ? "Answer every question first"
                      : connected ? "Send your answer to the \(who)"
                      : "Connects Clawban to T3 Code (as in Settings), then sends your answer")
            }
        }
        .padding(10)
        .background(Theme.amber.opacity(0.08))
        .overlay(alignment: .top) { Rectangle().fill(Theme.amber.opacity(0.6)).frame(height: 1.5) }
    }

    private func question(_ i: Int) -> some View {
        let q = request.questions[i]
        return VStack(alignment: .leading, spacing: 5) {
            Text(q.text).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if q.multiSelect {
                Text("Pick any that apply").font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
            }
            ForEach(q.options.indices, id: \.self) { option($0, of: i) }
            TextField(q.options.isEmpty ? "Type your answer" : "Or type your own answer",
                      text: Binding(get: { answers.entries[i].typed }, set: { answers.type($0, question: i) }),
                      axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(1...5)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
                .onSubmit(submit)
        }
    }

    private func option(_ o: Int, of i: Int) -> some View {
        let q = request.questions[i]
        let picked = answers.entries[i].picked.contains(o)
        let symbol = q.multiSelect ? (picked ? "checkmark.square.fill" : "square")
            : (picked ? "largecircle.fill.circle" : "circle")
        return Button { answers.toggle(option: o, question: i) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(picked ? Theme.amber : Theme.textDim)
                VStack(alignment: .leading, spacing: 1) {
                    Text(q.options[o].label).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                    if let d = q.options[o].detail {
                        Text(d).font(.system(size: 10.5)).foregroundStyle(Theme.textDim)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(picked ? Theme.amber.opacity(0.16) : Theme.card, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .strokeBorder(picked ? Theme.amber.opacity(0.8) : Theme.hairlineStrong, lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func submit() {
        guard !busy, answers.isComplete else { return }
        busy = true
        error = nil
        let payload = answers.payload
        Task { @MainActor in
            do { try await send(payload) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
