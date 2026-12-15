import Foundation
import Observation
import os

// MARK: Pure logic

/// Which agent PRs get a board's GitHub labels, and how to read gh's answer.
enum PRLabelLogic {
    /// "security-audit, ai-generated" → ["security-audit", "ai-generated"].
    static func parse(_ input: String) -> [String] { normalize([input]) }

    /// Splits on commas (gh's `--add-label` separator), trims, drops empty entries and duplicates (ignoring
    /// case, as GitHub does), and keeps the first spelling.
    static func normalize(_ labels: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for part in labels.flatMap({ $0.split(separator: ",", omittingEmptySubsequences: true) }) {
            let label = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, seen.insert(label.lowercased()).inserted else { continue }
            out.append(label)
        }
        return out
    }

    static func format(_ labels: [String]) -> String { labels.joined(separator: ", ") }

    /// What a card's PR gets: the board's labels, then the card's own extra ones, without duplicates
    /// (ignoring case; the board's spelling wins).
    static func combined(board: [String], card: [String]?) -> [String] { normalize(board + (card ?? [])) }

    /// What a card's PRs get: its override when set (empty means none), else the board's plus any legacy extras.
    static func effective(board: [String], card: Card) -> [String] {
        card.prLabelOverride.map(normalize) ?? combined(board: board, card: card.prLabels)
    }

    /// The override to store for labels picked from the board's: nil when they're the board's (ignoring case
    /// and order), so the card follows later board changes; else exactly `picked` (empty removes them all).
    static func override(_ picked: [String], board: [String]) -> [String]? {
        let p = normalize(picked)
        return Set(p.map { $0.lowercased() }) == Set(normalize(board).map { $0.lowercased() }) ? nil : p
    }

    /// Board Settings shows "Labels for agent PRs" when agents can open PRs for the board: it hands cards to
    /// T3 or Rex itself, or a card has an agent or its own project, or the board has labels already (so they
    /// can be changed or cleared).
    static func showsSettings(boardUsesT3: Bool, labels: [String], cards: [Card]) -> Bool {
        showsSettings(boardHasAgentWorkspace: boardUsesT3, labels: labels, cards: cards)
    }

    static func showsSettings(boardHasAgentWorkspace: Bool, labels: [String], cards: [Card]) -> Bool {
        boardHasAgentWorkspace || !labels.isEmpty || cards.contains { $0.agent != nil || $0.t3 != nil || $0.rex != nil }
    }

    /// Open or draft, by gh's state when known, else T3's.
    static func isLabelable(_ ref: PullRequestRef, _ details: PRDetails?) -> Bool {
        let s = PRLogic.state(ref, details)
        return s == .open || s == .draft
    }

    /// The card's PRs to label now: in `candidates` (nil means every PR on the card), open or draft, not
    /// labelled before, and only when the card's effective labels aren't empty.
    static func prsToLabel(card: Card, boardLabels: [String], candidates: Set<String>? = nil,
                           details: (String) -> PRDetails? = { _ in nil }) -> [PullRequestRef] {
        guard !effective(board: boardLabels, card: card).isEmpty else { return [] }
        let done = Set(card.labelledPRs ?? [])
        return (card.agent?.pullRequests ?? []).filter { pr in
            (candidates?.contains(pr.url) ?? true) && !done.contains(pr.url) && isLabelable(pr, details(pr.url))
        }
    }

    enum Outcome: Equatable {
        case labelled
        /// GitHub has no label with these names. Not retried.
        case missingLabels([String])
        /// Anything else (network, permissions, rate limit): retried later.
        case failed(String)
    }

    static func outcome(status: Int32, output: String) -> Outcome {
        if status == 0 { return .labelled }
        if let missing = missingLabels(inGHError: output) { return .missingLabels(missing) }
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first ?? ""
        return .failed(line.isEmpty ? "gh exited with status \(status)" : String(line.prefix(200)))
    }

    /// The labels gh couldn't find, from its stderr. `gh pr edit --add-label` says
    /// `could not add label: 'foo' not found` (it stops at the first missing one); other gh commands say
    /// `labels not found: foo, bar`. nil when the error is about something else.
    static func missingLabels(inGHError text: String) -> [String]? {
        guard text.range(of: "label", options: .caseInsensitive) != nil else { return nil }
        var names: [String] = []
        let ns = text as NSString
        if let quoted = try? NSRegularExpression(pattern: #"'([^'\n]+)' not found"#) {
            for m in quoted.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                names.append(ns.substring(with: m.range(at: 1)))
            }
        }
        if let listed = try? NSRegularExpression(pattern: #"labels? not found: ([^\n]+)"#, options: .caseInsensitive) {
            for m in listed.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                names += ns.substring(with: m.range(at: 1)).split(separator: ",").map {
                    $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "'\"")))
                }
            }
        }
        let found = normalize(names)
        return found.isEmpty ? nil : found
    }

    /// "owner/repo" from a GitHub PR URL.
    static func repository(_ url: String) -> String? {
        let parts = URL(string: url)?.pathComponents.filter { $0 != "/" } ?? []
        return parts.count >= 2 ? "\(parts[0])/\(parts[1])" : nil
    }

    /// `cardOnly`: the missing ones that come from the card's own labels rather than the board's.
    static func missingMessage(_ labels: [String], url: String, cardOnly: [String] = []) -> String {
        let repo = repository(url).map { " in \($0)" } ?? ""
        let names = labels.map { "\"\($0)\"" }.joined(separator: ", ")
        var s = "GitHub has no label \(names)\(repo). Create it on GitHub (Clawban doesn't create labels), then use Label existing PRs."
        if !cardOnly.isEmpty {
            s += " \(cardOnly.map { "\"\($0)\"" }.joined(separator: ", ")) comes from a card's own PR labels, not the board's."
        }
        return s
    }
}

