import Foundation
import SQLite3

struct T3Error: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

struct T3Project: Identifiable, Hashable {
    var id: String
    var title: String
    var workspaceRoot: String
}

struct T3ThreadSnapshot {
    var threadID: String
    var link: String?
    var status: AgentStatus
    var pendingRequestCount: Int
    var branch: String?
    var worktreePath: String?
    var pullRequests: [PullRequestRef]
    var lastAssistantMessage: String?
    var updatedAt: Date?
    /// T3's "settled" flag: the user filed the thread away as done. Nil when T3 doesn't say.
    var settled: Bool? = nil
    var title: String? = nil
}

struct T3Message: Hashable {
    var role: String
    var runID: String?
    var text: String
    var isUser: Bool { role == "user" }
}

struct T3ThreadSummary: Identifiable, Hashable {
    var id: String
    var title: String
    var status: AgentStatus
    var link: String?
    var updatedAt: Date?
    var projectID: String? = nil
    var pullRequests: [PullRequestRef] = []
    var settled: Bool? = nil
    var createdAt: Date? = nil
    /// Set on a sub-thread T3 spawned from another thread; those aren't offered for import.
    var parentThreadID: String? = nil
}

/// Threads across every T3 project, newest first, plus the projects whose list failed.
struct T3ThreadListing {
    var threads: [T3ThreadSummary] = []
    var errors: [String] = []
}

