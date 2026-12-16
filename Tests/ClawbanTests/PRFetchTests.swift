import XCTest
@testable import Clawban

/// The batched GraphQL query, the per-PR poll schedule, and the rate-limit pause. gh is never run: the cache gets
/// a fake runner.
final class PRFetchTests: XCTestCase {
    private func url(_ n: Int, repo: String = "demo/trailhead") -> String { "https://github.com/\(repo)/pull/\(n)" }

    private func details(_ n: Int, state: String = "open", draft: Bool = false, checks: PRChecks = .passing) -> PRDetails {
        PRDetails(url: url(n), number: n, title: "PR \(n)", state: state, isDraft: draft, review: .reviewRequired, checks: checks)
    }

    // MARK: Query

    func testBuildGroupsByRepoWithAliases() {
        let b = PRQuery.build([url(1), url(2, repo: "acme/web"), url(3), url(1), "https://example.com/nope", url(4, repo: "evil/x\"){}")])
        XCTAssertEqual(b.slots[url(1)], .init(repo: "r0", pr: "p0"))
        XCTAssertEqual(b.slots[url(2, repo: "acme/web")], .init(repo: "r1", pr: "p1"))
        XCTAssertEqual(b.slots[url(3)], .init(repo: "r0", pr: "p2"))
        XCTAssertEqual(b.slots.count, 3, "a repeated URL is queried once")
        XCTAssertEqual(b.invalid.count, 2, "not a PR link, and a name that would break the query")
        XCTAssertTrue(b.query.hasPrefix("query{rateLimit{remaining resetAt} "))
        XCTAssertTrue(b.query.contains(#"r0:repository(owner:"demo",name:"trailhead"){p0:pullRequest(number:1){...F} p2:pullRequest(number:3){...F}}"#))
        XCTAssertTrue(b.query.contains(#"r1:repository(owner:"acme",name:"web"){p1:pullRequest(number:2){...F}}"#))
        XCTAssertTrue(b.query.hasSuffix(PRQuery.fragment))
        XCTAssertFalse(b.query.lowercased().contains("mutation"))
        XCTAssertTrue(PRQuery.fragment.contains("statusCheckRollup{state}"), "only the rollup state, not every check")
    }

    func testChunks() {
        let urls = (1...45).map { url($0) }
        XCTAssertEqual(PRQuery.chunks(urls).map(\.count), [20, 20, 5])
        XCTAssertEqual(PRQuery.chunks([]).count, 0)
    }

    func testParseBatchWithMissingPRAndRepo() throws {
        let urls = PullRequestTests.fixtureURLs
        let r = try XCTUnwrap(PRQuery.parse(PullRequestTests.fixtureData(), batch: PRQuery.build(urls)))
        XCTAssertEqual(r.details.count, 5)
        XCTAssertEqual(Set(r.missing), [urls[5], urls[6]], "null PR and null repository")
        XCTAssertEqual(r.rateLimit, GHRateLimit(remaining: 4812, resetAt: ISO8601DateFormatter().date(from: "2026-12-07T16:00:00Z")!))
    }

    func testRateLimitErrorText() {
        XCTAssertTrue(PRQuery.isRateLimited("gh: API rate limit exceeded for user ID 1."))
        XCTAssertTrue(PRQuery.isRateLimited("gh: You have exceeded a secondary rate limit. (HTTP 403)"))
        XCTAssertTrue(PRQuery.isRateLimited("HTTP 429: Too Many Requests"))
        XCTAssertFalse(PRQuery.isRateLimited("gh: Could not resolve to a PullRequest with the number of 9."))
    }

    // MARK: Schedule

    func testIntervals() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func interval(_ d: PRDetails?, working: Bool = false, changed: Date? = nil) -> TimeInterval? {
            PRPolling.interval(d, agentWorking: working, changedAt: changed, now: now)
        }
        XCTAssertEqual(interval(nil), PRPolling.hot, "never fetched")
        XCTAssertEqual(interval(details(1)), PRPolling.open)
        XCTAssertEqual(interval(details(1, checks: .pending)), PRPolling.hot)
        var queued = details(1)
        queued.inMergeQueue = true
        XCTAssertEqual(interval(queued), PRPolling.hot)
        XCTAssertEqual(interval(details(1), working: true), PRPolling.hot)
        XCTAssertEqual(interval(details(1), changed: now.addingTimeInterval(-120)), PRPolling.hot)
        XCTAssertEqual(interval(details(1), changed: now.addingTimeInterval(-3600)), PRPolling.open)
        XCTAssertEqual(interval(details(1, draft: true)), PRPolling.draft)
        XCTAssertEqual(interval(details(1, draft: true, checks: .pending)), PRPolling.draft)
        XCTAssertEqual(interval(details(1, draft: true), working: true), PRPolling.hot)
        XCTAssertEqual(interval(details(1, state: "closed")), PRPolling.closed)
        XCTAssertNil(interval(details(1, state: "merged")), "merged and the agent is done: stop")
        XCTAssertEqual(interval(details(1, state: "merged"), working: true), PRPolling.closed)
    }

    func testSelect() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func entry(_ n: Int, age: TimeInterval?, interval: TimeInterval? = 180, failedAgo: TimeInterval? = nil) -> PRPolling.Entry {
            .init(url: url(n), fetchedAt: age.map { now.addingTimeInterval(-$0) }, failedAt: failedAgo.map { now.addingTimeInterval(-$0) },
                  interval: interval)
        }
        // Nothing due: nothing rides along either.
        XCTAssertEqual(PRPolling.select([entry(1, age: 100), entry(2, age: 30)], force: false, now: now), [])
        // One due: those past half their interval join the same batch.
        XCTAssertEqual(PRPolling.select([entry(1, age: 200), entry(2, age: 100), entry(3, age: 30)], force: false, now: now),
                       [url(1), url(2)])
        XCTAssertEqual(PRPolling.select([entry(1, age: nil)], force: false, now: now), [url(1)], "never fetched")
        XCTAssertEqual(PRPolling.select([entry(1, age: 1e6, interval: nil)], force: true, now: now), [], "stopped stays stopped")
        XCTAssertEqual(PRPolling.select([entry(1, age: 1e6, failedAgo: 60)], force: false, now: now), [], "failure backoff")
        XCTAssertEqual(PRPolling.select([entry(1, age: 1e6, failedAgo: 60)], force: true, now: now), [url(1)])
        XCTAssertEqual(PRPolling.select([entry(1, age: 3), entry(2, age: 10)], force: true, now: now), [url(2)],
                       "a forced refresh skips PRs fetched seconds ago")
    }

    func testPauseAfterRateLimit() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let reset = now.addingTimeInterval(1200)
        XCTAssertNil(PRPolling.pause(after: nil, now: now))
        XCTAssertNil(PRPolling.pause(after: GHRateLimit(remaining: 4000, resetAt: reset), now: now))
        XCTAssertEqual(PRPolling.pause(after: GHRateLimit(remaining: 150, resetAt: reset), now: now), reset)
        XCTAssertEqual(PRPolling.pause(after: GHRateLimit(remaining: 0, resetAt: now.addingTimeInterval(-5)), now: now),
                       now.addingTimeInterval(60), "a reset already past still waits a minute")
    }

    // MARK: Cache with a fake gh

    /// Records every gh call and answers with `reply`.
    private final class FakeGH: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = []
        var reply: (String) -> GHOutput
        init(reply: @escaping (String) -> GHOutput) { self.reply = reply }
        var calls: [[String]] { lock.withLock { _calls } }
        lazy var runner: GHRunner = { [unowned self] _, args in
            self.lock.withLock { self._calls.append(args) }
            let query = args.last?.replacingOccurrences(of: "query=", with: "") ?? ""
            return self.lock.withLock { self.reply(query) }
        }
    }

