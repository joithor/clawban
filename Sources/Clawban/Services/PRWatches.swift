import Foundation

/// A PR a board's mate or minion asked Clawban to watch (`clawban_watch_pr`), card or no card. Clawban polls it with
/// the board's other PRs and messages `threadID` when it changes in a way that matters (`PRWatches.changes`), until
/// it merges or closes. Kept on the board so a restart (or an app update) neither drops it nor repeats what was told.
struct PRWatch: Codable, Hashable, Sendable {
    /// Canonical `https://github.com/owner/repo/pull/N`.
    var url: String
    var number: Int
    /// The mate or minion thread that asked, and that hears about it.
    var threadID: String
    var since: Date
    /// What the watcher promised, in its words ("tell the user when it's ready to merge").
    var why: String?
    /// The state last told to the watcher (or seen when it started watching). nil: nothing known yet.
    var lastReported: PRWatchSnapshot?
}

/// The parts of a PR's GitHub state a watcher hears about. Normalized so GitHub's flapping between "unknown" and
/// "mergeable" isn't a change.
struct PRWatchSnapshot: Codable, Hashable, Sendable {
    /// open, merged or closed.
    var state: String
    var isDraft: Bool
    var review: PRReview
    var checks: PRChecks
    var conflicting: Bool
    var inMergeQueue: Bool

    init(state: String, isDraft: Bool = false, review: PRReview = .none, checks: PRChecks = .none,
         conflicting: Bool = false, inMergeQueue: Bool = false) {
        self.state = state
        self.isDraft = isDraft
        self.review = review
        self.checks = checks
        self.conflicting = conflicting
        self.inMergeQueue = inMergeQueue
    }

    init(_ d: PRDetails) {
        self.init(state: d.state, isDraft: d.isDraft, review: d.review, checks: d.checks,
                  conflicting: d.mergeable == .conflicting, inMergeQueue: d.inMergeQueue)
    }

    var isFinal: Bool { state == "merged" || state == "closed" }

    /// Open, not a draft, approved (or no review required), checks passing (or none), no conflicts, not already
    /// queued: someone can press merge.
    var isReadyToMerge: Bool {
        state == "open" && !isDraft && (review == .approved || review == .none)
            && (checks == .passing || checks == .none) && !conflicting && !inMergeQueue
    }

    /// "open · approved · checks passing · no conflicts"
    var summary: String {
        guard state == "open" else { return state }
        var parts = [isDraft ? "draft" : "open"]
        switch review {
        case .approved: parts.append("approved")
        case .changesRequested: parts.append("changes requested")
        case .reviewRequired: parts.append("review pending")
        case .none: break
        }
        switch checks {
        case .passing: parts.append("checks passing")
        case .failing: parts.append("checks failing")
        case .pending: parts.append("checks running")
        case .none: break
        }
        parts.append(conflicting ? "merge conflicts" : "no conflicts")
        if inMergeQueue { parts.append("in merge queue") }
        return parts.joined(separator: " · ")
    }
}

/// One thing that happened to a watched PR.
enum PRWatchChange: Hashable, Sendable {
    case merged, closed, approved, changesRequested, checksPassing, checksFailing, conflicts, queued, readyToMerge

    var text: String {
        switch self {
        case .merged: "merged"
        case .closed: "closed without merging"
        case .approved: "approved"
        case .changesRequested: "changes requested"
        case .checksPassing: "checks passing"
        case .checksFailing: "checks failing"
        case .conflicts: "merge conflicts"
        case .queued: "entered the merge queue"
        case .readyToMerge: "ready to merge"
        }
    }
}

/// Pure logic for watched PRs: what changed, when to tell, and the message. `AgentMonitor` does the I/O.
enum PRWatches {
    /// A PR's state must hold this long before it is told (merges and closes are told at once): right after a push
    /// GitHub briefly reports only the first checks, all green, before the rest register.
    static let settle: TimeInterval = 90
    /// A message for the mate waits for its chat to go quiet (`InboxActions.isLull`), but no longer than this.
    static let maxHold: TimeInterval = 10 * 60
    /// After a failed send, try again no sooner than this.
    static let retry: TimeInterval = 2 * 60
    /// Watches end on their own after this long.
    static let expiry: TimeInterval = 14 * 24 * 3600
    /// At most this many watches per board.
    static let limit = 30

