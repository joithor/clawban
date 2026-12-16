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

/// One stage of an approved plan: one card, one PR. Tagged S1, S2, ... by position.
struct MissionStage: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    var title: String
    /// The card brief the stage's agent gets (Goal, Context, Steps, Done when, Verify, Out of scope).
    var brief: String
    /// The card made from this stage when the user approved the plan.
    var cardID: UUID?
    /// What was shown working in the running app before this stage's PR (steps, what was seen, a screenshot path).
    /// Recorded by the mate with `clawban_stage_proof`, or taken from the PR description's Proof section (`PRProof`).
    /// Optional so older saved missions decode.
    var proof: String?
    var provedAt: Date?
    /// Where `proof` came from: "pr" when Clawban took it from the PR description, "mate" (or nil, older data) when the
    /// mate recorded it. A proof from the PR follows later edits of the description; the mate's is never overwritten.
    var proofSource: String?
    /// When Clawban told the mate this stage's PR is up (once per stage), so the checkpoint isn't repeated.
    var checkpointAt: Date?
    /// When the user pressed Continue to start this stage (autonomy: pause after each stage).
    var continuedAt: Date?
    /// When Clawban told the mate this stage merged and the next stage can start (once per stage).
    var mergedNoteAt: Date?

    var hasProof: Bool { !(proof ?? "").isEmpty }
    /// The proof was taken from the PR description rather than recorded by the mate.
    var proofFromPR: Bool { hasProof && proofSource == MissionStage.fromPR }

    static let fromPR = "pr"
    static let fromMate = "mate"
}

/// Where a stage's card stands in the build, derived from the card (nothing extra is stored).
enum StageStatus: String {
    case notStarted, working, prOpen, merged

    var label: String {
        switch self {
        case .notStarted: "Not started"
        case .working: "Agent working"
        case .prOpen: "PR open"
        case .merged: "Merged"
        }
    }
}

enum MissionVerdict: String, Codable, CaseIterable {
    case pass, needsWork = "needs_work", blocked

    var label: String {
        switch self {
        case .pass: "PASS"
        case .needsWork: "NEEDS WORK"
        case .blocked: "BLOCKED"
        }
    }
}

/// The vet pass on a submitted plan: one read by a thread that didn't write it (the minion, when the board has one).
struct MissionReview: Codable, Hashable {
    var verdict: MissionVerdict
    var summary: String
    var findings: [String] = []
    /// "minion" or "mate".
    var by: String
    var at: Date = .now
}

/// The two closing checks. They are checks, not PRs: read with fresh eyes, they never open, merge or push anything.
enum MissionCheckKind: String, Codable, CaseIterable {
    case performance, bugs

    var label: String { self == .performance ? "Performance sweep" : "Bug sweep" }
    /// The argument value of `clawban_check_result`.
    var tag: String { rawValue }
}

enum MissionCheckState: String, Codable {
    case pending, running, passed, failed
}

/// One closing check's state and what it found. Run by the board's minion, or the mate when there is none.
struct MissionCheck: Codable, Hashable, Identifiable {
    var kind: MissionCheckKind
    var state: MissionCheckState = .pending
    var summary: String = ""
    var findings: [String] = []
    /// "minion" or "mate": who runs it, then who reported it.
    var by: String?
    var at: Date?

    var id: String { kind.rawValue }
}

/// The Linear project milestone a mission mirrors on a Linear board with a project (docs/missions.md, "Linear").
/// Only the title and goal sync (as the milestone's name and description), and which issues are in it; the mission's
/// phase, stages and checks never go to Linear.
struct MissionLinear: Codable, Hashable {
    var milestoneID: String
    /// The project the milestone lives in. A board moved to another project gets a new milestone there.
    var projectID: String
    /// Where to open it (the project's page: milestones have no page of their own).
    var url: String?
    /// The name and description last written to or read from Linear. A side whose value differs from these changed
    /// it since, so no dirty flags are needed: Linear's change is taken unless the mission changed it too (local wins).
    var pushedName: String
    var pushedGoal: String
    var remoteUpdatedAt: Date?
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
    /// The submitted plan: a short summary, then the stages that become cards on approval.
    var plan: String?
    var stages: [MissionStage] = []
    var review: MissionReview?
    /// When Clawban asked a second thread to vet the plan; cleared when the plan changes.
    var reviewRequestedAt: Date?
    /// The closing checks (performance sweep, bug sweep), once the mission reaches Checks.
    var checks: [MissionCheck] = []
    /// When Clawban asked the minion (or mate) to run the checks; nil until the request has been sent, so a failed send
    /// is tried again. Cleared by Run checks again.
    var checkRequestedAt: Date?
    /// The Linear milestone this mission mirrors, once made (see `MissionLinear`).
    var linear: MissionLinear?
    /// Mirror the mission to a Linear milestone (on a Linear board with a project). Opt in: off until the user turns it
    /// on in the mission's header, and nothing is written to Linear for the mission before that. Turning it off stops
    /// syncing and leaves the milestone in Linear as it is.
    var syncToLinear: Bool = false
    /// Why sync stopped on its own (the milestone was deleted in Linear), shown until the user turns it on again.
    var linearNote: String?
    /// The mission's canvas (a `MateCanvas` id on the board): the high-level plan the mate keeps current. The chat
    /// shows only a compact list and links to it.
    var canvasID: String?
    var createdAt: Date = .now
    var updatedAt: Date = .now

