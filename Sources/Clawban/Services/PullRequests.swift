import Foundation
import Observation
import os

// MARK: Model

/// A PR's check runs and status contexts folded into one state.
enum PRChecks: String, Codable, Sendable {
    case passing, failing, pending, none
}

/// GitHub's `reviewDecision`.
enum PRReview: String, Codable, Sendable {
    case approved, changesRequested = "changes_requested", reviewRequired = "review_required", none
}

/// GitHub's `mergeable`: whether the PR merges cleanly into its base. GitHub computes it lazily, so a fresh push often
/// reads `unknown` for a moment.
enum PRMergeable: String, Codable, Sendable {
    case mergeable, conflicting, unknown
}

/// What the UI shows for one PR: GitHub's state when `gh` told us, otherwise T3's.
enum PRState: String, Sendable {
    case open, draft, merged, closed, unknown

    /// Still in flight: open, draft, or a state T3 didn't report.
    var isLive: Bool { self == .open || self == .draft || self == .unknown }
}

/// Extra PR data from GitHub (see `PRQuery`). Kept in `PullRequestCache` by URL, never in store.json.
struct PRDetails: Codable, Hashable, Sendable {
    var url: String
    var number: Int
    var title: String
    /// open, merged or closed (lowercased).
    var state: String
    var isDraft: Bool
    var review: PRReview
    var checks: PRChecks
    var additions: Int?
    var deletions: Int?
    var headRefName: String?
    var mergedAt: Date?
    /// In GitHub's merge queue.
    var inMergeQueue = false
    /// 1-based place in the queue, when GitHub reports one.
    var queuePosition: Int?
    /// Auto-merge is enabled: it merges once checks and reviews pass.
    var autoMerge = false
    /// Whether it merges cleanly (`unknown` until GitHub has worked it out).
    var mergeable: PRMergeable = .unknown
    /// The PR description's Proof section (`PRProof.extract`), parsed when the details are read; the rest of the body
    /// isn't kept. nil when it has none. Optional so details saved without it decode.
    var proofText: String?
}

/// The proof an agent wrote in its PR description: the text of the first section headed Proof, Proof of work,
/// Verification, Verified or Screenshots (any level, any case), up to the next heading of the same or a higher level.
/// Links to screenshots and videos are kept as written. It is the agent's own claim, trusted as much as the mate's.
enum PRProof {
    static let headings: Set<String> = ["proof", "proof of work", "verification", "verified", "screenshots"]
    /// Most characters kept.
    static let limit = 1500

    static func extract(body: String?) -> String? {
        guard let body, !body.isEmpty else { return nil }
        let text = stripComments(body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
        var fence: String?
        var level: Int?
        var section: [String] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let f = fenceMarker(trimmed) {
                if fence == nil { fence = f } else if trimmed.hasPrefix(fence!) { fence = nil }
                if level != nil { section.append(line) }
                continue
            }
            if fence == nil, let h = heading(line) {
                if let open = level {
                    guard h.level > open else {
                        if let out = finish(section) { return out }
                        level = nil
                        section = []
                        if headings.contains(h.title) { level = h.level }
                        continue
                    }
                } else if headings.contains(h.title) {
                    level = h.level
                    continue
                }
            }
            if level != nil { section.append(line) }
        }
        return level != nil ? finish(section) : nil
    }