/// Talks to the running T3 Code app through its `t3` CLI. Clawban never runs agents itself.
struct T3Client {
    static var launcherPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/bin/t3").path
    }

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: launcherPath) }

    static var stateDBPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/statev2.sqlite").path
    }

    // MARK: Projects

    /// T3's CLI has no `project list`, so read its state database read-only.
    static func projects() -> [T3Project] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(stateDBPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        let sql = """
        SELECT project_id, title, workspace_root FROM projection_projects
        WHERE deleted_at IS NULL AND archived_at IS NULL ORDER BY updated_at DESC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [T3Project] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            out.append(T3Project(id: col(0), title: col(1), workspaceRoot: col(2)))
        }
        return out
    }

    // MARK: Model resolution

    static let fallbackModel = T3ModelChoice(provider: "claudeAgent", model: "claude-opus-5-5")
    static let providerDefaultsKey = "t3Provider"
    static let modelDefaultsKey = "t3Model"

    /// The default model from Settings; nil when either part is empty (automatic).
    static func userModelSetting(_ defaults: UserDefaults = .standard) -> T3ModelChoice? {
        let provider = (defaults.string(forKey: providerDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (defaults.string(forKey: modelDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return provider.isEmpty || model.isEmpty ? nil : T3ModelChoice(provider: provider, model: model)
    }

    /// The model the user chose for this kind of thread: the board's, else the role's in Settings, else the default
    /// in Settings. nil means automatic (see `resolveModel`).
    static func configuredModel(for role: T3ThreadRole, board: Board?, defaults: UserDefaults = .standard) -> T3ModelChoice? {
        board?.models?[role] ?? T3ModelChoice(stored: defaults.string(forKey: role.defaultsKey)) ?? userModelSetting(defaults)
    }

    /// Parses T3's model selection JSON, e.g. `{"instanceId":"cursor","model":"auto-smart"}`. Nil for null/empty/partial.
    static func parseModelSelection(_ json: String?) -> T3ModelChoice? {
        guard let json, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let provider = (obj["instanceId"] as? String) ?? (obj["providerInstanceId"] as? String) ?? (obj["provider"] as? String)
        guard let provider, !provider.isEmpty, let model = obj["model"] as? String, !model.isEmpty else { return nil }
        return T3ModelChoice(provider: provider, model: model)
    }

    /// The model of the first thread in `t3 thread list --json` output (newest first) that records one.
    static func parseLastUsedModel(threadListJSON out: String) -> T3ModelChoice? {
        guard let list = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Any]] else { return nil }
        for t in list {
            if let p = t["providerInstanceId"] as? String, !p.isEmpty, let m = t["model"] as? String, !m.isEmpty {
                return T3ModelChoice(provider: p, model: m)
            }
        }
        return nil
    }

    /// The automatic model: the project default, else the model last used in the project, else the fallback.
    static func chooseModel(projectDefault: T3ModelChoice?, lastUsed: T3ModelChoice?) -> T3ModelChoice {
        projectDefault ?? lastUsed ?? fallbackModel
    }

    /// The project's `default_model_selection_json`, read from T3's state database (read-only).
    static func projectDefaultModel(projectID: String) -> T3ModelChoice? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(stateDBPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT default_model_selection_json FROM projection_projects WHERE project_id = ?",
                                 -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return parseModelSelection(String(cString: c))
    }

    /// Resolves the automatic model for a new thread (see `chooseModel`). Only lists threads when needed.
    static func resolveModel(projectID: String) async -> T3ModelChoice {
        let projectDefault = projectDefaultModel(projectID: projectID)
        var lastUsed: T3ModelChoice?
        if projectDefault == nil,
           let out = try? await run(["thread", "list", "--project", projectID, "--json"]) {
            lastUsed = parseLastUsedModel(threadListJSON: out)
        }
        return chooseModel(projectDefault: projectDefault, lastUsed: lastUsed)
    }

    // MARK: Threads

    /// Extracts the thread id and link from `t3 thread start --json` output. The id is kept exactly as T3
    /// returned it (CLI-started threads can be `mcp:<uuid>`); the plain-text fallback keeps any `prefix:`.
    static func parseStartedThread(_ out: String) -> (id: String, link: String?)? {
        if let json = try? JSONSerialization.jsonObject(with: Data(out.utf8)),
           let id = findString("threadId", in: json) ?? findString("id", in: json) {
            return (id, findString("link", in: json))
        }
        let uuid = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        if let r = out.range(of: #"(?:[A-Za-z][A-Za-z0-9_-]*:)?"# + uuid, options: .regularExpression) {
            return (String(out[r]), nil)
        }
        return nil
    }

    /// Starts a thread in a new worktree and returns its id and link. A nil `model` is automatic:
    /// resolved here (project default, last used, fallback) because T3 requires one.
    /// A nil `title` lets T3 name the thread (its first line at once, then a generated title).
    static func startThread(projectID: String, title: String?, prompt: String,
                            baseBranch: String?, branch: String?,
                            model: T3ModelChoice?) async throws -> (id: String, link: String?) {
        var args = ["thread", "start", "--json"]
        if let title { args += ["--title", title] }
        if let baseBranch, !baseBranch.isEmpty {
            args += ["--worktree", baseBranch]
            if let branch, !branch.isEmpty { args += ["--branch", branch] }
        }
        let choice: T3ModelChoice
        if let model {
            choice = model
        } else {
            choice = await resolveModel(projectID: projectID)
        }
        args += ["--provider", choice.provider, "--model", choice.model]
        args += [projectID, "-"]
        let out = try await run(args, stdin: prompt)
        if let started = parseStartedThread(out) { return started }
        throw T3Error(message: "T3 started no thread: \(out.prefix(300))")
    }

    static func send(threadID: String, message: String) async throws {
        _ = try await run(["thread", "send", threadID, "-"], stdin: message)
    }

    static func show(threadID: String) async throws -> T3ThreadSnapshot {
        try await conversation(threadID: threadID, messages: 3).snapshot
    }

    /// The thread's state plus its latest `messages` messages, oldest first.
    static func conversation(threadID: String, messages count: Int) async throws -> (snapshot: T3ThreadSnapshot, messages: [T3Message]) {
        let out: String
        do {
            out = try await run(["thread", "show", "--messages", String(count), "--json", threadID])
        } catch let e as T3Error where e.message.localizedCaseInsensitiveContains("not found")
            || e.message.localizedCaseInsensitiveContains("no thread")
            || e.message.localizedCaseInsensitiveContains("no longer available") {
            return (T3ThreadSnapshot(threadID: threadID, status: .missing, pendingRequestCount: 0, pullRequests: []), [])
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let t = root["thread"] as? [String: Any] else {
            throw T3Error(message: "Unexpected output from t3 thread show: \(out.prefix(200))")
        }
        let prs = (t["pullRequests"] as? [[String: Any]] ?? []).compactMap { p -> PullRequestRef? in
            guard let n = p["number"] as? Int, let url = p["url"] as? String else { return nil }
            return PullRequestRef(number: n, url: url, state: p["state"] as? String, repository: p["repository"] as? String)
        }
        let raw = root["messages"] as? [[String: Any]] ?? []
        let messages = raw.compactMap { m -> T3Message? in
            guard let role = m["role"] as? String, let text = m["text"] as? String else { return nil }
            return T3Message(role: role, runID: m["runId"] as? String, text: text)
        }
        let lastAssistant = messages.last { $0.role == "assistant" }?.text
        let snap = T3ThreadSnapshot(
            threadID: threadID,
            link: t["link"] as? String,
            status: AgentStatus(rawValue: t["status"] as? String ?? "") ?? .unknown,
            pendingRequestCount: t["pendingRequestCount"] as? Int ?? 0,
            branch: t["branch"] as? String,
            worktreePath: t["worktreePath"] as? String,
            pullRequests: prs,
            lastAssistantMessage: lastAssistant,
            updatedAt: LinearDates.parse(t["updatedAt"] as? String),
            settled: t["settled"] as? Bool,
            title: t["title"] as? String)
        return (snap, messages)
    }

    /// A project's threads, newest first.
    static func threads(projectID: String) async throws -> [T3ThreadSummary] {
        let out = try await run(["thread", "list", "--project", projectID, "--json"])
        guard let list = parseThreadList(out) else {
            throw T3Error(message: "Unexpected output from t3 thread list: \(out.prefix(200))")
        }
        return list
    }

    /// Parses `t3 thread list --json`: an array of threads (threadId, projectId, title, status, link, pullRequests,
    /// settled, createdAt, updatedAt, parentThreadId). Nil if it isn't a JSON array.
    static func parseThreadList(_ out: String) -> [T3ThreadSummary]? {
        guard let list = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Any]] else { return nil }
        return list.compactMap { t in
            guard let id = t["threadId"] as? String, !id.isEmpty else { return nil }
            let prs = (t["pullRequests"] as? [[String: Any]] ?? []).compactMap { p -> PullRequestRef? in
                guard let n = p["number"] as? Int, let url = p["url"] as? String else { return nil }
                return PullRequestRef(number: n, url: url, state: p["state"] as? String, repository: p["repository"] as? String)
            }
            let title = (t["title"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            return T3ThreadSummary(id: id, title: title ?? "Untitled",
                                   status: AgentStatus(rawValue: t["status"] as? String ?? "") ?? .unknown,
                                   link: t["link"] as? String, updatedAt: LinearDates.parse(t["updatedAt"] as? String),
                                   projectID: t["projectId"] as? String, pullRequests: prs,
                                   settled: t["settled"] as? Bool, createdAt: LinearDates.parse(t["createdAt"] as? String),
                                   parentThreadID: (t["parentThreadId"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// Every project's threads (T3's CLI lists one project at a time), newest first. `list` is replaced in tests.
    static func allThreads(projects: [T3Project],
                           list: @escaping @Sendable (String) async throws -> [T3ThreadSummary] = { try await threads(projectID: $0) })
        async -> T3ThreadListing {
        // One plain Task per project, awaited in order. (A task group returning a tuple crashed in Release builds
        // inside the concurrency runtime when ⇧⌘T opened the import sheet.)
        struct ProjectResult: Sendable { var threads: [T3ThreadSummary]?; var error: String? }
        let tasks = projects.map { p in
            (p, Task.detached { () async -> ProjectResult in
                do { return ProjectResult(threads: try await list(p.id), error: nil) }
                catch { return ProjectResult(threads: nil, error: error.localizedDescription) }
            })
        }
        var listing = T3ThreadListing()
        for (project, task) in tasks {
            let result = await task.value
            if let error = result.error { listing.errors.append("\(project.title): \(error)") }
            for var t in result.threads ?? [] {
                if t.projectID == nil { t.projectID = project.id }
                listing.threads.append(t)
            }
        }
        listing.threads.sort { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        listing.errors.sort()
        return listing
    }

    /// Opens the thread in the T3 Code desktop app (falls back to the web link).
    static func open(link: String?) {
        guard let link, let url = URL(string: link) else { return }
        // T3's links are https://app.t3.codes/… URLs. The T3 Code app registers itself for them, so hand the
        // link straight to the app instead of the default browser (which would bounce through a web page).
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.t3tools.t3code") {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config) { _, error in
                if error != nil { Task { @MainActor in NSWorkspaceOpener.open(url) } }
            }
        } else {
            NSWorkspaceOpener.open(url)
        }
    }

    // MARK: Process

    static func run(_ args: [String], stdin: String? = nil, timeout: TimeInterval = 60) async throws -> String {
        guard isInstalled else {
            throw T3Error(message: "T3 Code's CLI isn't installed at ~/.t3/bin/t3. Open T3 Code once to install it.")
        }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = [launcherPath] + args
                var env = ProcessInfo.processInfo.environment
                env["NO_COLOR"] = "1"
                p.environment = env
                let out = Pipe(), err = Pipe(), inp = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = inp
                do { try p.run() } catch {
                    cont.resume(throwing: T3Error(message: "Couldn't run t3: \(error.localizedDescription)"))
                    return
                }
                if let stdin { inp.fileHandleForWriting.write(Data(stdin.utf8)) }
                try? inp.fileHandleForWriting.close()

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

                let stdout = String(decoding: outData, as: UTF8.self)
                let stderr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationStatus == 0 {
                    cont.resume(returning: stdout)
                } else {
                    let msg = stderr.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : stderr
                    let hint = msg.localizedCaseInsensitiveContains("connect") || msg.localizedCaseInsensitiveContains("ECONNREFUSED")
                        ? " Is T3 Code running?" : ""
                    cont.resume(throwing: T3Error(message: (msg.isEmpty ? "t3 exited with \(p.terminationStatus)" : msg) + hint))
                }
            }
        }
    }

    private static func findString(_ key: String, in obj: Any) -> String? {
        if let d = obj as? [String: Any] {
            if let v = d[key] as? String { return v }
            for v in d.values { if let f = findString(key, in: v) { return f } }
        } else if let a = obj as? [Any] {
            for v in a { if let f = findString(key, in: v) { return f } }
        }
        return nil
    }
}

import AppKit
enum NSWorkspaceOpener {
    static func open(_ url: URL) { NSWorkspace.shared.open(url) }
}