    var isOpen: Bool { phase.isOpen }
    var isWaitingOnUser: Bool { phase == .proposed || phase == .approve || !questions.isEmpty }

    /// The build found something the plan didn't settle: the mate asked a new decision, so the mission shows Plan again
    /// until the user answers. The stored phase stays Build (the cards already exist).
    var isReplanning: Bool { phase == .build && !questions.isEmpty }
    /// The step the stepper highlights.
    var shownPhase: MissionPhase { isReplanning ? .planning : phase }

    /// The user can approve the plan: it has stages and the vet pass didn't block it.
    var canApprove: Bool { phase == .approve && !stages.isEmpty && review?.verdict != .blocked }

    /// Both closing checks passed.
    var allChecksPassed: Bool { !checks.isEmpty && Set(checks.map(\.kind)) == Set(MissionCheckKind.allCases) && checks.allSatisfy { $0.state == .passed } }
    var anyCheckFailed: Bool { checks.contains { $0.state == .failed } }
    /// A check hasn't reported yet (not started, or running).
    var anyCheckUnfinished: Bool {
        MissionCheckKind.allCases.contains { k in checks.first { $0.kind == k }.map { $0.state == .pending || $0.state == .running } ?? true }
    }
    /// The user may close a mission in Checks without waiting for every check to pass.
    var canFinishAnyway: Bool { phase == .checks && (anyCheckFailed || anyCheckUnfinished) }

    func check(_ kind: MissionCheckKind) -> MissionCheck? { checks.first { $0.kind == kind } }

    /// Both checks present, in order (a mission that reached Checks some other way may have none yet).
    mutating func ensureChecks() {
        for kind in MissionCheckKind.allCases where !checks.contains(where: { $0.kind == kind }) {
            checks.append(MissionCheck(kind: kind))
        }
        checks.sort { MissionCheckKind.allCases.firstIndex(of: $0.kind)! < MissionCheckKind.allCases.firstIndex(of: $1.kind)! }
    }

    static func stageTag(_ index: Int) -> String { "S\(index + 1)" }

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

extension Mission {
    /// Every field but the id, title and goal may be missing from saved data (older builds didn't write them).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title)
        goal = try c.decode(String.self, forKey: .goal)
        phase = try c.decodeIfPresent(MissionPhase.self, forKey: .phase) ?? .proposed
        autonomy = try c.decodeIfPresent(MissionAutonomy.self, forKey: .autonomy) ?? .pauseEachStage
        milestone = try c.decodeIfPresent(String.self, forKey: .milestone)
        decisions = try c.decodeIfPresent([MissionDecision].self, forKey: .decisions) ?? []
        agentDefaults = try c.decodeIfPresent([String].self, forKey: .agentDefaults) ?? []
        questions = try c.decodeIfPresent([MissionQuestion].self, forKey: .questions) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        stages = try c.decodeIfPresent([MissionStage].self, forKey: .stages) ?? []
        review = try c.decodeIfPresent(MissionReview.self, forKey: .review)
        reviewRequestedAt = try c.decodeIfPresent(Date.self, forKey: .reviewRequestedAt)
        checks = try c.decodeIfPresent([MissionCheck].self, forKey: .checks) ?? []
        checkRequestedAt = try c.decodeIfPresent(Date.self, forKey: .checkRequestedAt)
        linear = try c.decodeIfPresent(MissionLinear.self, forKey: .linear)
        syncToLinear = try c.decodeIfPresent(Bool.self, forKey: .syncToLinear) ?? false
        linearNote = try c.decodeIfPresent(String.self, forKey: .linearNote)
        canvasID = try c.decodeIfPresent(String.self, forKey: .canvasID)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
    }
}

enum Missions {
    /// Most missions a board keeps open at once.
    static let openLimit = 8
    /// Most decisions waiting on the user at once in one mission; more would bury the thread.
    static let pendingQuestionLimit = 3
    static let maxOptions = 4
    /// Most stages in one plan. A bigger job is two missions.
    static let maxStages = 12
    /// The checks a mission runs after its cards are done. They are checks, not PRs.
    static let closingChecks = ["Performance sweep", "Bug sweep"]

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

    // MARK: Board filter