    /// The section's text, trimmed and capped; nil when there's nothing in it.
    private static func finish(_ lines: [String]) -> String? {
        let s = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        guard s.count > limit else { return s }
        return String(s.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// An ATX heading (`## Proof`, `### Proof:`, `# **Verification**`): its level and its title, lowercased and bare.
    static func heading(_ line: String) -> (level: Int, title: String)? {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return nil }
        let rest = line.dropFirst(indent)
        let hashes = rest.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let after = rest.dropFirst(hashes)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        var title = after.trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("#") { title.removeLast() }
        title = title.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*_:`")))
        return (hashes, title.lowercased())
    }

    /// "```" or "~~~" (three or more) when `line` opens or closes a code fence.
    private static func fenceMarker(_ line: String) -> String? {
        for c in ["`", "~"] where line.hasPrefix(c + c + c) {
            return String(line.prefix { String($0) == c })
        }
        return nil
    }

    /// Drops `<!-- ... -->` (a PR template's hints aren't proof).
    private static func stripComments(_ s: String) -> String {
        s.replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
    }
}

/// The color a card's PR stage takes for all its PRs together.
enum PRAggregate: Sendable {
    case none, failing, merged, open, draft, closed
}

enum PRFilter: String, CaseIterable, Identifiable, Sendable {
    case open = "Open", needsReview = "Needs review", failing = "Failing", merged = "Merged", all = "All"
    var id: String { rawValue }
}

/// One PR on the board, with the card it belongs to.
struct PRItem: Identifiable, Hashable, Sendable {
    var cardID: UUID
    var ref: PullRequestRef
    var details: PRDetails?
    var id: String { "\(cardID.uuidString)|\(ref.url)" }
}

struct PRGroup: Identifiable, Hashable, Sendable {
    var cardID: UUID
    var items: [PRItem]
    var id: UUID { cardID }
}

// MARK: Pure logic

enum PRLogic {
    /// "#25120": built from a String so no locale grouping separator sneaks in ("#25,120").
    static func numberLabel(_ number: Int) -> String { "#" + String(number) }

    /// "#25120 · title · open" for a menu row.
    static func menuTitle(_ pr: PullRequestRef, title: String?) -> String {
        [numberLabel(pr.number), title.flatMap { $0.isEmpty ? nil : $0 }, pr.state ?? "open"].compactMap { $0 }.joined(separator: " · ")
    }

    /// The card's one-line PR status from T3's PR states: "PR #1 open", "Merged · PR #1", "2 PRs open",
    /// "1 open · 1 merged". nil when no PR is open or merged.
    static func statusSummary(_ prs: [PullRequestRef]) -> (text: String, anyOpen: Bool)? {
        let open = prs.filter { $0.state == "open" }
        let merged = prs.filter { $0.state == "merged" }
        switch (open.count, merged.count) {
        case (0, 0): return nil
        case (0, 1): return ("Merged · PR " + numberLabel(merged[0].number), false)
        case (1, 0): return ("PR " + numberLabel(open[0].number) + " open", true)
        case (let o, 0): return ("\(o) PRs open", true)
        case (0, let m): return ("\(m) PRs merged", false)
        case (let o, let m): return ("\(o) open · \(m) merged", true)
        }
    }

    /// The card's line about its PRs: how many, then what gh says that matters, e.g. "3 PRs open, 1 merged, 1 failing".
    static func cardLine(_ prs: [(PullRequestRef, PRDetails?)]) -> String {
        guard let summary = statusSummary(prs.map(\.0)) else { return prs.count == 1 ? "PR" : "\(prs.count) PRs" }
        guard summary.anyOpen else { return summary.text }
        let merged = prs.filter { $0.0.state == "merged" }.count
        let open = prs.filter { $0.0.state == "open" }.count
        var out = merged == 0 ? [summary.text] : ["\(open) PR\(open == 1 ? "" : "s") open", "\(merged) merged"]
        let failing = prs.filter { isFailing($0.0, $0.1) }.count
        if failing > 0 { out.append(prs.count == 1 ? "checks failing" : "\(failing) failing") }
        for b in badges(prs) {
            switch b {
            case .approved(let n): out.append(n > 1 ? "\(n) approved" : prs.count > 1 ? "1 approved" : "approved")
            case .changesRequested: out.append("changes requested")
            case .queued(let pos, _): out.append("in merge queue" + (pos.map { " #\($0)" } ?? ""))
            case .autoMerge: out.append("auto-merge on")
            }
        }
        return out.joined(separator: ", ")
    }

    /// (owner, repo, number) from "https://github.com/o/r/pull/1".
    static func repoParts(_ url: String) -> (String, String, Int)? {
        let parts = (URL(string: url)?.pathComponents ?? []).filter { $0 != "/" }
        guard parts.count >= 4, parts[2] == "pull", let n = Int(parts[3]) else { return nil }
        return (parts[0], parts[1], n)
    }

    /// What a card shows for its PRs' approval and queue state, e.g. "Approved", "In merge queue #2".
    enum Badge: Hashable, Sendable {
        case approved(Int), changesRequested(Int), queued(position: Int?, count: Int), autoMerge(Int)
    }

    /// Badges for the open PRs of a card. Several PRs: "2 approved", "1 in queue" by count; one PR: exact.
    static func badges(_ prs: [(PullRequestRef, PRDetails?)]) -> [Badge] {
        let live = prs.filter { state($0.0, $0.1) == .open }.compactMap(\.1)
        var out: [Badge] = []
        let queued = live.filter(\.inMergeQueue)
        if !queued.isEmpty { out.append(.queued(position: queued.count == 1 ? queued[0].queuePosition : nil, count: queued.count)) }
        let approved = live.filter { $0.review == .approved }.count
        if approved > 0 { out.append(.approved(approved)) }
        let changes = live.filter { $0.review == .changesRequested }.count
        if changes > 0 { out.append(.changesRequested(changes)) }
        let auto = live.filter { $0.autoMerge && !$0.inMergeQueue }.count
        if auto > 0 { out.append(.autoMerge(auto)) }
        return out
    }

    static func state(_ ref: PullRequestRef, _ d: PRDetails?) -> PRState {
        switch (d?.state ?? ref.state ?? "").lowercased() {
        case "merged": .merged
        case "closed": .closed
        case "open": d?.isDraft == true ? .draft : .open
        default: .unknown
        }
    }

    static func isFailing(_ ref: PullRequestRef, _ d: PRDetails?) -> Bool {
        state(ref, d).isLive && d?.checks == .failing
    }

    /// Open, not a draft, checks not failing, and nobody has approved it or asked for changes.
    /// Without `gh` every open PR counts.
    static func needsReview(_ ref: PullRequestRef, _ d: PRDetails?) -> Bool {
        guard state(ref, d) == .open, d?.checks != .failing else { return false }
        guard let d else { return true }
        return d.review == .reviewRequired || d.review == .none
    }

    static func aggregate(_ prs: [(PullRequestRef, PRDetails?)]) -> PRAggregate {
        guard !prs.isEmpty else { return .none }
        if prs.contains(where: { isFailing($0.0, $0.1) }) { return .failing }
        let states = prs.map { state($0.0, $0.1) }
        if states.allSatisfy({ $0 == .merged }) { return .merged }
        if states.contains(.open) || states.contains(.unknown) { return .open }
        if states.contains(.draft) { return .draft }
        return states.contains(.merged) ? .merged : .closed
    }

    static func matches(_ item: PRItem, _ filter: PRFilter) -> Bool {
        switch filter {
        case .open: state(item.ref, item.details).isLive
        case .needsReview: needsReview(item.ref, item.details)
        case .failing: isFailing(item.ref, item.details)
        case .merged: state(item.ref, item.details) == .merged
        case .all: true
        }
    }

    /// Failing first, then waiting on review, then the rest of what's open, then drafts, merged and closed.
    static func rank(_ item: PRItem) -> Int {
        let (r, d) = (item.ref, item.details)
        if isFailing(r, d) { return 0 }
        if needsReview(r, d) { return 1 }
        switch state(r, d) {
        case .open: return d?.review == .changesRequested ? 2 : 3
        case .unknown: return 3
        case .draft: return 4
        case .merged: return 5
        case .closed: return 6
        }
    }

    static func sorted(_ items: [PRItem]) -> [PRItem] {
        items.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            if a.element.ref.number != b.element.ref.number { return a.element.ref.number > b.element.ref.number }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Filtered, sorted, and grouped by card. Groups are ordered by their most urgent PR, then by first appearance.
    static func groups(_ items: [PRItem], filter: PRFilter) -> [PRGroup] {
        let kept = sorted(items.filter { matches($0, filter) })
        var order: [UUID] = []
        var byCard: [UUID: [PRItem]] = [:]
        for item in kept {
            if byCard[item.cardID] == nil { order.append(item.cardID) }
            byCard[item.cardID, default: []].append(item)
        }
        // `kept` is sorted by rank, so first appearance already orders groups by their best PR.
        return order.map { PRGroup(cardID: $0, items: byCard[$0] ?? []) }
    }

    static func count(_ items: [PRItem], _ filter: PRFilter) -> Int { items.filter { matches($0, filter) }.count }

    /// Where a card's open PRs stand, for the sidebar's To Review rows: the most urgent live PR (failing, then
    /// waiting on review, then changes requested, then the rest; see `rank`) and how many are live.
    struct ReviewStatus: Equatable, Sendable {
        enum Review: Equatable, Sendable { case approved, changesRequested, pending }
        var number: Int
        /// Live (open, draft or unknown) PRs on the card.
        var liveCount: Int
        /// nil until gh has reported the PR.
        var review: Review?
        var isDraft = false
        var checksFailing = false
        var inMergeQueue = false
        var queuePosition: Int?
        var autoMerge = false

        /// "PR #12 · Approved · In merge queue #2 · +1 more open PR"
        var text: String {
            var parts = ["PR " + PRLogic.numberLabel(number)]
            if isDraft { parts.append("Draft") }
            switch review {
            case .approved?: parts.append("Approved")
            case .changesRequested?: parts.append("Changes requested")
            case .pending?: parts.append("Review pending")
            case nil: break
            }
            if checksFailing { parts.append("Checks failing") }
            if inMergeQueue {
                parts.append(queuePosition.map { "In merge queue #" + String($0) } ?? "In merge queue")
            } else if autoMerge {
                parts.append("Auto-merge")
            }
            if liveCount > 1 { parts.append("+\(liveCount - 1) more open PR" + (liveCount > 2 ? "s" : "")) }
            return parts.joined(separator: " · ")
        }
    }

    static func reviewStatus(_ prs: [(PullRequestRef, PRDetails?)]) -> ReviewStatus? {
        let live = prs.filter { state($0.0, $0.1).isLive }
            .map { PRItem(cardID: UUID(uuid: UUID_NULL), ref: $0.0, details: $0.1) }
        guard let top = sorted(live).first else { return nil }
        let d = top.details
        let review: ReviewStatus.Review? = switch d?.review {
        case .approved?: .approved
        case .changesRequested?: .changesRequested
        case .reviewRequired?, PRReview.none?: .pending
        case nil: nil
        }
        return ReviewStatus(number: top.ref.number, liveCount: live.count, review: review,
                            isDraft: d?.isDraft == true, checksFailing: isFailing(top.ref, d),
                            inMergeQueue: d?.inMergeQueue == true, queuePosition: d?.queuePosition,
                            autoMerge: d?.autoMerge == true)
    }

    /// Open (including drafts) PRs, for badges.
    static func openCount(_ items: [PRItem]) -> Int {
        items.filter { let s = state($0.ref, $0.details); return s == .open || s == .draft }.count
    }
}

// MARK: GraphQL

/// GitHub's GraphQL rate limit, as the batch query reports it.
struct GHRateLimit: Equatable, Sendable {
    var remaining: Int
    var resetAt: Date
}

/// One `gh api graphql` query for many PRs: each PR is an aliased field under its repository, and the query also
/// reads `rateLimit` (free). A batch of up to `batchSize` PRs costs one GraphQL point.
enum PRQuery {
    static let batchSize = 20

    /// GitHub's timestamps (`resetAt`, `mergedAt`). Built once rather than per parsed PR.
    nonisolated(unsafe) private static let iso8601 = ISO8601DateFormatter()

    /// Only what the app shows. The latest commit's check rollup state stands in for the full list of checks.
    /// `body` is read only for its Proof section (`PRProof`); the rest of it isn't kept.
    static let fragment = "fragment F on PullRequest{number url title body state isDraft reviewDecision additions deletions "
        + "headRefName mergedAt mergeable isInMergeQueue mergeQueueEntry{position} autoMergeRequest{enabledAt} "
        + "commits(last:1){nodes{commit{statusCheckRollup{state}}}}}"

    /// Where one PR's node sits in the response: `data[repo][pr]`.
    struct Slot: Hashable, Sendable {
        var repo: String
        var pr: String
    }

    struct Batch: Equatable, Sendable {
        var query: String
        /// PR url to its aliases.
        var slots: [String: Slot]
        /// URLs that aren't GitHub PR links (not queried).
        var invalid: [String]
    }

    struct Result: Equatable, Sendable {
        var details: [String: PRDetails]
        /// Queried but GitHub has no such PR or repository (or no access to it).
        var missing: [String]
        var rateLimit: GHRateLimit?
    }

    static func chunks(_ urls: [String]) -> [[String]] {
        stride(from: 0, to: urls.count, by: batchSize).map { Array(urls[$0..<min($0 + batchSize, urls.count)]) }
    }

    /// Owner and repo names go into the query text, so only GitHub's name characters are allowed.
    static func safeName(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }

    /// The query for `urls`: `r0: repository(owner:,name:){p0: pullRequest(number:){...F} ...}`, one `r` per
    /// repository and one `p` per PR. Repeated URLs are queried once.
    static func build(_ urls: [String]) -> Batch {
        var repos: [String] = []
        var prsByRepo: [String: [(alias: String, number: Int)]] = [:]
        var slots: [String: Slot] = [:]
        var invalid: [String] = []
        for url in urls where slots[url] == nil && !invalid.contains(url) {
            guard let (owner, name, number) = PRLogic.repoParts(url), safeName(owner), safeName(name) else {
                invalid.append(url)
                continue
            }
            let key = owner + "/" + name
            if prsByRepo[key] == nil { repos.append(key) }
            let alias = "p\(slots.count)"
            prsByRepo[key, default: []].append((alias, number))
            slots[url] = Slot(repo: "r\(repos.firstIndex(of: key) ?? 0)", pr: alias)
        }
        var body = "rateLimit{remaining resetAt}"
        for (i, key) in repos.enumerated() {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            let fields = (prsByRepo[key] ?? []).map { "\($0.alias):pullRequest(number:\($0.number)){...F}" }.joined(separator: " ")
            body += " r\(i):repository(owner:\"\(parts[0])\",name:\"\(parts[1])\"){\(fields)}"
        }
        return Batch(query: "query{\(body)}" + fragment, slots: slots, invalid: invalid)
    }

    /// Reads a batch response. `gh` exits non-zero when part of it failed (a deleted PR), but still prints the
    /// data, so callers parse stdout whatever the status. nil when there's no `data` at all.
    static func parse(_ data: Data, batch: Batch) -> Result? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any] else { return nil }
        var out = Result(details: [:], missing: [], rateLimit: nil)
        if let rl = d["rateLimit"] as? [String: Any], let remaining = rl["remaining"] as? Int,
           let reset = (rl["resetAt"] as? String).flatMap({ iso8601.date(from: $0) }) {
            out.rateLimit = GHRateLimit(remaining: remaining, resetAt: reset)
        }
        for (url, slot) in batch.slots.sorted(by: { $0.key < $1.key }) {
            if let node = (d[slot.repo] as? [String: Any])?[slot.pr] as? [String: Any], let pr = details(node) {
                out.details[url] = pr
            } else {
                out.missing.append(url)
            }
        }
        return out
    }

    /// One `pullRequest` node into `PRDetails`.
    static func details(_ o: [String: Any]) -> PRDetails? {
        guard let number = o["number"] as? Int, let url = o["url"] as? String else { return nil }
        let review: PRReview = switch (o["reviewDecision"] as? String ?? "").uppercased() {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "REVIEW_REQUIRED": .reviewRequired
        default: .none
        }
        let commit = (((o["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.last)?["commit"] as? [String: Any]
        let checks: PRChecks = switch ((commit?["statusCheckRollup"] as? [String: Any])?["state"] as? String ?? "").uppercased() {
        case "SUCCESS": .passing
        case "FAILURE", "ERROR": .failing
        case "PENDING", "EXPECTED": .pending
        default: .none
        }
        let mergeable: PRMergeable = switch (o["mergeable"] as? String ?? "").uppercased() {
        case "MERGEABLE": .mergeable
        case "CONFLICTING": .conflicting
        default: .unknown
        }
        let entry = o["mergeQueueEntry"] as? [String: Any]
        let queued = (o["isInMergeQueue"] as? Bool ?? false) || entry != nil
        return PRDetails(url: url, number: number, title: o["title"] as? String ?? "",
                         state: (o["state"] as? String ?? "open").lowercased(), isDraft: o["isDraft"] as? Bool ?? false,
                         review: review, checks: checks,
                         additions: o["additions"] as? Int, deletions: o["deletions"] as? Int,
                         headRefName: o["headRefName"] as? String,
                         mergedAt: (o["mergedAt"] as? String).flatMap { iso8601.date(from: $0) },
                         inMergeQueue: queued, queuePosition: queued ? entry?["position"] as? Int : nil,
                         autoMerge: o["autoMergeRequest"] is [String: Any], mergeable: mergeable,
                         proofText: PRProof.extract(body: o["body"] as? String))
    }

    /// gh's error text for GitHub's primary or secondary rate limit (HTTP 403 or 429 with a rate-limit message).
    static func isRateLimited(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("rate limit") || t.contains("rate_limited") || t.contains("http 429")
    }
}

// MARK: Poll schedule

/// How often each PR is refetched, and when all fetching pauses for the rate limit. Pure, so it's tested without gh.
enum PRPolling {
    /// Something is moving: in the merge queue, checks running, a recent change, or the card's agent at work.
    static let hot: TimeInterval = 60
    static let open: TimeInterval = 3 * 60
    static let draft: TimeInterval = 5 * 60
    static let closed: TimeInterval = 30 * 60
    /// How long a PR stays hot after its details changed.
    static let recentChange: TimeInterval = 10 * 60
    static let failureBackoff: TimeInterval = 5 * 60
    /// A forced refresh still skips PRs fetched this recently.
    static let forceMinAge: TimeInterval = 5
    /// Pause when fewer GraphQL points than this are left in the hour (the budget is shared with T3 and others).
    static let lowRemaining = 200
    /// Pause after a rate-limit error, when GitHub didn't say when the limit resets.
    static let errorPause: TimeInterval = 10 * 60

    /// Seconds between fetches of one PR; nil means never again (merged, and the card's agent isn't working).
    static func interval(_ d: PRDetails?, agentWorking: Bool, changedAt: Date?, now: Date) -> TimeInterval? {
        guard let d else { return hot }
        switch d.state {
        case "merged": return agentWorking ? closed : nil
        case "closed": return closed
        default: break
        }
        if agentWorking { return hot }
        if d.isDraft { return draft }
        if d.inMergeQueue || d.checks == .pending { return hot }
        if let changedAt, now.timeIntervalSince(changedAt) < recentChange { return hot }
        return open
    }

    struct Entry: Sendable {
        var url: String
        var fetchedAt: Date?
        var failedAt: Date?
        var interval: TimeInterval?
    }

    /// The URLs to fetch now. Once anything is due, PRs past half their interval ride along in the same batch
    /// (a batch costs the same for 1 or 20 PRs), which keeps the PRs' schedules lined up.
    static func select(_ entries: [Entry], force: Bool, now: Date) -> [String] {
        var due: [String] = []
        var early: [String] = []
        for e in entries {
            if let f = e.failedAt, now.timeIntervalSince(f) < failureBackoff, !force { continue }
            guard let at = e.fetchedAt else { due.append(e.url); continue }
            guard let interval = e.interval else { continue }
            let age = now.timeIntervalSince(at)
            if force ? age > forceMinAge : age >= interval { due.append(e.url) }
            else if age >= interval / 2 { early.append(e.url) }
        }
        return due.isEmpty ? [] : due + early
    }

    /// When fetching may resume after a response reported `rateLimit`; nil when there's budget left.
    static func pause(after rateLimit: GHRateLimit?, now: Date) -> Date? {
        guard let rateLimit, rateLimit.remaining < lowRemaining else { return nil }
        return max(rateLimit.resetAt, now.addingTimeInterval(60))
    }
}

// MARK: Cache

/// One PR's details. Views read through a box so a refresh only redraws the rows showing that PR.
@MainActor
@Observable
final class PRDetailsBox {
    fileprivate(set) var details: PRDetails?
}

/// gh's output for one command.
struct GHOutput: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
}

/// Runs gh (path, arguments). Injected in tests so they never call the real gh.
typealias GHRunner = @Sendable (String, [String]) async -> GHOutput

/// PR details by URL, from one batched GraphQL query per poll. Each PR is refetched on its own schedule
/// (`PRPolling`), and everything pauses while the GraphQL rate limit is low.
/// Without `gh` (or not signed in) nothing is fetched and the UI uses what T3 reports.
@MainActor
@Observable
final class PullRequestCache {
    enum GH: Equatable { case unknown, missing, signedOut, ready }

    private(set) var gh: GH = .unknown
    private(set) var isRefreshing = false
    /// No PR fetches until then: the rate limit is low or GitHub said it was exceeded.
    private(set) var pausedUntil: Date?

    @ObservationIgnored private var boxes: [String: PRDetailsBox] = [:]
    @ObservationIgnored private var fetchedAt: [String: Date] = [:]
    @ObservationIgnored private var failedAt: [String: Date] = [:]
    /// When a PR's details last changed between two fetches (keeps it on the fast schedule for a while).
    @ObservationIgnored private var changedAt: [String: Date] = [:]
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var activeRefreshes = 0
    @ObservationIgnored private var ghPath: String?
    @ObservationIgnored private var ghCheckedAt: Date?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Fetching is off until `start` (so demo runs and tests never call gh).
    @ObservationIgnored private(set) var isLive = false
    @ObservationIgnored private var urls: () -> [String] = { [] }
    /// PR urls on cards whose agent is working right now.
    @ObservationIgnored private var working: () -> Set<String> = { [] }
    @ObservationIgnored private let runner: GHRunner
    @ObservationIgnored private let injected: Bool
    @ObservationIgnored var clock: () -> Date = { .now }
    /// Called with a PR's previous details (nil the first time we see it) and its new ones, whenever a fetch
    /// changes them. Not called for `seed`.
    @ObservationIgnored var onDetailsChanged: ((_ old: PRDetails?, _ new: PRDetails) -> Void)?
    /// Number of gh GraphQL requests made (tests, logging).
    @ObservationIgnored private(set) var requestCount = 0
    nonisolated private static let log = Logger(subsystem: "Clawban", category: "PullRequests")

    /// `runner` replaces gh (tests); with one, gh is never looked up.
    init(runner: GHRunner? = nil) {
        injected = runner != nil
        self.runner = runner ?? { gh, args in await PullRequestCache.runFull(gh, args, timeout: 30) }
    }

    func box(_ url: String) -> PRDetailsBox {
        if let b = boxes[url] { return b }
        let b = PRDetailsBox()
        boxes[url] = b
        return b
    }

    func details(_ url: String) -> PRDetails? { box(url).details }

    func items(for cards: [Card]) -> [PRItem] {
        cards.flatMap { c in (c.agent?.pullRequests ?? []).map { PRItem(cardID: c.id, ref: $0, details: details($0.url)) } }
    }

    /// The same, from a board summary's PR refs (what the toolbar button reads).
    func items(for refs: [BoardSummary.PRRef]) -> [PRItem] {
        refs.map { PRItem(cardID: $0.cardID, ref: $0.ref, details: details($0.ref.url)) }
    }

    /// Puts details in without fetching (demo data, tests).
    func seed(_ list: [PRDetails]) {
        for d in list { store(d, for: d.url, report: false) }
    }

    private func store(_ d: PRDetails, for url: String, report: Bool = true) {
        let b = box(url)
        let old = b.details
        if let old, old != d { changedAt[url] = clock() }
        if old != d {
            b.details = d
            if report { onDetailsChanged?(old, d) }
        }
        fetchedAt[url] = clock()
        failedAt[url] = nil
    }

    /// Turns fetching on for the PRs `urls` returns, without the poll loop (`start` adds it).
    func activate(urls: @escaping () -> [String], working: @escaping () -> Set<String> = { [] }) {
        self.urls = urls
        self.working = working
        isLive = true
    }

    /// Polls the PRs `urls` returns, every 15 s, fetching the ones whose time has come.
    func start(urls: @escaping () -> [String], working: @escaping () -> Set<String> = { [] }) {
        activate(urls: urls, working: working)
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStale()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func refreshStale() async {
        await refresh(urls(), force: false)
    }

    /// Fetch now (e.g. when a PR list opens). Returns at once if gh isn't usable.
    func refreshAll() {
        Task { await refresh(urls(), force: true) }
    }

    func refresh(_ list: [String], force: Bool) async {
        guard isLive else { return }
        let now = clock()
        if let p = pausedUntil {
            guard now >= p else { return }
            pausedUntil = nil
        }
        let busy = working()
        // In the caller's order (open PRs come first from AgentMonitor), each URL once.
        var seen = Set<String>()
        let ordered = list.filter { seen.insert($0).inserted }
        let entries = ordered.filter { !inFlight.contains($0) }.map { url in
            PRPolling.Entry(url: url, fetchedAt: fetchedAt[url], failedAt: failedAt[url],
                            interval: PRPolling.interval(boxes[url]?.details, agentWorking: busy.contains(url),
                                                         changedAt: changedAt[url], now: now))
        }
        let due = PRPolling.select(entries, force: force, now: now)
        guard !due.isEmpty, let gh = await usableGH() else { return }
        activeRefreshes += 1
        isRefreshing = true
        defer {
            activeRefreshes -= 1
            isRefreshing = activeRefreshes > 0
        }
        // Mark a batch in flight only while it's being fetched, so a caller that needs a few PRs now (the Review
        // picker) isn't stuck behind a long sweep of queued ones, e.g. every PR after launch. A PR another call
        // fetched in the meantime is skipped.
        var remaining = due
        while !remaining.isEmpty, pausedUntil == nil {
            let pending = remaining.filter { !inFlight.contains($0) && (fetchedAt[$0].map { $0 < now } ?? true) }
            guard !pending.isEmpty else { break }
            let chunk = Array(pending.prefix(PRQuery.batchSize))
            remaining = Array(pending.dropFirst(chunk.count))
            inFlight.formUnion(chunk)
            await fetch(chunk, gh: gh)
            inFlight.subtract(chunk)
        }
    }

    /// One GraphQL request for `urls` (at most `PRQuery.batchSize`).
    private func fetch(_ urls: [String], gh: String) async {
        let batch = PRQuery.build(urls)
        for url in batch.invalid { failedAt[url] = clock() }
        guard !batch.slots.isEmpty else { return }
        requestCount += 1
        let out = await runner(gh, ["api", "graphql", "-f", "query=\(batch.query)"])
        let now = clock()
        HangWatchdog.mark("PullRequestCache.fetch (apply)")
        let result = PRQuery.parse(Data(out.stdout.utf8), batch: batch)
        if let rl = result?.rateLimit, let until = PRPolling.pause(after: rl, now: now) {
            pause(until: until, reason: "\(rl.remaining) GraphQL points left")
        }
        guard let result else {
            if PRQuery.isRateLimited(out.stderr + out.stdout) {
                pause(until: now.addingTimeInterval(PRPolling.errorPause), reason: "rate limited")
            } else {
                Self.log.info("gh api graphql failed (\(out.status)): \(out.stderr.prefix(200), privacy: .public)")
                for url in batch.slots.keys { failedAt[url] = now }
            }
            return
        }
        for (url, d) in result.details { store(d, for: url) }
        for url in result.missing { failedAt[url] = now }
    }

    func isPaused(at now: Date? = nil) -> Bool {
        let t = now ?? clock()
        guard let p = pausedUntil else { return false }
        if t >= p {
            pausedUntil = nil
            return false
        }
        return true
    }

    func pause(until: Date, reason: String) {
        if let p = pausedUntil, p >= until { return }
        pausedUntil = until
        Self.log.info("PR fetches paused until \(until, privacy: .public): \(reason, privacy: .public)")
    }

    // MARK: gh

    /// The gh binary when it's installed and signed in. Rechecked every 10 minutes while it isn't, or at once
    /// with `recheck`. Never runs gh before `start` (demo runs and tests).
    func usableGH(recheck: Bool = false) async -> String? {
        guard isLive else { return nil }
        if injected { gh = .ready; return "gh" }
        if gh == .ready, let ghPath { return ghPath }
        if !recheck, let at = ghCheckedAt, Date.now.timeIntervalSince(at) < 600 { return nil }
        ghCheckedAt = .now
        guard let path = await Self.findGH() else { gh = .missing; return nil }
        let (status, _) = await Self.run(path, ["auth", "status"], timeout: 15)
        ghPath = path
        gh = status == 0 ? .ready : .signedOut
        return gh == .ready ? path : nil
    }

    nonisolated static func findGH() async -> String? {
        if let p = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return p
        }
        // GUI apps get a minimal PATH; ask a login shell.
        let (status, out) = await run("/bin/zsh", ["-lc", "command -v gh"], timeout: 10)
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        return status == 0 && path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// Runs a process off the main thread, in `cwd` when given. Returns its exit status and stdout (stderr when
    /// it failed).
    nonisolated static func run(_ exe: String, _ args: [String], cwd: String? = nil,
                                timeout: TimeInterval) async -> (Int32, String) {
        let o = await runFull(exe, args, cwd: cwd, timeout: timeout)
        return (o.status, o.status == 0 ? o.stdout : o.stderr)
    }

    /// Runs a process off the main thread, in `cwd` when given, and returns its status, stdout and stderr.
    nonisolated static func runFull(_ exe: String, _ args: [String], cwd: String? = nil,
                                    timeout: TimeInterval) async -> GHOutput {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
                env["NO_COLOR"] = "1"
                env["GH_PROMPT_DISABLED"] = "1"
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    cont.resume(returning: GHOutput(status: -1, stdout: "", stderr: error.localizedDescription))
                    return
                }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: GHOutput(status: p.terminationStatus, stdout: String(decoding: outData, as: UTF8.self),
                                                stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}

// MARK: MCP

extension ToolRouter {
    /// A PR for MCP output: T3's fields plus gh's title, checks and review state when we have them.
    func pullRequestInfo(_ pr: PullRequestRef) -> [String: Any] {
        var d: [String: Any] = ["number": pr.number, "url": pr.url, "state": pr.state ?? "unknown"]
        guard let x = agents?.prs.details(pr.url) else { return d }
        d["state"] = PRLogic.state(pr, x).rawValue
        d["title"] = x.title
        d["checks"] = x.checks.rawValue
        d["review"] = x.review.rawValue
        if x.inMergeQueue { d["mergeQueue"] = x.queuePosition ?? 0 }
        if x.autoMerge { d["autoMerge"] = true }
        if let a = x.additions, let r = x.deletions { d["additions"] = a; d["deletions"] = r }
        return d
    }

    /// " — title [checks failing, review approved]" when gh details exist, else "".
    func pullRequestSuffix(_ pr: PullRequestRef) -> String {
        guard let x = agents?.prs.details(pr.url) else { return "" }
        return " — \(x.title) [checks \(x.checks.rawValue), review \(x.review.rawValue)\(x.isDraft ? ", draft" : "")]"
    }
}