    /// What the watcher should hear going from `old` (what it was last told; nil when nothing was known) to `new`.
    /// From nothing, only a state worth acting on is told (ready to merge, failing, changes requested, conflicts,
    /// merged, closed); a PR that's simply still waiting isn't news.
    static func changes(from old: PRWatchSnapshot?, to new: PRWatchSnapshot) -> [PRWatchChange] {
        switch new.state {
        case "merged": return old?.state == "merged" ? [] : [.merged]
        case "closed": return old?.state == "closed" ? [] : [.closed]
        case "open": break
        default: return []
        }
        guard let old, old.state == "open" else {
            if new.isReadyToMerge { return [.readyToMerge] }
            var out: [PRWatchChange] = []
            if new.review == .changesRequested { out.append(.changesRequested) }
            if new.checks == .failing { out.append(.checksFailing) }
            if new.conflicting { out.append(.conflicts) }
            if new.inMergeQueue { out.append(.queued) }
            return out
        }
        var out: [PRWatchChange] = []
        if new.review == .approved && old.review != .approved { out.append(.approved) }
        if new.review == .changesRequested && old.review != .changesRequested { out.append(.changesRequested) }
        if new.checks == .passing && old.checks != .passing { out.append(.checksPassing) }
        if new.checks == .failing && old.checks != .failing { out.append(.checksFailing) }
        if new.conflicting && !old.conflicting { out.append(.conflicts) }
        if new.inMergeQueue && !old.inMergeQueue { out.append(.queued) }
        if new.isReadyToMerge && !old.isReadyToMerge { out.append(.readyToMerge) }
        return out
    }

    /// Whether to tell `changes` now. A final state goes at once; anything else once the PR's details have held for
    /// `settle`. A message to the board's mate (the user's chat) also waits for a lull in that chat, so it never lands
    /// mid-conversation, unless it has waited `maxHold` already.
    static func isDue(final: Bool, changedAt: Date?, now: Date, toMate: Bool, lull: Bool) -> Bool {
        let age = changedAt.map { now.timeIntervalSince($0) } ?? .infinity
        if !final && age < settle { return false }
        if toMate && !lull && age < maxHold { return false }
        return true
    }

    /// One line for one watched PR, e.g.
    /// `PR #12 "Fix export" (o/r): approved, checks passing, ready to merge. Now: open · approved · …. <url>`.
    static func line(_ watch: PRWatch, title: String?, changes: [PRWatchChange], now snapshot: PRWatchSnapshot) -> String {
        let repo = PRLogic.repoParts(watch.url).map { " (\($0.0)/\($0.1))" } ?? ""
        let name = "PR #\(watch.number)" + (title.flatMap { $0.isEmpty ? nil : " \"\(MateNotifications.oneLine($0, limit: 80))\"" } ?? "")
        var line = name + repo + ": " + changes.map(\.text).joined(separator: ", ")
        if !snapshot.isFinal { line += ". Now: " + snapshot.summary }
        line += ". " + watch.url
        if let why = watch.why, !why.isEmpty { line += " (you're watching it to: \(MateNotifications.oneLine(why, limit: 160)))" }
        return line
    }

    /// The message for one watcher: its lines, then what to do, which depends on who the thread is.
    static func message(lines: [String], toMate: Bool, anyFinal: Bool) -> String {
        let head = lines.count == 1 ? "[Clawban] Watched PR update: " + lines[0]
                                    : "[Clawban] Watched PR updates:\n" + lines.map { "- " + $0 }.joined(separator: "\n")
        let what = toMate
            ? "You asked Clawban to watch this. If you told the user you'd report back, tell them now in a sentence or "
                + "two (this is fresh from GitHub, so no need to re-check with gh)."
            : "You asked Clawban to watch this: act on it, and if the user needs to know or decide something, put it in "
                + "their Inbox with clawban_tell_mate."
        let tail = anyFinal ? " Clawban has stopped watching what merged or closed."
                            : " Clawban keeps watching until it merges or closes (clawban_watch_pr with stop: true ends it sooner)."
        return head + "\n" + what + tail
    }

    /// `pr` as a canonical PR URL: a GitHub PR link, `owner/repo#N`, or a number with `repo` ("owner/repo"), or a
    /// number that exactly one of `known` (the board's card PRs) has.
    static func canonicalURL(_ pr: String, repo: String?, known: [String]) -> String? {
        let t = pr.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("http"), let (o, r, n) = PRLogic.repoParts(t), URL(string: t)?.host?.lowercased() == "github.com" {
            return url(o, r, n)
        }
        if let hash = t.firstIndex(of: "#"), let n = Int(t[t.index(after: hash)...]) {
            let parts = t[..<hash].split(separator: "/").map(String.init)
            if parts.count == 2 { return url(parts[0], parts[1], n) }
            if parts.isEmpty { return canonicalURL(String(n), repo: repo, known: known) }
            return nil
        }
        guard let n = Int(t), n > 0 else { return nil }
        if let repo = repo?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let parts = repo.split(separator: "/").map(String.init)
            return parts.count == 2 ? url(parts[0], parts[1], n) : nil
        }
        let matches = Set(known.compactMap { u -> String? in
            guard let (o, r, m) = PRLogic.repoParts(u), m == n else { return nil }
            return url(o, r, m)
        })
        return matches.count == 1 ? matches.first : nil
    }

    private static func url(_ owner: String, _ repo: String, _ n: Int) -> String {
        "https://github.com/\(owner)/\(repo)/pull/\(n)"
    }
}