    /// The board's cards when it shows only `missionID`'s ("Show on board"); nil shows them all. One comparison per
    /// card, nothing else, since it runs whenever a column lays out.
    static func filter(cards: [Card], missionID: UUID?) -> [Card] {
        guard let missionID else { return cards }
        return cards.filter { $0.missionID == missionID }
    }

    /// The mission the board is filtered to: `id`, while it is an open mission of `missions` (a proposal can't be).
    static func boardFilter(_ id: UUID?, in missions: [Mission]) -> Mission? {
        guard let id else { return nil }
        return missions.first { $0.id == id && $0.isOpen && $0.phase != .proposed }
    }

    /// The ids of `missions` a board filter may stay on.
    static func filterable(_ missions: [Mission]) -> Set<UUID> {
        Set(missions.filter { $0.isOpen && $0.phase != .proposed }.map(\.id))
    }

    // MARK: Build

    /// The card behind stage `stage`.
    static func card(for stage: MissionStage, in cards: [Card]) -> Card? {
        stage.cardID.flatMap { id in cards.first { $0.id == id && !$0.pendingArchive } }
    }

    /// A stage's status, from its card: in a Done column (or all its PRs merged) is merged; an open PR is PR open;
    /// an agent on the card is working; otherwise not started.
    static func stageStatus(_ stage: MissionStage, card: Card?, board: Board) -> StageStatus {
        guard let card else { return .notStarted }
        if board.columns.first(where: { $0.id == card.columnID })?.role == .done || card.agent?.allPRsDone == true { return .merged }
        guard let agent = card.agent else { return .notStarted }
        return agent.hasOpenPR ? .prOpen : .working
    }

    /// The PR to show for a stage: its open one, else the latest.
    static func pullRequest(of card: Card?) -> PullRequestRef? {
        let prs = card?.agent?.pullRequests ?? []
        return prs.last { $0.state == "open" } ?? prs.last
    }

    static func statuses(of mission: Mission, cards: [Card], board: Board) -> [StageStatus] {
        mission.stages.map { stageStatus($0, card: card(for: $0, in: cards), board: board) }
    }

    /// The first stage that isn't merged yet.
    static func currentStage(of mission: Mission, cards: [Card], board: Board) -> Int? {
        statuses(of: mission, cards: cards, board: board).firstIndex { $0 != .merged }
    }

    /// With autonomy "pause after each stage", the stage the user can start now: not started, and the one before it has
    /// its PR up or merged (or it's the first).
    static func continuable(_ mission: Mission, cards: [Card], board: Board) -> Int? {
        guard mission.phase == .build, mission.autonomy == .pauseEachStage, mission.questions.isEmpty else { return nil }
        let st = statuses(of: mission, cards: cards, board: board)
        guard let i = st.firstIndex(of: .notStarted), i > 0, st[i - 1] == .prOpen || st[i - 1] == .merged,
              st[..<i].allSatisfy({ $0 == .prOpen || $0 == .merged }) else { return nil }
        return i
    }

    /// What Clawban owes the mate about a mission's build right now: a stage's PR just came up, a stage merged and the next
    /// can start, or every stage merged.
    struct BuildNote: Equatable {
        enum Kind: Equatable { case checkpoint(stageID: UUID), merged(stageID: UUID), allMerged }
        var missionID: UUID
        var kind: Kind
        var message: String
    }

    /// Pure: the notes due for `board`'s missions in Build. Each is due once.
    /// - Checkpoint: a stage's PR is up (its agent isn't mid-run). Pause: stop for the user. Run to the end: record proof and
    ///   tell the user the PR is ready to merge.
    /// - Merged: a stage's card is merged and the next hasn't started. Run to the end: start the next stage now. Pause: only
    ///   when the user already pressed Continue for it (the mate was told to wait for this merge).
    /// - All merged: one note, and the mission moves to Checks.
    /// None while a decision waits on the user. Merging itself is never automated.
    static func buildNotes(board: Board, cards: [Card]) -> [BuildNote] {
        var notes: [BuildNote] = []
        for m in board.allMissions where m.phase == .build && !m.stages.isEmpty && m.stages.allSatisfy({ $0.cardID != nil }) {
            let st = statuses(of: m, cards: cards, board: board)
            if st.allSatisfy({ $0 == .merged }) {
                notes.append(BuildNote(missionID: m.id, kind: .allMerged,
                                       message: allMergedMessage(m, runner: board.minion != nil ? "minion" : "mate")))
                continue
            }
            guard m.questions.isEmpty else { continue }
            for (i, stage) in m.stages.enumerated() {
                let card = card(for: stage, in: cards)
                let next: MissionStage? = i + 1 < m.stages.count ? m.stages[i + 1] : nil
                let nextStatus: StageStatus? = i + 1 < st.count ? st[i + 1] : nil
                // The next stage can start: the user pressed Continue (pause) or the mission runs to the end.
                let goesOn = m.autonomy == .runToEnd || next?.continuedAt != nil
                if st[i] == .merged, stage.mergedNoteAt == nil, nextStatus == .notStarted, goesOn {
                    notes.append(BuildNote(missionID: m.id, kind: .merged(stageID: stage.id),
                                           message: mergedMessage(m, stageIndex: i, card: card)))
                } else if stage.checkpointAt == nil, st[i] == .prOpen || st[i] == .merged {
                    if st[i] == .prOpen, card?.agent?.status.isActive == true { continue }
                    // A stage found already merged only needs a checkpoint when the user must press Continue for the next one.
                    if st[i] == .merged, !(m.autonomy == .pauseEachStage && nextStatus == .notStarted) { continue }
                    notes.append(BuildNote(missionID: m.id, kind: .checkpoint(stageID: stage.id),
                                           message: checkpointMessage(m, stageIndex: i, card: card, merged: st[i] == .merged)))
                }
            }
        }
        return notes
    }

