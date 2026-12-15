import Foundation

/// Questions an agent asked and is blocked on (T3's `user_input_request`), structured so the chat can take the answer.
struct UserQuestions: Equatable {
    struct Option: Equatable {
        var label: String
        var detail: String?
    }

    struct Question: Equatable {
        /// T3 keys each answer by this id.
        var id: String
        var text: String
        var options: [Option]
        var multiSelect: Bool
    }

    var requestID: String
    var questions: [Question]

    /// Nil when the payload lacks what an answer needs (it can then only be answered in T3).
    init?(payload p: [String: Any]) {
        guard let requestID = p["requestId"] as? String, !requestID.isEmpty,
              let raw = p["questions"] as? [[String: Any]], !raw.isEmpty else { return nil }
        var questions: [Question] = []
        for q in raw {
            guard let id = q["id"] as? String, let text = q["question"] as? String else { return nil }
            let options = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> Option? in
                guard let label = o["label"] as? String else { return nil }
                // T3 fills a missing description with the label; showing it twice would only repeat it.
                let detail = (o["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Option(label: label, detail: detail.flatMap { $0.isEmpty || $0 == label ? nil : $0 })
            }
            questions.append(Question(id: id, text: text, options: options, multiSelect: q["multiSelect"] as? Bool ?? false))
        }
        self.requestID = requestID
        self.questions = questions
    }
}

/// What the user has picked or typed so far, one entry per question.
struct QuestionAnswers: Equatable {
    struct Entry: Equatable {
        var picked: Set<Int> = []
        var typed = ""
    }

    let questions: [UserQuestions.Question]
    private(set) var entries: [Entry]

    init(_ questions: [UserQuestions.Question]) {
        self.questions = questions
        entries = questions.map { _ in Entry() }
    }

    /// A single-choice question holds one answer: picking an option replaces the pick and any typed text.
    mutating func toggle(option: Int, question i: Int) {
        if questions[i].multiSelect {
            entries[i].picked.formSymmetricDifference([option])
        } else {
            entries[i] = Entry(picked: [option])
        }
    }

    mutating func type(_ text: String, question i: Int) {
        entries[i].typed = text
        if !questions[i].multiSelect, !Self.trim(text).isEmpty { entries[i].picked = [] }
    }

    private static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func values(_ i: Int) -> [String] {
        let typed = Self.trim(entries[i].typed)
        return entries[i].picked.sorted().map { questions[i].options[$0].label } + (typed.isEmpty ? [] : [typed])
    }

    var answeredCount: Int { questions.indices.filter { !values($0).isEmpty }.count }
    var isComplete: Bool { answeredCount == questions.count }

    /// T3's `answers`: question id to a string, or to a list for a multi-select question.
    var payload: [String: Any] {
        var out: [String: Any] = [:]
        for (i, q) in questions.enumerated() {
            let v = values(i)
            guard let first = v.first else { continue }
            out[q.id] = q.multiSelect ? v : first
        }
        return out
    }
}
