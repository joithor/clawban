import Foundation

/// Where a mission is in its life. A mission is planned before anything is built (see docs/missions.md): the mate
/// proposes it, the user starts planning, and the mate asks one decision at a time. Approve, build and the closing
/// checks come later; until they exist a mission stays in planning.
enum MissionPhase: String, Codable, CaseIterable {
    case proposed, planning, approve, build, checks, done, cancelled

    var label: String {
        switch self {
        case .proposed: "Proposed"
        case .planning: "Plan"
        case .approve: "Approve"
        case .build: "Build"
        case .checks: "Checks"
        case .done: "Done"
        case .cancelled: "Cancelled"
        }
    }

    /// The four steps a mission walks through, in order.
    static let steps: [MissionPhase] = [.planning, .approve, .build, .checks]

    /// Still running: not finished and not turned down.
    var isOpen: Bool { self != .done && self != .cancelled }
}

/// How far the mate may go before it stops for the user. Merging and anything outward-facing is always the user's call.
enum MissionAutonomy: String, Codable, CaseIterable {
    case pauseEachStage = "pause_each_stage"
    case runToEnd = "run_to_end"

    var label: String { self == .pauseEachStage ? "Pause after each stage" : "Run to the end" }
}

/// What the user decided, in their words. Numbered D1, D2, ... per mission; only the user's words get a number.
struct MissionDecision: Codable, Hashable, Identifiable {
    var number: Int
    var question: String
    var answer: String
    var answeredAt: Date = .now

    var id: String { tag }
    var tag: String { "D\(number)" }
}

/// A decision the mate is waiting on, shown in the mission's thread as a card the user answers in place.
struct MissionQuestion: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    var question: String
    /// Why it matters and a concrete example, the way the mate would explain it to a colleague.
    var context: String?
    var options: [String] = []
    /// The card this blocks, as the mate named it.
    var blocks: String?
    var askedAt: Date = .now
}

/// A goal on one board: planned with the user, then built as cards. See docs/missions.md.
struct Mission: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var goal: String
    var phase: MissionPhase = .proposed
    var autonomy: MissionAutonomy = .pauseEachStage
    /// A Linear milestone or project the mission follows, by name.
    var milestone: String?
    var decisions: [MissionDecision] = []
    /// What the mate had to assume. Kept apart from decisions until the user decides them.
    var agentDefaults: [String] = []
    var questions: [MissionQuestion] = []
    /// The mate's working notes for this mission.
    var notes: String?
    var createdAt: Date = .now
    var updatedAt: Date = .now

    var isOpen: Bool { phase.isOpen }
    var isWaitingOnUser: Bool { phase == .proposed || !questions.isEmpty }

    /// The next free decision number.
    var nextDecisionNumber: Int { (decisions.map(\.number).max() ?? 0) + 1 }

    /// Records the user's answer to `questionID` as the next numbered decision and removes the question.
    /// Returns the decision, or nil when that question is no longer pending.
    @discardableResult
    mutating func answer(_ questionID: UUID, with text: String, at date: Date = .now) -> MissionDecision? {
        let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, let i = questions.firstIndex(where: { $0.id == questionID }) else { return nil }
        let d = MissionDecision(number: nextDecisionNumber, question: questions[i].question, answer: answer, answeredAt: date)
        questions.remove(at: i)
        decisions.append(d)
        updatedAt = date
        return d
    }
}

enum Missions {
    /// Most missions a board keeps open at once.
    static let openLimit = 8
    /// Most decisions waiting on the user at once in one mission; more would bury the thread.
    static let pendingQuestionLimit = 3
    static let maxOptions = 4

    /// The mission named by `value` (id, or title or goal matched loosely), among `list`.
    static func find(_ value: String?, in list: [Mission], live: UUID?) -> Mission? {
        let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            if let live, let m = list.first(where: { $0.id == live && $0.isOpen }) { return m }
            let open = list.filter(\.isOpen)
            return open.count == 1 ? open[0] : nil
        }
        if let id = UUID(uuidString: raw), let m = list.first(where: { $0.id == id }) { return m }
        let n = normalize(raw)
        let exact = list.filter { normalize($0.title) == n }
        if exact.count == 1 { return exact[0] }
        let partial = list.filter { normalize($0.title).contains(n) || normalize($0.goal).contains(n) }
        return partial.count == 1 ? partial[0] : nil
    }

    static func normalize(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// A short name from a goal: its first words.
    static func title(from goal: String) -> String {
        let words = goal.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
        return words.count > 40 ? String(words.prefix(40)) + "…" : words
    }

    /// Cards in `mission` that are in a Done column, and how many it has.
    static func progress(of mission: Mission, cards: [Card], board: Board) -> (done: Int, total: Int) {
        let mine = cards.filter { $0.missionID == mission.id && !$0.pendingArchive }
        let doneColumns = Set(board.columns.filter { $0.role == .done }.map(\.id))
        return (mine.filter { doneColumns.contains($0.columnID) }.count, mine.count)
    }

    // MARK: Messages to the mate

    /// Tells the mate the user turned a proposal into a plan.
    static func startedMessage(_ m: Mission) -> String {
        "[Clawban] The user started planning mission \"\(m.title)\" (\(m.goal)). Autonomy: \(m.autonomy.label.lowercased()). "
            + "You are in the Plan phase: don't create cards or start agents for it yet. Ask one decision at a time with "
            + "`clawban_mission_ask`, and keep what you assume in `clawban_update_mission` agent_defaults."
    }

    static func declinedMessage(_ m: Mission) -> String {
        "[Clawban] The user said not now to mission \"\(m.title)\". Drop it; don't propose it again unless they ask."
    }

    static func answerMessage(_ m: Mission, _ d: MissionDecision) -> String {
        "[Clawban] Decision \(d.tag) on mission \"\(m.title)\" (the user's words): \(d.question) -> \(d.answer)"
    }

    /// Clean switching: the mate puts the mission it was on in its notes, then reads the new one.
    static func focusMessage(_ m: Mission, from old: Mission?) -> String {
        var s = "[Clawban] The user switched to mission \"\(m.title)\" (phase: \(m.phase.label))."
        if let old, old.id != m.id {
            s += " First save where \"\(old.title)\" stands in its notes with `clawban_update_mission`."
        }
        s += " Goal: \(m.goal)."
        if !m.decisions.isEmpty {
            s += " Decisions so far: " + m.decisions.map { "\($0.tag) \($0.answer)" }.joined(separator: "; ") + "."
        }
        if !m.questions.isEmpty { s += " \(m.questions.count) question(s) still wait on the user." }
        if let n = m.notes, !n.isEmpty { s += " Your notes: \(n)" }
        return s
    }
}
