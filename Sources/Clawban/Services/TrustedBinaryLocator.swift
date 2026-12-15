import Darwin
import Foundation

/// Output of a bounded subprocess invocation.
struct ProcessOutput: Equatable, Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool = false
}

/// Safe subprocess runner with explicit `SIGTERM -> grace -> SIGKILL` timeout enforcement and optional stdin piping.
enum ProcessRunner {
    typealias Handler = @Sendable (_ executable: String, _ arguments: [String], _ cwd: String?,
                                   _ environment: [String: String]?, _ stdinData: Data?,
                                   _ timeout: TimeInterval) async -> ProcessOutput

    /// Runs `executable` off the main thread with bounded timeout (`SIGTERM`, then `SIGKILL` after `killGrace`).
    static func run(
        _ executable: String,
        arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval = 5,
        killGrace: TimeInterval = 2
    ) async -> ProcessOutput {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = arguments
                if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
                if let environment { p.environment = environment }

                let outPipe = Pipe()
                let errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe

                var inPipe: Pipe?
                if stdinData != nil {
                    let pipe = Pipe()
                    _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    p.standardInput = pipe
                    inPipe = pipe
                } else {
                    p.standardInput = FileHandle.nullDevice
                }

                final class RunState: @unchecked Sendable {
                    private let lock = NSLock()
                    private var _timedOut = false
                    private var _resumed = false
                    func markTimedOut() { lock.withLock { _timedOut = true } }
                    var isTimedOut: Bool { lock.withLock { _timedOut } }
                    func tryResume() -> Bool {
                        lock.withLock {
                            guard !_resumed else { return false }
                            _resumed = true
                            return true
                        }
                    }
                }
                let state = RunState()

                let killItem = DispatchWorkItem {
                    if p.isRunning {
                        _ = Darwin.kill(p.processIdentifier, SIGKILL)
                    }
                }
                let termItem = DispatchWorkItem {
                    if p.isRunning {
                        state.markTimedOut()
                        p.terminate()
                        DispatchQueue.global().asyncAfter(deadline: .now() + killGrace, execute: killItem)
                    }
                }

                do {
                    try p.run()
                } catch {
                    if state.tryResume() {
                        cont.resume(returning: ProcessOutput(status: -1, stdout: "", stderr: error.localizedDescription))
                    }
                    return
                }

                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: termItem)

                if let stdinData, let inPipe {
                    DispatchQueue.global(qos: .utility).async {
                        try? inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                        try? inPipe.fileHandleForWriting.close()
                    }
                }

                // Drain stdout and stderr exclusively on two dedicated reader tasks (never mixing with readabilityHandler).
                final class PipeBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var _data = Data()
                    func set(_ d: Data) { lock.withLock { _data = d } }
                    var data: Data { lock.withLock { _data } }
                }
                let outBox = PipeBox()
                let errBox = PipeBox()
                let readGroup = DispatchGroup()

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
                    readGroup.leave()
                }
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
                    readGroup.leave()
                }

                p.waitUntilExit()
                termItem.cancel()
                killItem.cancel()

                if state.isTimedOut {
                    // Do not hang on orphaned grandchildren holding inherited stdout/stderr pipes after SIGKILL.
                    _ = readGroup.wait(timeout: .now() + 0.05)
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    if state.tryResume() {
                        cont.resume(returning: ProcessOutput(
                            status: -1,
                            stdout: String(decoding: outBox.data, as: UTF8.self),
                            stderr: String(decoding: errBox.data, as: UTF8.self),
                            timedOut: true
                        ))
                    }
                    return
                }

                // Normal exit: wait cleanly for pipes to reach EOF (bounded grace protects against detached daemons).
                if readGroup.wait(timeout: .now() + 2.0) == .timedOut {
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                }
                if state.tryResume() {
                    cont.resume(returning: ProcessOutput(
                        status: p.terminationStatus,
                        stdout: String(decoding: outBox.data, as: UTF8.self),
                        stderr: String(decoding: errBox.data, as: UTF8.self),
                        timedOut: false
                    ))
                }
            }
        }
    }
}