    // MARK: Proof from the PR

    /// Pure: the proofs to take from the stages' PR descriptions, by stage id. A stage with no proof gets its PR's Proof
    /// section; one whose proof came from the PR gets the section again when the description changed. Proof the mate
    /// recorded is never replaced. Reads only PR details already fetched (no GitHub calls of its own).
    static func capturedProofs(_ m: Mission, cards: [Card], details: (String) -> PRDetails?) -> [UUID: String] {
        guard m.phase == .build else { return [:] }
        var out: [UUID: String] = [:]
        for stage in m.stages {
            guard !stage.hasProof || stage.proofFromPR, let card = card(for: stage, in: cards) else { continue }
            // The PR the Build card shows first, then the card's other PRs, newest first.
            let prs = card.agent?.pullRequests ?? []
            let shown = pullRequest(of: card)
            let ordered = (shown.map { [$0] } ?? []) + prs.reversed().filter { $0.url != shown?.url }
            guard let text = ordered.compactMap({ details($0.url)?.proofText }).first(where: { !$0.isEmpty }),
                  text != stage.proof else { continue }
            out[stage.id] = text
        }
        return out
    }

    // MARK: Messages to the mate

    /// The proof line of a note to the mate: recorded, taken from the PR, or record it now.
    private static func proofLine(_ stage: MissionStage, tag: String) -> String {
        stage.proofFromPR
            ? "Its proof was taken from the PR description. "
            : stage.hasProof
            ? "Its proof is recorded. "
            : "No proof is recorded for \(tag) yet: record it now with `clawban_stage_proof` (stage \(tag): the steps run in the "
                + "running app, what was seen, and a screenshot path; ask its agent if you don't have them). The user sees it missing "
                + "on the Build card. "
    }

    /// A stage's PR is up (or merged): record proof if it's missing, then stop or wait, by the mission's autonomy. The next
    /// stage builds on this one, so it never starts before this PR has merged.
    static func checkpointMessage(_ m: Mission, stageIndex i: Int, card: Card?, merged: Bool) -> String {
        let tag = Mission.stageTag(i), stage = m.stages[i]
        let pr = pullRequest(of: card)
        var s = "[Clawban] Mission \"\(m.title)\": \(tag) \"\(stage.title)\" "
        if let pr { s += "has PR #\(pr.number) \(merged ? "merged" : "up") (\(pr.url)). " } else { s += merged ? "is merged. " : "has its PR up. " }
        s += proofLine(stage, tag: tag)
        let next = i + 1 < m.stages.count ? Mission.stageTag(i + 1) : nil
        switch (m.autonomy, next) {
        case (.pauseEachStage, let next?):
            s += "Autonomy is pause after each stage: STOP here and tell the user \(tag) is ready for them"
                + (merged ? "" : " to review and merge")
                + ". Don't start \(next) until they press Continue (you'll get a [Clawban] message)."
        case (.runToEnd, let next?):
            s += "Autonomy is run to the end: tell the user \(tag)'s PR is ready for them to merge. \(next) builds on \(tag), so "
                + "don't start it yet; Clawban tells you when \(tag) is merged."
        default:
            s += "That is the last stage: tell the user it is ready for them to merge. The closing checks start once every stage is merged."
        }
        return s + " Never merge; merging is the user's call."
    }

    /// Run to the end (or Continue already pressed): a stage merged, so the next one can start.
    static func mergedMessage(_ m: Mission, stageIndex i: Int, card: Card?) -> String {
        let tag = Mission.stageTag(i), next = Mission.stageTag(i + 1), stage = m.stages[i]
        var s = "[Clawban] Mission \"\(m.title)\": \(tag) \"\(stage.title)\" is merged. "
        if !stage.hasProof { s += proofLine(stage, tag: tag) }
        s += "Start \(next) \"\(m.stages[i + 1].title)\"'s agent now with `clawban_start_agent`"
        s += m.stages[i + 1].cardID.map { " (card \($0.uuidString)). " } ?? ". "
        s += "It must show the change working in the running app before its PR and put that in the PR's `## Proof` section, which "
            + "Clawban records; if it doesn't, record it with `clawban_stage_proof`. Clawban tells you when its PR is up. Never merge."
        return s
    }

