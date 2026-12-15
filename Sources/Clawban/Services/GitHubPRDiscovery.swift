import Foundation
import os

/// Batched per-repo GitHub PR discovery for Rex cards using GraphQL variables (`-f b0=<branch>`, zero string
/// interpolation of branch names), sharing `PullRequestCache.usableGH()` and `pausedUntil` backoff.
enum GitHubPRDiscovery {
    static let maxBranchesPerCall = 20
    static let discoveryInterval: TimeInterval = 30
    static let timeout: TimeInterval = 15

    struct RepoSlug: Equatable, Hashable, Sendable {
        var owner: String
        var name: String
        var fullName: String { "\(owner)/\(name)" }
    }

    struct BuiltQuery: Equatable, Sendable {
        var repo: RepoSlug
        var query: String
        /// Exact `gh api graphql` argv including `-f query=...` and `-f b0=...` variables.
        var arguments: [String]
        /// GraphQL field alias (`p0`) -> branch name.
        var aliases: [String: String]
    }

    struct DiscoveryResult: Equatable, Sendable {
        var pullRequestsByBranch: [String: [PullRequestRef]]
        var rateLimit: GHRateLimit?
    }

    /// Parses a git `origin` remote URL (`https://github.com/owner/repo.git`, `git@github.com:owner/repo.git`,
    /// `ssh://git@github.com/owner/repo.git`) and validates BOTH `owner` and `name` via `PRQuery.safeName`.
    static func parseGitHubRemote(_ rawURL: String) -> RepoSlug? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let pathPart: String
        if trimmed.hasPrefix("git@github.com:") {
            // SCP-style SSH: git@github.com:owner/repo.git
            pathPart = String(trimmed.dropFirst("git@github.com:".count))
        } else if let url = URL(string: trimmed),
                  let host = url.host?.lowercased(), host == "github.com" {
            pathPart = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            return nil
        }