    /// A response with an open PR at every alias the query asks for, and `remaining` points left.
    private static func answer(_ query: String, remaining: Int = 4000, reset: String = "2030-01-01T00:00:00Z") -> GHOutput {
        var repos: [String: [String: Any]] = [:]
        // Repository and PR aliases in query order; each PR belongs to the repository before it.
        let token = try! NSRegularExpression(pattern: #"(r\d+):repository\(owner:"([^"]+)",name:"([^"]+)"\)|(p\d+):pullRequest\(number:(\d+)\)"#)
        let ns = query as NSString
        var current: (alias: String, path: String)?
        for m in token.matches(in: query, range: NSRange(location: 0, length: ns.length)) {
            if m.range(at: 1).location != NSNotFound {
                current = (ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)) + "/" + ns.substring(with: m.range(at: 3)))
                repos[current!.alias] = [:]
            } else if let repo = current {
                let n = Int(ns.substring(with: m.range(at: 5)))!
                repos[repo.alias]![ns.substring(with: m.range(at: 4))] =
                    ["number": n, "url": "https://github.com/\(repo.path)/pull/\(n)", "title": "T\(n)", "state": "OPEN", "isDraft": false]
            }
        }
        var data: [String: Any] = repos
        data["rateLimit"] = ["remaining": remaining, "resetAt": reset]
        let json = try! JSONSerialization.data(withJSONObject: ["data": data])
        return GHOutput(status: 0, stdout: String(decoding: json, as: UTF8.self), stderr: "")
    }

    /// The Review picker asks for its PRs while a long sweep (every PR, after launch) is still queued: they're
    /// fetched at once instead of waiting their turn, and the sweep doesn't fetch them again.
    @MainActor
    func testPickerRefreshIsNotStuckBehindASweep() async {
        let gh = FakeGH { Self.answer($0) }
        let slow: GHRunner = { path, args in
            try? await Task.sleep(for: .milliseconds(300))
            return await gh.runner(path, args)
        }
        let cache = PullRequestCache(runner: slow)
        let urls = (1...60).map { url($0) }
        cache.activate(urls: { urls })
        let sweep = Task { await cache.refreshStale() }
        try? await Task.sleep(for: .milliseconds(50))
        await cache.refresh([url(55)], force: false)
        XCTAssertEqual(cache.details(url(55))?.title, "T55")
        XCTAssertNil(cache.details(url(41)), "The sweep hasn't reached its last batch yet")
        await sweep.value
        XCTAssertEqual(cache.details(url(60))?.title, "T60")
        XCTAssertFalse(cache.isRefreshing)
        XCTAssertEqual(gh.calls.filter { $0.last?.contains("pullRequest(number:55)") == true }.count, 1)
    }

    /// The query asks for the description, and only its Proof section is kept (a mission stage's proof, `PRProof`).
    @MainActor
    func testCacheKeepsTheProofSectionOfTheBody() async {
        let u = url(1)
        let gh = FakeGH { _ in
            let pr: [String: Any] = ["number": 1, "url": u, "title": "T1", "state": "OPEN", "isDraft": false,
                                     "body": "## Summary\nWrites GPX.\n\n## Proof\n1. Exported Trail 4.\n2. It opened.\n"]
            let data: [String: Any] = ["r0": ["p0": pr], "rateLimit": ["remaining": 4000, "resetAt": "2030-01-01T00:00:00Z"]]
            let json = try! JSONSerialization.data(withJSONObject: ["data": data])
            return GHOutput(status: 0, stdout: String(decoding: json, as: UTF8.self), stderr: "")
        }
        let cache = PullRequestCache(runner: gh.runner)
        cache.activate(urls: { [u] })
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 1)
        XCTAssertTrue(gh.calls[0].last?.contains(" body ") == true, "the description is asked for")
        XCTAssertEqual(cache.details(u)?.proofText, "1. Exported Trail 4.\n2. It opened.")
        XCTAssertEqual(cache.details(u)?.title, "T1")
    }

    @MainActor
    func testCacheFetchesManyPRsInOneRequest() async {
        let gh = FakeGH { Self.answer($0) }
        let cache = PullRequestCache(runner: gh.runner)
        let urls = (1...25).map { url($0) } + [url(7, repo: "acme/web")]
        cache.activate(urls: { urls })
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 2, "26 PRs in batches of 20")
        XCTAssertEqual(gh.calls[0].prefix(2), ["api", "graphql"])
        XCTAssertEqual(cache.details(url(25))?.title, "T25")
        XCTAssertEqual(cache.details(url(7, repo: "acme/web"))?.number, 7)

        // Fresh: the next tick fetches nothing.
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 2)
    }

    @MainActor
    func testCacheFollowsSchedule() async {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let gh = FakeGH { Self.answer($0) }
        let cache = PullRequestCache(runner: gh.runner)
        cache.clock = { now }
        let urls = [url(1), url(2)]
        var working: Set<String> = []
        cache.activate(urls: { urls }, working: { working })
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 1)

        now += 90
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 1, "idle open PRs wait 3 minutes")

        working = [url(2)]
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 2, "agent working: 60 s")
        XCTAssertTrue(gh.calls[1].last!.contains("number:2"))
        XCTAssertTrue(gh.calls[1].last!.contains("number:1"), "PR 1 is past half its interval and rides along")

        await cache.refresh(urls, force: true)
        XCTAssertEqual(gh.calls.count, 2, "forced, but fetched seconds ago")
        now += 6
        await cache.refresh(urls, force: true)
        XCTAssertEqual(gh.calls.count, 3, "forced")
    }

    @MainActor
    func testCachePausesWhenRateLimitIsLow() async {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let reset = now.addingTimeInterval(1800)
        let gh = FakeGH { Self.answer($0, remaining: 120, reset: ISO8601DateFormatter().string(from: reset)) }
        let cache = PullRequestCache(runner: gh.runner)
        cache.clock = { now }
        var urls = [url(1)]
        cache.activate(urls: { urls })
        await cache.refreshStale()
        XCTAssertEqual(cache.details(url(1))?.title, "T1", "the data still counts")
        XCTAssertEqual(cache.pausedUntil, reset)

        urls.append(url(2))
        now += 600
        await cache.refresh(urls, force: true)
        XCTAssertEqual(gh.calls.count, 1, "paused, even when forced")

        gh.reply = { Self.answer($0) }
        now = reset
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 2)
        XCTAssertNil(cache.pausedUntil)
    }

    @MainActor
    func testCachePausesOnRateLimitError() async {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let gh = FakeGH { _ in GHOutput(status: 1, stdout: "", stderr: "gh: You have exceeded a secondary rate limit. (HTTP 403)") }
        let cache = PullRequestCache(runner: gh.runner)
        cache.clock = { now }
        let urls = (1...45).map { url($0) }
        cache.activate(urls: { urls })
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 1, "stops after the first batch hits the limit")
        XCTAssertEqual(cache.pausedUntil, now.addingTimeInterval(PRPolling.errorPause))

        now += PRPolling.errorPause
        gh.reply = { Self.answer($0) }
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 4, "rate-limited PRs aren't put on failure backoff")
    }

    @MainActor
    func testCacheBacksOffMissingPRs() async {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let gh = FakeGH { _ in
            GHOutput(status: 1, stdout: #"{"data":{"rateLimit":{"remaining":4000,"resetAt":"2030-01-01T00:00:00Z"},"r0":null}}"#,
                     stderr: "gh: Could not resolve to a Repository")
        }
        let cache = PullRequestCache(runner: gh.runner)
        cache.clock = { now }
        cache.activate(urls: { [self.url(1)] })
        await cache.refreshStale()
        XCTAssertNil(cache.details(url(1)))
        XCTAssertNil(cache.pausedUntil)
        now += 120
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 1, "missing PR waits out the failure backoff")
        now += PRPolling.failureBackoff
        await cache.refreshStale()
        XCTAssertEqual(gh.calls.count, 2)
    }
}