    /// The user pressed Continue: start the next stage, but only once the one before it has merged.
    static func continueMessage(_ m: Mission, stageIndex i: Int, cardID: UUID?, previousMerged: Bool) -> String {
        let tag = Mission.stageTag(i), prev = Mission.stageTag(i - 1)
        var s = "[Clawban] The user pressed Continue on mission \"\(m.title)\" for \(tag) \"\(m.stages[i].title)\". "
        let start = "`clawban_start_agent`" + (cardID.map { " (card \($0.uuidString))" } ?? "")
        if previousMerged {
            s += "\(prev) is merged: start \(tag)'s agent now with \(start). "
        } else {
            s += "\(tag) builds on \(prev), and \(prev)'s PR hasn't merged yet. Start \(tag)'s agent with \(start) only after \(prev) "
                + "has merged. Until then tell the user \(tag) is waiting on that merge (merging is their call). Clawban tells you once "
                + "\(prev) merges. "
        }
        s += "Show the change working in the running app before its PR, in the PR's `## Proof` section (Clawban records it; if it "
            + "isn't there, record it with `clawban_stage_proof`). Never merge."
        return s
    }

    /// Every stage merged: the mission moves to Checks, and Clawban asks `runner` (the minion, else the mate) for the sweeps.
    static func allMergedMessage(_ m: Mission, runner: String = "mate") -> String {
        "[Clawban] Every stage of mission \"\(m.title)\" is merged; it moves to Checks. Clawban has asked the \(runner) "
            + (runner == "mate" ? "(you) " : "")
            + "to run the closing checks: " + closingChecks.joined(separator: " and ").lowercased()
            + " (they are checks, not PRs; don't open cards or PRs for them yourself). "
            + "Tell the user the build is merged and the checks are running."
    }

    // MARK: Closing checks

    /// What each sweep means, as the thread that runs it reads it.
    static func sweepMeaning(_ kind: MissionCheckKind) -> String {
        switch kind {
        case .performance:
            "Performance sweep (`performance`): look at the mission's merged PRs for regressions (main-thread work, extra "
                + "redraws, repeated network or disk work, unbounded lists, memory), and measure in the running app where you can; "
                + "report numbers when you have them."
        case .bugs:
            "Bug sweep (`bugs`): read every merged PR's diff together for bugs, edge cases and error paths, and for how the "
                + "stages fit together; run the tests."
        }
    }

    /// One line per stage for the sweeps: its card, its PR and its recorded proof.
    static func stageLines(_ m: Mission, cards: [Card], proofLimit: Int = 300) -> [String] {
        m.stages.enumerated().map { i, st in
            let card = card(for: st, in: cards)
            var s = "\(Mission.stageTag(i)) \"\(st.title)\""
            if let id = st.cardID { s += " (card \(id.uuidString))" }
            if let pr = pullRequest(of: card) { s += ", PR #\(pr.number) \(pr.url)" } else { s += ", no PR recorded" }
            s += st.hasProof
                ? (st.proofFromPR ? ", proof (from PR): " : ", proof: ") + String((st.proof ?? "").prefix(proofLimit))
                : ", no proof recorded"
            return s
        }
    }

    /// Asks the minion (else the mate) to run both closing checks, reading the build cold.
    static func checkRequest(_ m: Mission, cards: [Card], toMinion: Bool) -> String {
        var s = "[Clawban] Run the closing checks for mission \"\(m.title)\" (id \(m.id.uuidString)). Every stage is merged. "
        s += toMinion
            ? "You didn't build it, so read it with fresh eyes, as a reviewer looking for what the build got wrong. "
            : "This board has no minion, so run them yourself, rereading the build cold as a reviewer would. "
        s += "Goal: \(m.goal)."
        if !m.decisions.isEmpty {
            s += " The user's decisions (binding): " + m.decisions.map { "\($0.tag) \($0.answer)" }.joined(separator: "; ") + "."
        }
        s += " Stages: " + stageLines(m, cards: cards).joined(separator: " | ") + "."
        s += " The checks: " + MissionCheckKind.allCases.map { sweepMeaning($0) }.joined(separator: " ")
        s += " Call `clawban_check_result` with only `mission` to read every stage, PR, proof and decision again. Then call it once "
            + "per check with `check` (performance or bugs), `result` (pass or fail), a one-line `summary`, and `findings` (each one "
            + "sentence, naming the stage and the file or number). Fail only for something that should be fixed before the mission "
            + "is called done. These are checks, not PRs: don't change code, and never open, merge or push anything. The user sees "
            + "each result on the mission's Checks card."
        return s
    }