/// Resolves trusted CLI executables (`rex`, `clove`, `git`, `claude`, `codex`, `agy`) strictly from fixed trusted
/// directories (never arbitrary mutable `PATH`), verifying `realpath`, ownership (`uid == getuid() || uid == 0`),
/// and non-group/world-writable permissions (`(mode & 0o022) == 0`) on BOTH target and parent directory.
enum TrustedBinaryLocator {
    static let minimumRexAPIRevision = 37
    static let minimumCloveVersion = (major: 0, minor: 1, patch: 48)

    struct RexVersionInfo: Equatable, Sendable {
        var version: String
        var apiRevision: Int
    }

    struct VerificationError: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
    }

    static var defaultHome: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// Fixed trusted binary directories, in search priority order.
    static func defaultTrustedDirectories(home: String = defaultHome) -> [String] {
        [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.cargo/bin",
            "/usr/bin",
        ]
    }

    /// Fallback executable path inside Rex Server.app when `rex` is not symlinked into `~/.local/bin` or Homebrew.
    static func rexServerAppFallbackPath(home: String = defaultHome) -> String {
        "\(home)/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
    }

    /// Resolves `path` via `realpath(3)`. Returns nil if the path doesn't exist or cannot be canonicalized.
    static func canonicalPath(_ path: String) -> String? {
        guard !path.isEmpty, path.hasPrefix("/") else { return nil }
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Validates an absolute candidate executable path:
    /// - rejects relative paths
    /// - resolves `realpath`
    /// - target must be a regular executable file owned by current uid or root (0), with `(mode & 0o022) == 0`
    /// - resolved parent directory must be a directory owned by current uid or root (0), with `(mode & 0o022) == 0`
    static func validatedExecutable(at candidatePath: String, currentUID: uid_t = getuid()) -> String? {
        guard candidatePath.hasPrefix("/") else { return nil }
        guard let resolved = canonicalPath(candidatePath) else { return nil }

        // If the candidate itself is a symlink, verify its owner is also trusted.
        if candidatePath != resolved {
            var linkStat = stat()
            guard lstat(candidatePath, &linkStat) == 0,
                  linkStat.st_uid == currentUID || linkStat.st_uid == 0 else { return nil }
        }

        var st = stat()
        guard lstat(resolved, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_uid == currentUID || st.st_uid == 0 else { return nil }
        guard (st.st_mode & 0o022) == 0 else { return nil }
        guard access(resolved, X_OK) == 0 else { return nil }

        let parentPath = URL(fileURLWithPath: resolved).deletingLastPathComponent().path
        var parentStat = stat()
        guard lstat(parentPath, &parentStat) == 0 else { return nil }
        guard (parentStat.st_mode & S_IFMT) == S_IFDIR else { return nil }
        guard parentStat.st_uid == currentUID || parentStat.st_uid == 0 else { return nil }
        guard (parentStat.st_mode & 0o022) == 0 else { return nil }

        return resolved
    }

    /// Locates binary `name` strictly within `trustedDirectories` (plus optional `extraFallbackPaths`).
    /// Never searches relative directories or untrusted `PATH` entries.
    static func locate(
        _ name: String,
        trustedDirectories: [String]? = nil,
        extraFallbackPaths: [String] = [],
        home: String = defaultHome,
        currentUID: uid_t = getuid()
    ) -> String? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        let dirs = trustedDirectories ?? defaultTrustedDirectories(home: home)
        for dir in dirs {
            guard dir.hasPrefix("/") else { continue }
            let candidate = (dir as NSString).appendingPathComponent(name)
            if let valid = validatedExecutable(at: candidate, currentUID: currentUID) {
                return valid
            }
        }
        for fallback in extraFallbackPaths {
            if let valid = validatedExecutable(at: fallback, currentUID: currentUID) {
                return valid
            }
        }
        return nil
    }

    static func locateRex(
        trustedDirectories: [String]? = nil,
        home: String = defaultHome,
        currentUID: uid_t = getuid()
    ) -> String? {
        locate("rex", trustedDirectories: trustedDirectories,
               extraFallbackPaths: [rexServerAppFallbackPath(home: home)],
               home: home, currentUID: currentUID)
    }

    static func locateClove(
        trustedDirectories: [String]? = nil,
        home: String = defaultHome,
        currentUID: uid_t = getuid()
    ) -> String? {
        locate("clove", trustedDirectories: trustedDirectories, home: home, currentUID: currentUID)
    }

    static func locateGit(
        trustedDirectories: [String]? = nil,
        home: String = defaultHome,
        currentUID: uid_t = getuid()
    ) -> String? {
        locate("git", trustedDirectories: trustedDirectories ?? ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"],
               home: home, currentUID: currentUID)
    }

    static func locateCLI(
        _ provider: RexCLIProvider,
        trustedDirectories: [String]? = nil,
        home: String = defaultHome,
        currentUID: uid_t = getuid()
    ) -> String? {
        locate(provider.rawValue, trustedDirectories: trustedDirectories, home: home, currentUID: currentUID)
    }

    // MARK: Version checks

    /// Parses `rex version --json` output and checks `api_revision >= 37`.
    static func parseRexVersionJSON(_ data: Data) throws -> RexVersionInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["rex_version"] as? String, !version.isEmpty,
              let rev = obj["api_revision"] as? Int else {
            throw VerificationError(message: "Unexpected output from `rex version --json`.")
        }
        guard rev >= minimumRexAPIRevision else {
            throw VerificationError(message: "Rex API revision \(rev) is older than required minimum \(minimumRexAPIRevision). Update Rex.")
        }
        return RexVersionInfo(version: version, apiRevision: rev)
    }

    /// Runs `rex version --json` (never `rex --version`) with a 5 s timeout and verifies `api_revision >= 37`.
    static func verifyRex(
        at executablePath: String,
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async throws -> RexVersionInfo {
        let out = await runner(executablePath, ["version", "--json"], nil, nil, nil, 5)
        guard out.status == 0 else {
            if out.timedOut { throw VerificationError(message: "`rex version --json` timed out.") }
            let detail = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VerificationError(message: detail.isEmpty ? "`rex version --json` failed (exit \(out.status))." : detail)
        }
        return try parseRexVersionJSON(Data(out.stdout.utf8))
    }

    /// Parses `clove --version` (e.g. `clove 0.1.48`) and requires `>= 0.1.48`.
    static func parseCloveVersion(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"\b([0-9]+)\.([0-9]+)\.([0-9]+)\b"#, options: .regularExpression) else {
            throw VerificationError(message: "Couldn't parse Clove version from \"\(trimmed)\".")
        }
        let versionStr = String(trimmed[range])
        let parts = versionStr.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else {
            throw VerificationError(message: "Couldn't parse Clove version from \"\(trimmed)\".")
        }
        let parsed = (parts[0], parts[1], parts[2])
        guard parsed >= minimumCloveVersion else {
            throw VerificationError(message: "Clove \(versionStr) is older than required minimum 0.1.48. Update Clove.")
        }
        return versionStr
    }

    static func verifyClove(
        at executablePath: String,
        runner: ProcessRunner.Handler = { exe, args, cwd, env, stdin, timeout in
            await ProcessRunner.run(exe, arguments: args, cwd: cwd, environment: env, stdinData: stdin, timeout: timeout)
        }
    ) async throws -> String {
        let out = await runner(executablePath, ["--version"], nil, nil, nil, 5)
        guard out.status == 0 else {
            if out.timedOut { throw VerificationError(message: "`clove --version` timed out.") }
            let detail = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VerificationError(message: detail.isEmpty ? "`clove --version` failed (exit \(out.status))." : detail)
        }
        return try parseCloveVersion(out.stdout)
    }
}
