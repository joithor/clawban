import Foundation

/// A GitHub thing the mate or minion can name instead of a card: a pull request (`https://github.com/o/r/pull/12`,
/// `o/r#12`, `r#12`) or a branch (`https://github.com/o/r/tree/feature`). Used to find the card whose agent opened it.
enum GitHubRef: Equatable {
    case pullRequest(repo: String?, number: Int)
    case branch(repo: String, name: String)

    /// Parses `raw`; nil when it isn't one of the shapes above. `repo` is "owner/repo" for URLs and "owner/repo" or
    /// bare "repo" for the `#` shorthand.
    static func parse(_ raw: String) -> GitHubRef? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let short = parseShorthand(s) { return short }
        var text = s
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let host = url.host, host.lowercased().contains("github") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4 else { return nil }
        let repo = "\(parts[0])/\(parts[1])"
        switch parts[2] {
        case "pull", "pulls":
            guard let n = Int(parts[3]) else { return nil }
            return .pullRequest(repo: repo, number: n)
        case "tree":
            // Branch names may contain slashes: everything after `tree/`.
            return .branch(repo: repo, name: parts[3...].joined(separator: "/"))
        default:
            return nil
        }
    }

    /// `owner/repo#12`, `repo#12`, or `#12`/`PR #12`... only the first two (a bare number is too loose).
    private static func parseShorthand(_ s: String) -> GitHubRef? {
        let pieces = s.split(separator: "#", omittingEmptySubsequences: false)
        guard pieces.count == 2, let n = Int(pieces[1]), !pieces[0].isEmpty,
              !pieces[0].contains(where: { $0.isWhitespace || $0 == ":" }),
              pieces[0].filter({ $0 == "/" }).count <= 1 else { return nil }
        return .pullRequest(repo: String(pieces[0]), number: n)
    }

    /// Whether `card`'s agent opened this PR or works on this branch.
    func matches(_ card: Card) -> Bool {
        guard let agent = card.agent else { return false }
        switch self {
        case .pullRequest(let repo, let number):
            return agent.pullRequests.contains { pr in
                guard pr.number == number else { return false }
                guard let repo else { return true }
                guard let prRepo = Self.repository(of: pr)?.lowercased() else { return false }
                let want = repo.lowercased()
                return prRepo == want || (!want.contains("/") && prRepo.split(separator: "/").last.map(String.init) == want)
            }
        case .branch(_, let name):
            // The card keeps the branch without its repo; a branch name is specific enough within one board.
            return agent.branch == name
        }
    }

    private static func repository(of pr: PullRequestRef) -> String? {
        if let r = pr.repository, !r.isEmpty { return r }
        return PRLabelLogic.repository(pr.url)
    }

    var description: String {
        switch self {
        case .pullRequest(let repo, let n): return "PR \(repo.map { "\($0)#" } ?? "#")\(n)"
        case .branch(let repo, let name): return "branch \(name) (\(repo))"
        }
    }
}