    private static func resultLine(_ c: MissionCheck) -> String {
        let word = c.state == .passed ? "PASS" : c.state == .failed ? "FAIL" : "not reported yet"
        return "\(c.kind.label) \(word)" + (c.summary.isEmpty ? "" : ": " + c.summary)
    }

    /// Tells the mate what a sweep found (when the minion ran it).
    static func checkResultMessage(_ m: Mission, _ c: MissionCheck) -> String {
        var s = "[Clawban] The \(c.by ?? "minion") ran the \(c.kind.label.lowercased()) for mission \"\(m.title)\": "
            + (c.state == .passed ? "PASS" : "FAIL") + ". \(c.summary)"
        if !c.findings.isEmpty { s += " Findings: " + c.findings.joined(separator: " | ") }
        if c.state == .failed {
            s += " Tell the user what it found and propose fixes. Fixes are new cards: make them with `clawban_add_cards` and attach "
                + "them with `clawban_update_mission` add_cards; start their agents only once the user agrees. Never merge. "
                + "When the fix PRs have merged the user presses Run checks again; the mission is done only when both checks pass "
                + "or the user finishes it."
        } else if let other = MissionCheckKind.allCases.first(where: { $0 != c.kind }).flatMap({ m.check($0) }), other.state != .passed {
            s += " " + resultLine(other) + "."
        }
        return s
    }

    /// Both checks passed: the mission is done. The mate says so in the chat, so the user sees it before the tab goes away.
    static func doneMessage(_ m: Mission) -> String {
        "[Clawban] Mission \"\(m.title)\" is done: both closing checks passed. "
            + m.checks.map { resultLine($0) + "." }.joined(separator: " ")
            + " Its tab closes. Tell the user in the chat now that the mission is done, in a sentence or two, with what each check found."
            + " Don't start anything more for it."
    }

    /// The user pressed Finish anyway with a check failed or unfinished.
    static func finishedAnywayMessage(_ m: Mission) -> String {
        var s = "[Clawban] The user pressed Finish anyway on mission \"\(m.title)\": it is done, though not every check passed. "
            + m.checks.map { resultLine($0) + "." }.joined(separator: " ")
        let open = m.checks.filter { $0.state != .passed }.flatMap(\.findings)
        if !open.isEmpty { s += " Left open: " + open.joined(separator: " | ") + "." }
        return s + " Its tab closes. Confirm to the user in the chat that it is closed and what was left open. "
            + "Don't add cards or run the checks again unless they ask."
    }

    /// The user pressed Run checks again.
    static func rerunMessage(_ m: Mission, runner: String) -> String {
        "[Clawban] The user pressed Run checks again on mission \"\(m.title)\" (after fixes). Clawban has asked the \(runner) "
            + (runner == "mate" ? "(you) " : "") + "to run both checks again from the start; earlier results are cleared. "
            + "Tell the user they are running."
    }

    /// Tells the mate the user turned a proposal into a plan.
    static func startedMessage(_ m: Mission) -> String {
        "[Clawban] The user started planning mission \"\(m.title)\" (\(m.goal)). Autonomy: \(m.autonomy.label.lowercased()). "
            + "You are in the Plan phase: don't create cards or start agents for it yet. Ask one decision at a time with "
            + "`clawban_mission_ask`, and keep what you assume in `clawban_update_mission` agent_defaults. When the decisions are in, submit "
            + "the plan as stages with `clawban_submit_plan`; the cards are made only when the user approves it."
    }

    /// The user asked for the mission's canvas (it has none yet).
    static func canvasRequest(_ m: Mission) -> String {
        "[Clawban] The user asked for a canvas for mission \"\(m.title)\" (id \(m.id.uuidString)). Publish it with "
            + "`clawban_canvas_publish` {mission: \"\(m.id.uuidString)\", title, description, html}: the goal in one line, a "
            + "diagram of the stages and how they connect, the decisions so far, what's assumed, and where each stage "
            + "stands. Keep it current from now on, and reply in one line."
    }

    static func declinedMessage(_ m: Mission) -> String {
        "[Clawban] The user said not now to mission \"\(m.title)\". Drop it; don't propose it again unless they ask."
    }

    static func answerMessage(_ m: Mission, _ d: MissionDecision) -> String {
        "[Clawban] Decision \(d.tag) on mission \"\(m.title)\" (the user's words): \(d.question) -> \(d.answer)"
    }

    /// The stages as the mate and the reviewer read them.
    static func stageList(_ m: Mission) -> String {
        m.stages.enumerated().map { i, st in "\(Mission.stageTag(i)) \(st.title)" }.joined(separator: "; ")
    }

