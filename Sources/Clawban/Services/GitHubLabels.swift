import Foundation
import Observation

/// A label defined in a GitHub repo, as `gh label list` reports it.
struct GitHubLabel: Hashable, Identifiable, Sendable {
    var name: String
    /// "d73a4a" (GitHub's form, no "#").
    var colorHex: String
    var description: String

    var id: String { name.lowercased() }
}

/// A repo the label picker can list labels from: a T3 project's folder.
struct LabelRepo: Hashable, Identifiable, Sendable {
    var root: String
    var title: String
    var projectID: String

    var id: String { root }
}

// MARK: Pure logic

/// Reading `gh label list` and the picker's selection rules. No gh here.
enum GitHubLabelLogic {
    /// Run in the repo's folder, so gh resolves the repo from its git remotes.
    static let listArgs = ["label", "list", "--json", "name,color,description", "--limit", "500"]

    /// gh's JSON array, sorted by name (ignoring case). nil when it isn't a label list.
    static func parse(ghJSON data: Data) -> [GitHubLabel]? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let labels = array.compactMap { d -> GitHubLabel? in
            guard let name = d["name"] as? String, !name.isEmpty else { return nil }
            return GitHubLabel(name: name, colorHex: d["color"] as? String ?? "", description: d["description"] as? String ?? "")
        }
        return labels.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func result(status: Int32, output: String) -> GitHubLabelLoader.State {
        if status == 0 {
            guard let labels = parse(ghJSON: Data(output.utf8)) else { return .failed("gh returned something unexpected.") }
            return .loaded(labels)
        }
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first ?? ""
        return .failed(line.isEmpty ? "gh exited with status \(status)." : String(line.prefix(200)))
    }

    /// Labels whose name or description contains `query` (ignoring case); all of them for an empty query.
    static func filter(_ labels: [GitHubLabel], query: String) -> [GitHubLabel] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return labels }
        return labels.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.description.localizedCaseInsensitiveContains(q) }
    }

    /// The repo's label for a selected name (GitHub matches names ignoring case).
    static func label(named name: String, in labels: [GitHubLabel]) -> GitHubLabel? {
        labels.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Selected names the repo doesn't have.
    static func missing(_ selected: [String], in labels: [GitHubLabel]) -> [String] {
        selected.filter { label(named: $0, in: labels) == nil }
    }

    static func isSelected(_ name: String, in selected: [String]) -> Bool {
        selected.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Removes `name` if it's selected (ignoring case), else appends it.
    static func toggled(_ name: String, in selected: [String]) -> [String] {
        isSelected(name, in: selected)
            ? selected.filter { $0.caseInsensitiveCompare(name) != .orderedSame }
            : PRLabelLogic.normalize(selected + [name])
    }

    /// Card repos other than the board's, so the picker can say labels must exist in each one.
    static func otherRepos(board: String?, cards: [String?]) -> [String] {
        let norm = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
        let boardPath = board.map(norm)
        var seen: Set<String> = []
        return cards.compactMap { $0 }.map(norm).filter { $0 != boardPath && seen.insert($0).inserted }
    }

    /// The projects a board's cards use, one per repo folder, for a board with no agent workspace of its own: the
    /// board's last quick-task project first when a card uses it, then the most recently used (a card's agent
    /// start, else its creation). The first is the label picker's default repo.
    static func cardRepos(cards: [Card], lastProjectID: String?) -> [LabelRepo] {
        let norm = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
        struct CardRepoEntry {
            var root: String
            var title: String
            var projectID: String
            var usedAt: Date
        }
        let used: [CardRepoEntry] = cards.compactMap { c in
            let ts = c.agent?.startedAt ?? c.createdAt
            if c.effectiveRuntime == .rex {
                if let r = c.rex {
                    return CardRepoEntry(root: r.repoPath, title: r.repoTitle, projectID: r.repoPath, usedAt: ts)
                }
                if let t = c.t3 {
                    return CardRepoEntry(root: t.workspaceRoot, title: t.projectTitle, projectID: t.projectID, usedAt: ts)
                }
            } else {
                if let t = c.t3 {
                    return CardRepoEntry(root: t.workspaceRoot, title: t.projectTitle, projectID: t.projectID, usedAt: ts)
                }
                if let r = c.rex {
                    return CardRepoEntry(root: r.repoPath, title: r.repoTitle, projectID: r.repoPath, usedAt: ts)
                }
            }
            return nil
        }
        .sorted { $0.usedAt > $1.usedAt }

        let ordered = used.filter { $0.projectID == lastProjectID } + used.filter { $0.projectID != lastProjectID }
        var seen: Set<String> = []
        return ordered.compactMap { entry in
            let root = norm(entry.root)
            guard seen.insert(root).inserted else { return nil }
            return LabelRepo(root: root, title: entry.title, projectID: entry.projectID)
        }
    }

    /// Black text on light label colors, white on dark ones (like GitHub).
    static func usesDarkText(_ hex: String) -> Bool {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return false }
        let r = Double((v >> 16) & 0xFF), g = Double((v >> 8) & 0xFF), b = Double(v & 0xFF)
        return (0.299 * r + 0.587 * g + 0.114 * b) / 255 > 0.6
    }
}

// MARK: Loader

/// Lists repos' labels with gh, one load per repo folder, cached for the owner's lifetime (the settings sheet).
@MainActor
@Observable
final class GitHubLabelLoader {
    enum State: Equatable {
        case loading
        case loaded([GitHubLabel])
        case failed(String)
    }

    /// Runs gh with these arguments in this folder; returns its exit status and stdout (stderr on failure).
    typealias Runner = @Sendable (_ args: [String], _ cwd: String) async -> (Int32, String)

    private(set) var states: [String: State] = [:]

    func state(for root: String) -> State? { states[root] }

    /// Loads `root`'s labels unless they're loaded or loading. `force` reloads (Retry).
    func load(root: String, force: Bool = false, runner: Runner) async {
        switch states[root] {
        case .loading?: return
        case .loaded?: if !force { return }
        case .failed?, nil: break
        }
        guard FileManager.default.fileExists(atPath: root) else {
            states[root] = .failed("The project folder \(root) doesn't exist.")
            return
        }
        states[root] = .loading
        let (status, out) = await runner(GitHubLabelLogic.listArgs, root)
        states[root] = GitHubLabelLogic.result(status: status, output: out)
    }

    /// The real runner: gh at `ghPath`, 20 s timeout.
    static func ghRunner(_ ghPath: String) -> Runner {
        { args, cwd in await PullRequestCache.run(ghPath, args, cwd: cwd, timeout: 20) }
    }
}