// MARK: Labeller

/// Adds a card's PR labels (its override, else the board's `prLabels`) to the PRs its agents open, with `gh pr edit --add-label`. Each PR is labelled
/// once (recorded in `Card.labelledPRs`). Missing labels are reported on the board and not retried; other
/// failures are retried at most every 10 minutes. Does nothing without a signed-in gh, in demo runs and in tests.
@MainActor
final class PRLabeler {
    struct Report {
        var labelled = 0
        var failed = 0
        var missing: [String] = []
        var unavailable: String?
    }

    private let store: AppStore
    private let prs: PullRequestCache
    /// PR url → card, for PRs whose labelling failed and is waiting to be retried.
    private var pending: [String: UUID] = [:]
    private var failedAt: [String: Date] = [:]
    private var inFlight: Set<String> = []
    private static let log = Logger(subsystem: "Clawban", category: "PRLabels")
    static let retryInterval: TimeInterval = 10 * 60

    init(store: AppStore, prs: PullRequestCache) {
        self.store = store
        self.prs = prs
    }

    /// Never in demo runs or tests, and only once PR fetching has started.
    var isAllowed: Bool { !ClawbanApp.isDemo && !ClawbanApp.isTesting && prs.isLive }

    /// Label the PRs that just appeared on a card.
    func labelNew(cardID: UUID, urls: [String]) {
        guard isAllowed, !urls.isEmpty, let card = store.card(cardID), let board = store.board(card.boardID) else { return }
        let todo = PRLabelLogic.prsToLabel(card: card, boardLabels: board.agentPRLabels, candidates: Set(urls),
                                           details: { [prs] in prs.details($0) })
        guard !todo.isEmpty else { return }
        Task { _ = await self.label(todo.map { (cardID, $0.url) }) }
    }

    /// After the card's labels change: label its open PRs that haven't been labelled yet. Labelled ones keep theirs.
    func labelUnlabelled(cardID: UUID) {
        guard let urls = store.card(cardID)?.agent?.pullRequests.map(\.url) else { return }
        labelNew(cardID: cardID, urls: urls)
    }

    /// Retry failed PRs whose last attempt is more than 10 minutes old. Called from the agent poll loop.
    func retryDue() {
        guard isAllowed, !pending.isEmpty else { return }
        let now = Date.now
        let due = pending.filter { url, _ in now.timeIntervalSince(failedAt[url] ?? .distantPast) >= Self.retryInterval }
        guard !due.isEmpty else { return }
        Task { _ = await self.label(due.map { ($0.value, $0.key) }) }
    }

    /// The "Label existing PRs" button: every open or draft PR on the board, labelled before or not.
    func labelExisting(boardID: UUID) async -> Report {
        guard isAllowed else { return Report(unavailable: "Labelling is off in demo mode.") }
        guard let board = store.board(boardID) else { return Report(unavailable: "Add labels first.") }
        let cards = store.cards(in: boardID).filter { !$0.agentPRLabels(on: board).isEmpty }
        guard !cards.isEmpty else { return Report(unavailable: "Add labels first.") }
        let jobs = cards.flatMap { c in
            (c.agent?.pullRequests ?? []).filter { PRLabelLogic.isLabelable($0, prs.details($0.url)) }.map { (c.id, $0.url) }
        }
        return await label(jobs, recheckGH: true)
    }

    private func label(_ jobs: [(cardID: UUID, url: String)], recheckGH: Bool = false) async -> Report {
        var report = Report()
        let jobs = jobs.filter { !inFlight.contains($0.url) }
        guard !jobs.isEmpty else { return report }
        guard let gh = await prs.usableGH(recheck: recheckGH) else {
            report.unavailable = prs.gh == .signedOut ? "gh isn't signed in." : "gh isn't installed."
            return report
        }
        inFlight.formUnion(jobs.map(\.url))
        defer { inFlight.subtract(jobs.map(\.url)) }
        for job in jobs {
            // Read the labels now, so a retry uses the card's and board's current ones.
            guard let card = store.card(job.cardID), let board = store.board(card.boardID) else { pending[job.url] = nil; continue }
            let labels = card.agentPRLabels(on: board)
            guard !labels.isEmpty else { pending[job.url] = nil; continue }
            let (status, out) = await PullRequestCache.run(gh, ["pr", "edit", job.url, "--add-label", labels.joined(separator: ",")],
                                                           timeout: 30)
            switch PRLabelLogic.outcome(status: status, output: out) {
            case .labelled:
                report.labelled += 1
                pending[job.url] = nil
                failedAt[job.url] = nil
                store.markPRLabelled(job.url, cardID: job.cardID)
                store.setPRLabelError(nil, for: board.id)
            case .missingLabels(let names):
                report.failed += 1
                report.missing = PRLabelLogic.normalize(report.missing + names)
                pending[job.url] = nil
                store.setPRLabelError(PRLabelLogic.missingMessage(names, url: job.url, cardOnly: names.filter { n in
                    !board.agentPRLabels.contains { $0.caseInsensitiveCompare(n) == .orderedSame } }), for: board.id)
            case .failed(let message):
                report.failed += 1
                pending[job.url] = job.cardID
                failedAt[job.url] = .now
                Self.log.info("gh pr edit \(job.url, privacy: .public) failed: \(message, privacy: .public)")
            }
        }
        return report
    }
}