    /// Asks the minion for the vet pass. It reads the plan cold: it didn't write it.
    static func vetRequest(_ m: Mission) -> String {
        var s = "[Clawban] Vet the plan for mission \"\(m.title)\" before the user approves it. You didn't write it, so read it "
            + "cold, as a reviewer looking for what would make the build go wrong. Goal: \(m.goal)."
        if let plan = m.plan, !plan.isEmpty { s += " Plan: \(plan)" }
        if !m.decisions.isEmpty {
            s += " The user's decisions (binding): " + m.decisions.map { "\($0.tag) \($0.answer)" }.joined(separator: "; ") + "."
        }
        if !m.agentDefaults.isEmpty { s += " Assumed, not decided: " + m.agentDefaults.joined(separator: "; ") + "." }
        s += " Stages (one card and one PR each): " + stageList(m) + "."
        s += " Read every stage's brief by calling `clawban_review_plan` with only `mission`. Check product fit "
            + "(does it reach the goal), architecture (order, what each stage depends on, two stages writing the same files), "
            + "design, developer experience, and security. Then call `clawban_review_plan` once with verdict pass, "
            + "needs_work or blocked, a one-line summary, and findings (each one sentence, naming the stage). "
            + "blocked is for a plan that would build the wrong thing or break something; don't edit the plan yourself."
        return s
    }

    /// Tells the mate what the reviewer found.
    static func reviewMessage(_ m: Mission, _ r: MissionReview) -> String {
        var s = "[Clawban] The \(r.by) vetted the plan for \"\(m.title)\": \(r.verdict.label). \(r.summary)"
        if !r.findings.isEmpty { s += " Findings: " + r.findings.joined(separator: " | ") }
        s += r.verdict == .pass
            ? " The user sees it on the approve card."
            : " The user sees it on the approve card. Fix what you agree with and resubmit with `clawban_submit_plan`, "
                + "or tell the user why you'd keep it."
        return s
    }

    /// Tells the mate the plan is approved and the cards exist.
    static func approvedMessage(_ m: Mission, cards: [Card]) -> String {
        let list = zip(m.stages.indices, cards).map { i, c in "\(Mission.stageTag(i)) \"\(c.title)\" (card \(c.id.uuidString))" }
        var s = "[Clawban] The user approved the plan for mission \"\(m.title)\". Its cards now exist: "
            + list.joined(separator: "; ") + ". Build phase: one PR per card, in order. "
            + "Each card's agent must show the change working in the running app before it opens its PR; green tests alone don't count. "
            + "The agent puts what was shown in its PR description under `## Proof` and Clawban records it for the stage; when a PR "
            + "has none, record it with `clawban_stage_proof`. Clawban tells you when each stage's PR is up. "
        s += m.autonomy == .pauseEachStage
            ? "Autonomy is pause after each stage: start S1's agent with `clawban_start_agent`, and when its PR is up, stop and "
                + "tell the user before starting the next."
            : "Autonomy is run to the end: start each stage's agent as the one before it opens its PR."
        s += " Never merge; merging is the user's call. If the build shows the plan is wrong (not a style or error-path issue), "
            + "stop that card and ask the user the new decision with `clawban_mission_ask`."
        return s
    }

