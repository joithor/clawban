import Foundation

/// A machine-local git repository registered for Rex boards. Persisted in `UserDefaults` (`LocalRepoDefaults`),
/// NOT in `store.json` (matching `MatePanelStates`).
struct LocalRepo: Codable, Identifiable, Hashable, Sendable {
    var id: String { repoPath }
    var repoPath: String
    var title: String
    var defaultBranch: String
    var isCloveInitialized: Bool
}

/// Manages registered local git repositories for Rex boards in `UserDefaults`, with `realpath` symlink
/// deduplication, git-root validation, and `clove repos --json` discovery.
enum LocalRepoDefaults {
    static let storageKey = "rexLocalRepos"

    struct RepoError: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
    }

    static func load(defaults: UserDefaults = .standard) -> [LocalRepo] {
        guard let data = defaults.data(forKey: storageKey),
              let repos = try? JSONDecoder().decode([LocalRepo].self, from: data) else {
            return []
        }
        return repos
    }

    static func save(_ repos: [LocalRepo], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(repos) {
            defaults.set(data, forKey: storageKey)
        }
    }

    /// Parses `clove repos --json` output (supports either a JSON array of path strings, a JSON array of objects
    /// with `path`/`repo_path`/`root`, or `{"repos": [...]}`) and canonicalizes every valid path via `realpath`.
    static func parseCloveReposJSON(_ data: Data) -> Set<String> {
        guard let raw = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let items: [Any]
        if let arr = raw as? [Any] {
            items = arr
        } else if let dict = raw as? [String: Any], let arr = dict["repos"] as? [Any] {
            items = arr
        } else {
            return []
        }
        var out = Set<String>()
        for item in items {
            let path: String?
            if let s = item as? String {
                path = s
            } else if let obj = item as? [String: Any] {
                path = (obj["path"] as? String) ?? (obj["repo_path"] as? String) ?? (obj["root"] as? String)
            } else {
                path = nil
            }
            if let path, !path.isEmpty {
                let expanded = (path as NSString).expandingTildeInPath
                out.insert(TrustedBinaryLocator.canonicalPath(expanded) ?? expanded)
            }
        }
        return out
    }

    /// Queries `clove repos --json` using a trusted `clove` executable.
    static func cloveInitializedRepos(
        clovePath: String? = TrustedBinaryLocator.locateClove(),
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async -> Set<String> {
        guard let clovePath else { return [] }
        let out = await runner(clovePath, ["repos", "--json"], nil, nil, nil, 5)
        guard out.status == 0 else { return [] }
        return parseCloveReposJSON(Data(out.stdout.utf8))
    }

    /// Resolves the git top-level root for `path` (nil if `path` is not inside a git work tree).
    /// Uses a 5 s timeout and discards stderr to avoid pipe-buffer deadlocks.
    static func gitTopLevel(
        for path: String,
        gitPath: String = TrustedBinaryLocator.locateGit() ?? "/usr/bin/git"
    ) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let canonical = TrustedBinaryLocator.canonicalPath(expanded) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: gitPath)
        p.arguments = ["-C", canonical, "rev-parse", "--show-toplevel"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0 else { return nil }
        let root = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return nil }
        return TrustedBinaryLocator.canonicalPath(root) ?? root
    }

    /// Registers a local folder after validating it is a git repository and deduplicating by canonical `realpath`.
    @discardableResult
    static func register(
        folderPath: String,
        defaults: UserDefaults = .standard,
        cloveRepos: Set<String> = [],
        resolveGitRoot: (String) -> String? = { gitTopLevel(for: $0) },
        detectDefaultBranch: (String) -> String? = Git.defaultBranch
    ) throws -> LocalRepo {
        let expanded = (folderPath as NSString).expandingTildeInPath
        guard let root = resolveGitRoot(expanded) else {
            throw RepoError(message: "Selected folder is not a git repository.")
        }
        let canonicalRoot = TrustedBinaryLocator.canonicalPath(root) ?? root
        let canonicalClove = Set(cloveRepos.map { TrustedBinaryLocator.canonicalPath($0) ?? $0 })
        let title = URL(fileURLWithPath: canonicalRoot).lastPathComponent
        let branch = detectDefaultBranch(canonicalRoot) ?? "main"
        let isClove = canonicalClove.contains(canonicalRoot)
        let repo = LocalRepo(repoPath: canonicalRoot, title: title, defaultBranch: branch, isCloveInitialized: isClove)

        var existing = load(defaults: defaults)
        if let idx = existing.firstIndex(where: { $0.repoPath == canonicalRoot }) {
            existing[idx] = repo
        } else {
            existing.append(repo)
        }
        existing.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        save(existing, defaults: defaults)
        return repo
    }

    static func remove(repoPath: String, defaults: UserDefaults = .standard) {
        let canonical = TrustedBinaryLocator.canonicalPath(repoPath) ?? repoPath
        var existing = load(defaults: defaults)
        existing.removeAll { $0.repoPath == canonical || $0.repoPath == repoPath }
        save(existing, defaults: defaults)
    }

    /// Merges discovered `clove repos --json` paths into `UserDefaults` in a single load/save pass without removing
    /// manually added git repos.
    @discardableResult
    static func refreshCloveDiscovery(
        cloveRepos: Set<String>,
        defaults: UserDefaults = .standard,
        resolveGitRoot: (String) -> String? = { gitTopLevel(for: $0) },
        detectDefaultBranch: (String) -> String? = Git.defaultBranch
    ) -> [LocalRepo] {
        let canonicalClove = Set(cloveRepos.map { TrustedBinaryLocator.canonicalPath($0) ?? $0 })
        var existing = load(defaults: defaults)
        for idx in existing.indices {
            existing[idx].isCloveInitialized = canonicalClove.contains(existing[idx].repoPath)
        }
        for path in canonicalClove.sorted() {
            guard let root = resolveGitRoot(path) else { continue }
            let canonicalRoot = TrustedBinaryLocator.canonicalPath(root) ?? root
            let title = URL(fileURLWithPath: canonicalRoot).lastPathComponent
            let branch = detectDefaultBranch(canonicalRoot) ?? "main"
            let repo = LocalRepo(repoPath: canonicalRoot, title: title, defaultBranch: branch, isCloveInitialized: true)
            if let idx = existing.firstIndex(where: { $0.repoPath == canonicalRoot }) {
                existing[idx] = repo
            } else {
                existing.append(repo)
            }
        }
        existing.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        save(existing, defaults: defaults)
        return existing
    }
}