        let cleaned = pathPart.hasSuffix(".git") ? String(pathPart.dropLast(4)) : pathPart
        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 2 else { return nil }
        let owner = parts[0], name = parts[1]
        guard PRQuery.safeName(owner), PRQuery.safeName(name) else { return nil }
        return RepoSlug(owner: owner, name: name)
    }

    /// Reads `git -C <repoRoot> remote get-url origin` and returns the validated GitHub slug.
    static func originSlug(
        repoRoot: String,
        gitPath: String? = TrustedBinaryLocator.locateGit(),
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async -> RepoSlug? {
        guard let gitPath else { return nil }
        let out = await runner(gitPath, ["-C", repoRoot, "remote", "get-url", "origin"], nil, nil, nil, 5)
        guard out.status == 0 else { return nil }
        return parseGitHubRemote(out.stdout)
    }

    /// Builds a variable-parameterized GraphQL query for up to 20 branches in `repo`.
    /// Branch names are NEVER interpolated into the GraphQL query string; every branch is bound via `-f b<N>=<branch>`.
    static func buildQuery(repo: RepoSlug, branches: [String]) -> BuiltQuery? {
        guard PRQuery.safeName(repo.owner), PRQuery.safeName(repo.name) else { return nil }
        var unique: [String] = []
        var seen = Set<String>()
        for b in branches where WorktreeManager.isValidRef(b) && seen.insert(b).inserted {
            unique.append(b)
            if unique.count == maxBranchesPerCall { break }
        }
        guard !unique.isEmpty else { return nil }

        var varDecls: [String] = []
        var fields: [String] = []
        var aliases: [String: String] = [:]
        var args = ["api", "graphql"]

        for (i, branch) in unique.enumerated() {
            let varName = "b\(i)"
            let alias = "p\(i)"
            varDecls.append("$\(varName):String!")
            fields.append("\(alias):pullRequests(headRefName:$\(varName),first:5,orderBy:{field:UPDATED_AT,direction:DESC}){nodes{number url state isDraft}}")
            aliases[alias] = branch
        }

        let query = "query(\(varDecls.joined(separator: ","))){rateLimit{remaining resetAt} repository(owner:\"\(repo.owner)\",name:\"\(repo.name)\"){\(fields.joined(separator: " "))}}"
        args += ["-f", "query=\(query)"]
        for (i, branch) in unique.enumerated() {
            args += ["-f", "b\(i)=\(branch)"]
        }
        return BuiltQuery(repo: repo, query: query, arguments: args, aliases: aliases)
    }

    /// Parses the GraphQL JSON response into `[branch: [PullRequestRef]]` covering open, draft, merged, and closed PRs.
    static func parse(_ data: Data, query: BuiltQuery) -> DiscoveryResult? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = root["data"] as? [String: Any] else {
            return nil
        }

        var rateLimit: GHRateLimit?
        if let rl = dataObj["rateLimit"] as? [String: Any],
           let remaining = rl["remaining"] as? Int,
           let resetStr = rl["resetAt"] as? String {
            let iso = ISO8601DateFormatter()
            if let resetAt = iso.date(from: resetStr) {
                rateLimit = GHRateLimit(remaining: remaining, resetAt: resetAt)
            }
        }

        var byBranch: [String: [PullRequestRef]] = [:]
        if let repoObj = dataObj["repository"] as? [String: Any] {
            for (alias, branch) in query.aliases {
                guard let conn = repoObj[alias] as? [String: Any],
                      let nodes = conn["nodes"] as? [[String: Any]] else { continue }
                var refs: [PullRequestRef] = []
                for node in nodes {
                    guard let number = node["number"] as? Int,
                          let url = node["url"] as? String, !url.isEmpty else { continue }
                    let rawState = (node["state"] as? String)?.lowercased()
                    let state: String?
                    switch rawState {
                    case "open": state = "open"
                    case "merged": state = "merged"
                    case "closed": state = "closed"
                    default: state = rawState
                    }
                    refs.append(PullRequestRef(number: number, url: url, state: state, repository: query.repo.fullName))
                }
                byBranch[branch] = refs
            }
        }
        return DiscoveryResult(pullRequestsByBranch: byBranch, rateLimit: rateLimit)
    }

    /// Runs batched discovery for `repo` + `branches` (chunked at 20 branches per call), sharing `PullRequestCache`'s
    /// `usableGH()` and `pausedUntil`.
    @MainActor
    static func discover(
        repo: RepoSlug,
        branches: [String],
        cache: PullRequestCache,
        runner: GHRunner? = nil
    ) async -> [String: [PullRequestRef]]? {
        guard !cache.isPaused(at: cache.clock()) else { return nil }
        var seen = Set<String>()
        let validBranches = branches.filter { WorktreeManager.isValidRef($0) && seen.insert($0).inserted }
        guard !validBranches.isEmpty else { return [:] }
        guard let gh = await cache.usableGH() else { return nil }

        let exec: GHRunner = runner ?? { exe, args in
            await PullRequestCache.runFull(exe, args, timeout: timeout)
        }

        var combined: [String: [PullRequestRef]] = [:]
        var anySucceeded = false
        for start in stride(from: 0, to: validBranches.count, by: maxBranchesPerCall) {
            if cache.isPaused(at: cache.clock()) { break }
            let chunk = Array(validBranches[start..<min(start + maxBranchesPerCall, validBranches.count)])
            guard let built = buildQuery(repo: repo, branches: chunk) else { continue }
            let out = await exec(gh, built.arguments)
            let after = cache.clock()

            let parsed = parse(Data(out.stdout.utf8), query: built)
            if let rl = parsed?.rateLimit, let until = PRPolling.pause(after: rl, now: after) {
                cache.pause(until: until, reason: "\(rl.remaining) GraphQL points left")
            }
            guard let parsed else {
                if PRQuery.isRateLimited(out.stderr + out.stdout) {
                    cache.pause(until: after.addingTimeInterval(PRPolling.errorPause), reason: "rate limited")
                }
                continue
            }
            anySucceeded = true
            for (b, refs) in parsed.pullRequestsByBranch {
                combined[b] = refs
            }
        }
        return anySucceeded ? combined : nil
    }
}