    static func keepPlanningMessage(_ m: Mission, note: String?) -> String {
        var s = "[Clawban] The user wants to keep planning mission \"\(m.title)\" instead of approving it. It's back in Plan; "
            + "no cards were made."
        if let note, !note.isEmpty { s += " They said: \(note)" } else { s += " Ask them what's missing, one decision at a time." }
        return s + " Resubmit with `clawban_submit_plan` when it's ready."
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

extension AppStore {
    /// Takes proof from the PR descriptions of `boardID`'s missions in Build (`Missions.capturedProofs`). Returns how many
    /// stages changed; nothing is written when none did.
    @discardableResult
    func captureStageProofs(boardID: UUID, details: (String) -> PRDetails?, now: Date = .now) -> Int {
        guard let b = board(boardID) else { return 0 }
        let cards = cards(in: boardID)
        var found: [UUID: [UUID: String]] = [:]
        for m in b.allMissions where m.phase == .build {
            let p = Missions.capturedProofs(m, cards: cards, details: details)
            if !p.isEmpty { found[m.id] = p }
        }
        guard !found.isEmpty else { return 0 }
        var changed = 0
        updateMissions(boardID: boardID) { list in
            for k in list.indices {
                guard let proofs = found[list[k].id] else { continue }
                for i in list[k].stages.indices {
                    let st = list[k].stages[i]
                    // Checked again: the mate may have recorded proof since.
                    guard let text = proofs[st.id], !st.hasProof || st.proofFromPR else { continue }
                    list[k].stages[i].proof = text
                    list[k].stages[i].provedAt = now
                    list[k].stages[i].proofSource = MissionStage.fromPR
                    changed += 1
                }
                list[k].updatedAt = now
            }
        }
        return changed
    }

    /// The user pressed Continue: marks the stage and returns the message for the mate, or nil when nothing can continue.
    @discardableResult
    func continueMission(_ missionID: UUID, boardID: UUID) -> String? {
        guard let b = board(boardID), let m = b.allMissions.first(where: { $0.id == missionID }),
              let i = Missions.continuable(m, cards: cards(in: boardID), board: b), m.stages[i].continuedAt == nil else { return nil }
        updateMissions(boardID: boardID) { list in
            guard let k = list.firstIndex(where: { $0.id == missionID }), i < list[k].stages.count else { return }
            list[k].stages[i].continuedAt = .now
            list[k].updatedAt = .now
        }
        let st = Missions.statuses(of: m, cards: cards(in: boardID), board: b)
        return Missions.continueMessage(m, stageIndex: i, cardID: m.stages[i].cardID, previousMerged: st[i - 1] == .merged)
    }

    /// The user approved `missionID`'s plan: one card per stage, in the board's first open column, linked to the
    /// mission, and the mission moves to Build. Returns the mission and its new cards, or nil when it can't be approved.
    @discardableResult
    func approveMission(_ missionID: UUID, boardID: UUID) -> (mission: Mission, cards: [Card])? {
        guard let b = board(boardID), let m = b.allMissions.first(where: { $0.id == missionID }), m.canApprove,
              let column = b.column(for: .todo) ?? b.column(for: .backlog) ?? b.columns.first(where: { !$0.hidden })
        else { return nil }
        var made: [Card] = []
        var stages = m.stages
        for i in stages.indices {
            guard var card = addCard(title: stages[i].title, boardID: boardID, columnID: column.id, notes: stages[i].brief) else { continue }
            card.missionID = m.id
            updateCard(card)
            stages[i].cardID = card.id
            made.append(self.card(card.id) ?? card)
        }
        guard made.count == stages.count else { return nil }
        var approved = m
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }) else { return }
            list[i].stages = stages
            list[i].phase = .build
            list[i].updatedAt = .now
            approved = list[i]
        }
        setLiveMission(missionID, boardID: boardID)
        return (approved, made)
    }

    /// The user sent the plan back: the mission returns to Plan, keeping its stages for the mate to revise.
    @discardableResult
    func keepPlanning(_ missionID: UUID, boardID: UUID) -> Mission? {
        var back: Mission?
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }), list[i].phase == .approve else { return }
            list[i].phase = .planning
            list[i].review = nil
            list[i].reviewRequestedAt = nil
            list[i].updatedAt = .now
            back = list[i]
        }
        return back
    }

    /// The mission reached Checks: both checks wait to be asked for. (The monitor sends the request.)
    func startChecks(_ missionID: UUID, boardID: UUID) {
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }) else { return }
            list[i].phase = .checks
            list[i].checks = MissionCheckKind.allCases.map { MissionCheck(kind: $0) }
            list[i].checkRequestedAt = nil
            list[i].updatedAt = .now
        }
    }

    /// The user pressed Run checks again: both checks restart and the request goes out again. Only in Checks.
    @discardableResult
    func rerunChecks(_ missionID: UUID, boardID: UUID) -> Mission? {
        var out: Mission?
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }), list[i].phase == .checks else { return }
            list[i].checks = MissionCheckKind.allCases.map { MissionCheck(kind: $0) }
            list[i].checkRequestedAt = nil
            list[i].updatedAt = .now
            out = list[i]
        }
        return out
    }

    /// Records one check's result. When both have passed the mission is done. Returns the mission and whether it just finished,
    /// or nil when it isn't in Checks.
    @discardableResult
    func recordCheck(_ missionID: UUID, boardID: UUID, _ result: MissionCheck) -> (mission: Mission, finished: Bool)? {
        var out: (Mission, Bool)?
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }), list[i].phase == .checks else { return }
            list[i].ensureChecks()
            if let k = list[i].checks.firstIndex(where: { $0.kind == result.kind }) { list[i].checks[k] = result }
            let finished = list[i].allChecksPassed
            if finished { list[i].phase = .done }
            list[i].updatedAt = .now
            out = (list[i], finished)
        }
        return out
    }

    /// The user pressed Finish anyway: done, with a check failed or unfinished. Only in Checks.
    @discardableResult
    func finishAnyway(_ missionID: UUID, boardID: UUID) -> Mission? {
        var out: Mission?
        updateMissions(boardID: boardID) { list in
            guard let i = list.firstIndex(where: { $0.id == missionID }), list[i].canFinishAnyway else { return }
            list[i].phase = .done
            list[i].updatedAt = .now
            out = list[i]
        }
        return out
    }
}
