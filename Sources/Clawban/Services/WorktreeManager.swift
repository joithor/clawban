import Foundation

/// Direct Clove / git worktree lifecycle manager for Rex boards. Never reads or modifies `<repo>/t3.json` (D1, D3).
enum WorktreeManager {
    static let cloveCreateTimeout: TimeInterval = 60
    static let removeOrGitTimeout: TimeInterval = 30
    static let dirtyCheckTimeout: TimeInterval = 5

    struct CreatedWorktree: Equatable, Sendable {
        var path: String
        var branch: String
        var kind: WorktreeKind
    }

    enum WorktreeError: LocalizedError, Equatable {
        case invalidRef(String)
        case invalidRepo(String)
        case dirtyWorktree(String)
        case forkedClone(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidRef(let r): return "Invalid git ref \"\(r)\"."
            case .invalidRepo(let p): return "Repository path is not a valid git repository: \(p)"
            case .dirtyWorktree(let p): return "Worktree has uncommitted changes and was not deleted: \(p)"
            case .forkedClone(let detail): return detail
            case .commandFailed(let detail): return detail
            }
        }
    }

    /// Single unified git ref validator (`\A[A-Za-z0-9][A-Za-z0-9._/-]{0,119}\z`), rejecting newlines, `..`, `@{`,
    /// `//`, `.lock`, leading `-`, and trailing `.` or `/`.
    static func isValidRef(_ ref: String) -> Bool {
        let bytes = Array(ref.utf8)
        guard !bytes.isEmpty, bytes.count <= 120 else { return false }
        func isAlnum(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }
        func isAllowed(_ b: UInt8) -> Bool {
            isAlnum(b) || b == 46 || b == 95 || b == 47 || b == 45 // . _ / -
        }
        guard isAlnum(bytes[0]), bytes.allSatisfy(isAllowed) else { return false }
        if ref.contains("..") || ref.contains("@{") || ref.contains("//") { return false }
        if ref.hasSuffix(".lock") || ref.hasSuffix(".") || ref.hasSuffix("/") { return false }
        for component in ref.split(separator: "/") {
            if component.hasPrefix(".") || component.hasSuffix(".lock") { return false }
        }
        return true
    }

    /// Builds `clove -C <repo> new <branch> --base <base> [--no-setup] --json` arguments.
    static func cloveCreateArgs(repoRoot: String, branch: String, baseBranch: String, approveCloveSteps: Bool) -> [String] {
        var args = ["-C", repoRoot, "new", branch, "--base", baseBranch]
        if !approveCloveSteps { args.append("--no-setup") }
        args.append("--json")
        return args
    }

    /// Builds `clove -C <repo> rm [--no-teardown] [--force] [--keep-forks] -- <worktreePath>` arguments.
    static func cloveRemoveArgs(repoRoot: String, worktreePath: String, approveCloveSteps: Bool,
                                force: Bool, keepForks: Bool) -> [String] {
        var args = ["-C", repoRoot, "rm"]
        if !approveCloveSteps { args.append("--no-teardown") }
        if force { args.append("--force") }
        if keepForks { args.append("--keep-forks") }
        args += ["--", worktreePath]
        return args
    }

    /// Builds `git -C <repo> worktree add -b <branch> -- <worktreePath> <baseBranch>` arguments.
    static func gitCreateArgs(repoRoot: String, branch: String, baseBranch: String, targetPath: String) -> [String] {
        ["-C", repoRoot, "worktree", "add", "-b", branch, "--", targetPath, baseBranch]
    }

    /// Builds `git -C <repo> worktree remove [--force] -- <worktreePath>` arguments.
    static func gitRemoveArgs(repoRoot: String, worktreePath: String, force: Bool) -> [String] {
        var args = ["-C", repoRoot, "worktree", "remove"]
        if force { args.append("--force") }
        args += ["--", worktreePath]
        return args
    }

    static func parseCloveCreateJSON(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let raw = (obj["path"] as? String) ?? (obj["worktree_path"] as? String) ?? (obj["dir"] as? String)
            ?? ((obj["clone"] as? [String: Any])?["path"] as? String)
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    static func isBranchExistsError(_ output: ProcessOutput) -> Bool {
        let combined = (output.stderr + "\n" + output.stdout).lowercased()
        return combined.contains("already exists") || combined.contains("branch_already_exists")
    }

    static func isForkedCloneError(_ output: ProcessOutput) -> Bool {
        let combined = (output.stderr + "\n" + output.stdout).lowercased()
        return combined.contains("--keep-forks") || combined.contains("forked") || combined.contains("has forks")
    }

    static func suffixedBranch(_ branch: String, suffix: String = SecureFileIO.randomHex(byteCount: 2)) -> String {
        let maxBase = max(1, 120 - suffix.count - 1)
        let trimmed = String(branch.prefix(maxBase)).trimmingCharacters(in: CharacterSet(charactersIn: "/."))
        return "\(trimmed)-\(suffix)"
    }

    /// Default path for `git worktree add` fallback: `<parent>/<repo>.worktrees/<sanitized-branch>`.
    static func defaultGitWorktreePath(repoRoot: String, branch: String) -> String {
        let url = URL(fileURLWithPath: repoRoot)
        let parent = url.deletingLastPathComponent()
        let repoName = url.lastPathComponent
        let slug = branch.replacingOccurrences(of: "/", with: "-")
        return parent.appendingPathComponent("\(repoName).worktrees", isDirectory: true)
            .appendingPathComponent(slug).path
    }

    /// Creates a new worktree via `clove -C <repo> new` (when enabled, installed, and repo initialized) or falls back
    /// to `git worktree add`. Automatically retries once with a unique branch suffix on branch-exists collision.
    static func create(
        repoRoot: String,
        branch: String,
        baseBranch: String,
        useClove: Bool,
        approveCloveSteps: Bool = false,
        cloveInitialized: Bool = true,
        clovePath: String? = TrustedBinaryLocator.locateClove(),
        gitPath: String? = TrustedBinaryLocator.locateGit(),
        suffixGenerator: () -> String = { SecureFileIO.randomHex(byteCount: 2) },
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async throws -> CreatedWorktree {
        guard isValidRef(branch) else { throw WorktreeError.invalidRef(branch) }
        guard isValidRef(baseBranch) else { throw WorktreeError.invalidRef(baseBranch) }
        guard let canonicalRepo = TrustedBinaryLocator.canonicalPath(repoRoot) else {
            throw WorktreeError.invalidRepo(repoRoot)
        }

        if useClove, cloveInitialized, let clovePath {
            var currentBranch = branch
            for attempt in 0..<2 {
                let args = cloveCreateArgs(repoRoot: canonicalRepo, branch: currentBranch,
                                           baseBranch: baseBranch, approveCloveSteps: approveCloveSteps)
                let out = await runner(clovePath, args, nil, nil, nil, cloveCreateTimeout)
                if out.status == 0 {
                    guard let wtPath = parseCloveCreateJSON(Data(out.stdout.utf8)) else {
                        throw WorktreeError.commandFailed("`clove new` succeeded but did not return a worktree path.")
                    }
                    return CreatedWorktree(path: wtPath, branch: currentBranch, kind: .clove)
                }
                if attempt == 0 && isBranchExistsError(out) {
                    currentBranch = suffixedBranch(branch, suffix: suffixGenerator())
                    continue
                }
                let msg = out.timedOut ? "`clove new` timed out after \(Int(cloveCreateTimeout))s."
                    : (out.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                       ? "`clove new` failed (exit \(out.status))."
                       : out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
                throw WorktreeError.commandFailed(msg)
            }
        }

        guard let gitPath else {
            throw WorktreeError.commandFailed("git executable not found in trusted locations.")
        }
        var currentBranch = branch
        for attempt in 0..<2 {
            let target = defaultGitWorktreePath(repoRoot: canonicalRepo, branch: currentBranch)
            let parentDir = URL(fileURLWithPath: target).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let args = gitCreateArgs(repoRoot: canonicalRepo, branch: currentBranch,
                                     baseBranch: baseBranch, targetPath: target)
            let out = await runner(gitPath, args, nil, nil, nil, removeOrGitTimeout)
            if out.status == 0 {
                return CreatedWorktree(path: target, branch: currentBranch, kind: .git)
            }
            if attempt == 0 && isBranchExistsError(out) {
                currentBranch = suffixedBranch(branch, suffix: suffixGenerator())
                continue
            }
            let msg = out.timedOut ? "`git worktree add` timed out after \(Int(removeOrGitTimeout))s."
                : (out.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                   ? "`git worktree add` failed (exit \(out.status))."
                   : out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            throw WorktreeError.commandFailed(msg)
        }
        throw WorktreeError.commandFailed("Couldn't create worktree.")
    }

    /// Checks whether `worktreePath` has uncommitted changes via `git -C <path> status --porcelain` (5 s timeout).
    static func isDirty(
        worktreePath: String,
        gitPath: String? = TrustedBinaryLocator.locateGit(),
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async -> Bool {
        guard let gitPath else { return true }
        let out = await runner(gitPath, ["-C", worktreePath, "status", "--porcelain"], nil, nil, nil, dirtyCheckTimeout)
        if out.status != 0 || out.timedOut { return true } // fail safe: treat unreadable worktree as dirty
        return !out.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Removes a Clove or git worktree. Refuses dirty worktrees unless `force == true`, and surfaces
    /// `WorktreeError.forkedClone` when Clove refuses deletion due to dependent forks so UI can offer `--keep-forks`.
    static func remove(
        repoRoot: String,
        worktreePath: String,
        kind: WorktreeKind,
        approveCloveSteps: Bool = false,
        force: Bool = false,
        keepForks: Bool = false,
        clovePath: String? = TrustedBinaryLocator.locateClove(),
        gitPath: String? = TrustedBinaryLocator.locateGit(),
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async throws {
        guard kind != .none else { return }
        guard worktreePath.hasPrefix("/") else {
            throw WorktreeError.commandFailed("Refusing to remove non-absolute worktree path: \(worktreePath)")
        }
        let canonicalRepo = TrustedBinaryLocator.canonicalPath(repoRoot) ?? repoRoot
        let canonicalWT = TrustedBinaryLocator.canonicalPath(worktreePath) ?? worktreePath
        guard canonicalWT != canonicalRepo else {
            throw WorktreeError.commandFailed("Refusing to remove the main repository root as a worktree.")
        }
        if !force {
            let dirty = await isDirty(worktreePath: worktreePath, gitPath: gitPath, runner: runner)
            if dirty { throw WorktreeError.dirtyWorktree(worktreePath) }
        }

        switch kind {
        case .clove:
            guard let clovePath else {
                throw WorktreeError.commandFailed("clove executable not found in trusted locations.")
            }
            let args = cloveRemoveArgs(repoRoot: canonicalRepo, worktreePath: worktreePath,
                                       approveCloveSteps: approveCloveSteps, force: force, keepForks: keepForks)
            let out = await runner(clovePath, args, nil, nil, nil, removeOrGitTimeout)
            if out.status != 0 {
                let detail = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                if isForkedCloneError(out) {
                    throw WorktreeError.forkedClone(detail.isEmpty ? "Clove clone has dependent forks; retry with --keep-forks." : detail)
                }
                let msg = out.timedOut ? "`clove rm` timed out after \(Int(removeOrGitTimeout))s."
                    : (detail.isEmpty ? "`clove rm` failed (exit \(out.status))." : detail)
                throw WorktreeError.commandFailed(msg)
            }
        case .git:
            guard let gitPath else {
                throw WorktreeError.commandFailed("git executable not found in trusted locations.")
            }
            let args = gitRemoveArgs(repoRoot: canonicalRepo, worktreePath: worktreePath, force: force)
            let out = await runner(gitPath, args, nil, nil, nil, removeOrGitTimeout)
            if out.status != 0 {
                let detail = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = out.timedOut ? "`git worktree remove` timed out after \(Int(removeOrGitTimeout))s."
                    : (detail.isEmpty ? "`git worktree remove` failed (exit \(out.status))." : detail)
                throw WorktreeError.commandFailed(msg)
            }
        case .none:
            break
        }
    }
}
