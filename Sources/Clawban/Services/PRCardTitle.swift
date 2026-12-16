import Foundation

/// A pasted GitHub PR link, as a card title: "#26918 curlimages/curl 8.24.0" (number, repo, then the PR's title).
enum PRCardTitle {
    /// True for a `https://github.com/owner/repo/pull/N` link (the one thing a paste has to be to get this title).
    static func isPRLink(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.lowercased().hasPrefix("https://github.com/") && PRLogic.repoParts(t) != nil
    }

    static func format(number: Int, owner: String, repo: String, title: String) -> String {
        "#\(number) \(owner)/\(repo) \(title)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The card title for a PR link, with the PR's title from gh. Nil when `text` isn't a PR link or gh can't say.
    static func title(forLink text: String) async -> String? {
        guard isPRLink(text), let (owner, repo, number) = PRLogic.repoParts(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let gh = await PullRequestCache.findGH() else { return nil }
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let out = await PullRequestCache.runFull(gh, ["pr", "view", link, "--json", "title"], timeout: 20)
        guard out.status == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any],
              let prTitle = object["title"] as? String, !prTitle.isEmpty else { return nil }
        return format(number: number, owner: owner, repo: repo, title: prTitle)
    }
}
