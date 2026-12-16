import Foundation

/// Linear through its MCP server's tools, for a sign-in made through that server: its tokens don't work against the
/// GraphQL API. Gives the same answers as `LinearClient`'s GraphQL queries, built from the tools' JSON replies.
///
/// What the tools can't do, and what happens instead:
/// - Workflow states come without position or color: columns follow Linear's state types (triage → backlog →
///   unstarted → started → completed → canceled) and keep the server's order within a type.
/// - Issues have no `sortOrder`: new cards land at the top of their column.
/// - There's no archive tool: deleting a card moves its issue to the team's Canceled state.
struct LinearMCPClient {
    var auth: LinearOAuthSession
    var session: URLSession = .shared
    static let endpoint = URL(string: LinearOAuth.resource)!

    typealias J = [String: Any]

    // MARK: Transport

    /// Calls one tool and returns its reply: the JSON in the tool's text content (or the text itself).
    func call(_ tool: String, _ arguments: J) async throws -> Any {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ] as J)
        var (data, status) = try await send(body, refresh: false)
        if status == 401 { (data, status) = try await send(body, refresh: true) }
        if status == 401 || status == 403 {
            throw LinearError(message: "Linear rejected the sign-in. Sign in again in Settings.")
        }
        guard let message = Self.rpcMessage(data) else {
            throw LinearError(message: "Linear's MCP server returned HTTP \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        if let error = message["error"] as? J {
            throw LinearError(message: "Linear: \(error["message"] as? String ?? "error")")
        }
        let result = message["result"] as? J ?? [:]
        let text = (result["content"] as? [J] ?? []).compactMap { $0["text"] as? String }.joined()
        let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) ?? text
        if result["isError"] as? Bool == true {
            let why = (parsed as? J)?["message"] as? String ?? (parsed as? String) ?? text
            throw LinearError(message: why.isEmpty ? "Linear refused \(tool)." : why)
        }
        return parsed
    }

    private func send(_ body: Data, refresh: Bool) async throws -> (Data, Int) {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue("Bearer \(try await auth.accessToken(force: refresh))", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        request.timeoutInterval = 60
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The JSON-RPC reply, whether sent as plain JSON or as a server-sent event stream.
    static func rpcMessage(_ data: Data) -> J? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? J { return obj }
        let text = String(decoding: data, as: UTF8.self)
        var found: J?
        for event in text.components(separatedBy: "\n\n") {
            let payload = event.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5).drop { $0 == " " } }
                .joined(separator: "\n")
            if let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? J,
               obj["result"] != nil || obj["error"] != nil {
                found = obj
            }
        }
        return found
    }

    /// Every page of a list tool, up to `maxPages`.
    func pages(_ tool: String, _ arguments: J, key: String, maxPages: Int) async throws -> [J] {
        var all: [J] = []
        var args = arguments
        for _ in 0..<maxPages {
            let reply = try await call(tool, args) as? J ?? [:]
            all += reply[key] as? [J] ?? []
            guard reply["hasNextPage"] as? Bool == true, let cursor = reply["cursor"] as? String else { break }
            args["cursor"] = cursor
        }
        return all
    }

    // MARK: Reads

    static let issueFields = ["uuid", "title", "description", "priority", "url", "updatedAt", "dueDate", "archivedAt",
                              "status", "statusType", "labels", "projectId", "parentId", "assignee", "team", "teamId"]

    func viewerName() async throws -> String {
        let reply = try await call("whoami", [:]) as? J
        guard let name = (reply?["user"] as? J)?["name"] as? String else {
            throw LinearError(message: "Linear didn't say who is signed in.")
        }
        return name
    }

    func teams() async throws -> [LinearTeam] {
        try await pages("list_teams", ["limit": 250], key: "teams", maxPages: 10).compactMap { t in
            guard let id = t["id"] as? String, let key = t["key"] as? String, let name = t["name"] as? String else { return nil }
            return LinearTeam(id: id, key: key, name: name)
        }
        .sorted { $0.name < $1.name }
    }

    func projects(teamID: String) async throws -> [LinearProject] {
        try await pages("list_projects", ["team": teamID, "limit": 50, "fields": ["uuid", "name", "status"]],
                        key: "projects", maxPages: 4).compactMap { p in
            guard let id = Self.uuid(p), let name = p["name"] as? String else { return nil }
            return LinearProject(id: id, name: name, state: (p["status"] as? J)?["type"] as? String)
        }
    }

    /// Active projects the signed-in user is a member of. The tool filters by member only, so a project the user leads
    /// without being a member is left out.
    func myProjects() async throws -> [LinearMyProject] {
        let teams = try await teams()
        return try await pages("list_projects", ["member": "me", "limit": 50, "fields": ["uuid", "name", "url", "status", "teams"]],
                               key: "projects", maxPages: 4).compactMap { Self.myProject($0, teams: teams) }
    }

    /// Nil for a completed or canceled project, and for one with no team the user can see (a board needs one).
    static func myProject(_ p: J, teams: [LinearTeam]) -> LinearMyProject? {
        guard let id = uuid(p), let name = p["name"] as? String else { return nil }
        if let type = (p["status"] as? J)?["type"] as? String, ["completed", "canceled"].contains(type) { return nil }
        // Teams come as objects or plain strings: match either on id, key or name.
        let mine = (p["teams"] as? [Any] ?? []).compactMap { t -> LinearTeam? in
            let refs = (t as? String).map { [$0] } ?? ["id", "key", "name"].compactMap { (t as? J)?[$0] as? String }
            return teams.first { refs.contains($0.id) } ?? teams.first { refs.contains($0.key) } ?? teams.first { refs.contains($0.name) }
        }
        guard !mine.isEmpty else { return nil }
        return LinearMyProject(id: id, name: name, url: p["url"] as? String, teams: .init(nodes: mine))
    }

    /// Linear's order of state types, for ordering states that come without a position.
    static let stateTypeOrder = ["triage", "backlog", "unstarted", "started", "completed", "canceled", "duplicate"]

    func states(teamID: String) async throws -> [LinearState] {
        let reply = try await call("list_issue_statuses", ["team": teamID])
        let rows = reply as? [J] ?? (reply as? J)?["statuses"] as? [J] ?? []
        return Self.orderedStates(rows.compactMap { s in
            guard let id = s["id"] as? String, let name = s["name"] as? String, let type = s["type"] as? String else { return nil }
            return LinearState(id: id, name: name, type: type, position: 0, color: s["color"] as? String)
        })
    }

    static func orderedStates(_ states: [LinearState]) -> [LinearState] {
        let rank = { (s: LinearState) in stateTypeOrder.firstIndex(of: s.type) ?? stateTypeOrder.count }
        return states.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .enumerated().map { i, pair in var s = pair.element; s.position = Double(i); return s }
    }

    /// All non-archived issues of a team (not its sub-teams), optionally limited to one project.
    func issues(teamID: String, projectID: String?) async throws -> [LinearIssue] {
        let states = try await states(teamID: teamID)
        // A team *ID* filter takes in every sub-team's issues too, which would crowd the team's own out of the
        // capped list (and a pull drops cards whose issues it doesn't see). Its key, with sub-teams off, doesn't.
        let key = try await teams().first { $0.id == teamID }?.key
        var args: J = ["team": key ?? teamID, "includeSubTeams": false, "limit": 250, "includeArchived": false,
                       "fields": Self.issueFields]
        if let projectID { args["project"] = projectID }
        let viewer = try? await viewerName()
        return try await pages("list_issues", args, key: "issues", maxPages: 8)
            .filter { ($0["teamId"] as? String) == teamID }
            .compactMap { Self.issue($0, states: states, viewer: viewer) }
    }

    /// Open issues assigned to the signed-in user that are due on `day`, or on or before it with `includeOverdue`.
    /// The tool can't filter by due date, so this lists the open ones by state type and filters here.
    func dueIssues(day: String, includeOverdue: Bool) async throws -> [LinearIssueDetail] {
        var rows: [J] = []
        for type in ["triage", "backlog", "unstarted", "started"] {
            rows += try await pages("list_issues", ["assignee": "me", "state": type, "limit": 250, "fields": Self.issueFields],
                                    key: "issues", maxPages: 4)
        }
        let due = rows.filter { r in
            guard let d = r["dueDate"] as? String else { return false }
            return includeOverdue ? d <= day : d == day
        }
        var statesByTeam: [String: [LinearState]] = [:]
        var out: [LinearIssueDetail] = []
        var seen = Set<String>()
        let viewer = try? await viewerName()
        for r in due {
            guard let teamID = r["teamId"] as? String, let id = Self.uuid(r), seen.insert(id).inserted else { continue }
            if statesByTeam[teamID] == nil { statesByTeam[teamID] = try await states(teamID: teamID) }
            if let d = Self.detail(r, states: statesByTeam[teamID] ?? [], comments: nil, viewer: viewer) { out.append(d) }
        }
        return out
    }

    func issue(idOrIdentifier: String, comments: Bool = false) async throws -> LinearIssueDetail {
        guard let r = try await call("get_issue", ["id": idOrIdentifier, "fields": Self.issueFields]) as? J,
              let teamID = r["teamId"] as? String else {
            throw LinearError(message: "Linear has no issue \(idOrIdentifier).")
        }
        let states = try await states(teamID: teamID)
        let viewer = try? await viewerName()
        var notes: LinearIssueDetail.Comments?
        if comments {
            let rows = try await pages("list_comments", ["issueId": idOrIdentifier, "limit": 50], key: "comments", maxPages: 1)
            notes = .init(nodes: rows.compactMap { c in
                guard let body = c["body"] as? String else { return nil }
                return .init(body: body, createdAt: c["createdAt"] as? String ?? "",
                             user: ((c["author"] as? J)?["name"] as? String).map { .init(name: $0) })
            })
        }
        guard let d = Self.detail(r, states: states, comments: notes, viewer: viewer) else {
            throw LinearError(message: "Linear has no issue \(idOrIdentifier).")
        }
        return d
    }

    func searchIssues(_ term: String, first: Int = 10) async throws -> [LinearIssueHit] {
        let reply = try await call("list_issues", ["query": term, "limit": first,
                                                   "fields": ["uuid", "title", "status", "teamId", "projectId"]]) as? J
        return (reply?["issues"] as? [J] ?? []).compactMap { r in
            guard let id = Self.uuid(r), let identifier = r["id"] as? String, let title = r["title"] as? String else { return nil }
            return LinearIssueHit(id: id, identifier: identifier, title: title,
                                  state: (r["status"] as? String).map { .init(name: $0) },
                                  team: (r["teamId"] as? String).map { .init(id: $0) },
                                  project: (r["projectId"] as? String).map { .init(id: $0) })
        }
    }

    // MARK: Writes

    func createIssue(teamID: String, projectID: String?, stateID: String?, title: String,
                     description: String, priority: Int, dueDate: String?,
                     milestone: LinearMilestoneChange = .keep) async throws -> LinearClient.IssueResult {
        var args: J = ["team": teamID, "title": title, "priority": priority]
        if !description.isEmpty { args["description"] = description }
        if let projectID { args["project"] = projectID }
        if let stateID { args["state"] = stateID }
        if let dueDate { args["dueDate"] = dueDate }
        Self.apply(milestone, to: &args)
        return try await issueResult(call("save_issue", args))
    }

    func updateIssue(id: String, stateID: String?, title: String, description: String,
                     priority: Int, dueDate: String?, teamID: String? = nil, projectID: String? = nil,
                     clearProject: Bool = false,
                     milestone: LinearMilestoneChange = .keep) async throws -> LinearClient.IssueResult {
        var args: J = ["id": id, "title": title, "description": description, "priority": priority,
                       "dueDate": dueDate ?? NSNull()]
        if let stateID { args["state"] = stateID }
        if let teamID { args["team"] = teamID }
        if let projectID { args["project"] = projectID } else if clearProject { args["project"] = NSNull() }
        Self.apply(milestone, to: &args)
        return try await issueResult(call("save_issue", args), fallbackID: id)
    }

    // MARK: Milestones
    // The tool names and argument shapes below are from memory of Linear's MCP server and UNVERIFIED against it.
    // Each is isolated in one small function so a wrong guess is a one-line fix.

    /// UNVERIFIED: `save_issue`'s `milestone` argument (a milestone id or name; null to clear).
    static func apply(_ change: LinearMilestoneChange, to args: inout J) {
        switch change {
        case .keep: break
        case .set(let id): args["milestone"] = id
        case .clear: args["milestone"] = NSNull()
        }
    }

    /// UNVERIFIED: tool `list_milestones {project}`.
    func listMilestonesReply(projectID: String) async throws -> Any {
        try await call("list_milestones", ["project": projectID])
    }

    /// UNVERIFIED: tool `save_milestone {project, name, description}` creates.
    func createMilestoneReply(projectID: String, name: String, description: String?) async throws -> Any {
        var args: J = ["project": projectID, "name": name]
        if let description { args["description"] = description }
        return try await call("save_milestone", args)
    }

    /// UNVERIFIED: tool `save_milestone {project, id, name, description}` updates.
    func updateMilestoneReply(id: String, name: String, description: String?) async throws -> Any {
        var args: J = ["id": id, "name": name]
        if let description { args["description"] = description }
        return try await call("save_milestone", args)
    }

    /// UNVERIFIED: `save_issue {id, milestone}`.
    func setIssueMilestoneCall(id: String, milestoneID: String?) async throws {
        _ = try await call("save_issue", ["id": id, "milestone": milestoneID.map { $0 as Any } ?? NSNull()])
    }

    func projectMilestones(projectID: String) async throws -> (url: String?, milestones: [LinearMilestone]) {
        let reply = try await listMilestonesReply(projectID: projectID)
        var url = (reply as? J)?["url"] as? String
        if url == nil {
            // The milestone list carries no project URL: ask for it (best effort).
            let p = try? await call("get_project", ["query": projectID]) as? J
            url = p?["url"] as? String
        }
        return (url, Self.milestones(reply))
    }

    func createMilestone(projectID: String, name: String, description: String?) async throws -> LinearMilestone {
        let reply = try await createMilestoneReply(projectID: projectID, name: name, description: description)
        if let m = Self.milestone(reply) { return m }
        // Reply didn't say which one it made: find it by name.
        if let m = try await projectMilestones(projectID: projectID).milestones.first(where: { $0.name == name }) { return m }
        throw LinearError(message: "Linear did not create the milestone.")
    }

    func updateMilestone(id: String, name: String, description: String?) async throws -> LinearMilestone {
        let reply = try await updateMilestoneReply(id: id, name: name, description: description)
        return Self.milestone(reply) ?? LinearMilestone(id: id, name: name, description: description, updatedAt: nil)
    }

    func setIssueMilestone(id: String, milestoneID: String?) async throws {
        try await setIssueMilestoneCall(id: id, milestoneID: milestoneID)
    }

    /// Milestones from a bare list or a `{milestones: [...]}` object.
    static func milestones(_ reply: Any) -> [LinearMilestone] {
        let rows = reply as? [J] ?? (reply as? J)?["milestones"] as? [J] ?? (reply as? J)?["projectMilestones"] as? [J] ?? []
        return rows.compactMap(milestone)
    }

    /// One milestone, bare or wrapped as `{milestone: {...}}`.
    static func milestone(_ reply: Any) -> LinearMilestone? {
        guard let r0 = reply as? J else { return nil }
        let r = r0["milestone"] as? J ?? r0["projectMilestone"] as? J ?? r0
        guard let id = r["id"] as? String ?? r["uuid"] as? String, let name = r["name"] as? String else { return nil }
        return LinearMilestone(id: id, name: name, description: r["description"] as? String, updatedAt: r["updatedAt"] as? String)
    }

    /// The milestone id an issue reply reports, only when it is a UUID (a name alone can't be matched to a Mission).
    static func milestoneID(_ r: J) -> String? {
        for key in ["projectMilestone", "milestone", "projectMilestoneId", "milestoneId"] {
            if let s = r[key] as? String, UUID(uuidString: s) != nil { return s }
            if let o = r[key] as? J, let id = o["id"] as? String ?? o["uuid"] as? String, UUID(uuidString: id) != nil { return id }
        }
        return nil
    }

    func issueTeamStates(issueID: String) async throws -> [LinearState] {
        guard let teamID = (try await call("get_issue", ["id": issueID, "fields": ["teamId"]]) as? J)?["teamId"] as? String else {
            throw LinearError(message: "Linear has no issue \(issueID).")
        }
        return try await states(teamID: teamID)
    }

    func teamStates(teamIDs: [String]) async throws -> [String: [LinearState]] {
        var out: [String: [LinearState]] = [:]
        for id in teamIDs { out[id] = try await states(teamID: id) }
        return out
    }

    func setIssueState(id: String, stateID: String) async throws {
        _ = try await call("save_issue", ["id": id, "state": stateID])
    }

    func createProject(name: String, description: String?, teamIDs: [String]) async throws -> LinearClient.ProjectResult {
        var args: J = ["name": name, "setTeams": teamIDs]
        if let description, !description.isEmpty { args["description"] = description }
        let reply = try await call("save_project", args) as? J ?? [:]
        let p = reply["project"] as? J ?? reply
        if let id = Self.uuid(p) {
            return .init(id: id, name: p["name"] as? String ?? name, url: p["url"] as? String)
        }
        // The reply named the project by its identifier only: look its id up by name (newest first).
        let found = try await call("list_projects", ["query": name, "limit": 10, "orderBy": "createdAt",
                                                     "fields": ["uuid", "name", "url"]]) as? J
        guard let match = (found?["projects"] as? [J] ?? []).first(where: { ($0["name"] as? String) == name }),
              let id = Self.uuid(match) else {
            throw LinearError(message: "Linear did not create the project.")
        }
        return .init(id: id, name: name, url: match["url"] as? String)
    }

    /// No archive tool: the issue moves to its team's Canceled state, which boards hide.
    func archiveIssue(id: String) async throws {
        let states = try await issueTeamStates(issueID: id)
        guard let canceled = states.first(where: { $0.type == "canceled" }) else {
            throw LinearError(message: "Linear's MCP server can't archive issues, and the team has no Canceled state.")
        }
        try await setIssueState(id: id, stateID: canceled.id)
    }

    // MARK: Mapping

    /// The issue's UUID: `uuid`, or `id` when that is already a UUID (the tools put the identifier in `id`).
    static func uuid(_ r: J) -> String? {
        if let u = r["uuid"] as? String { return u }
        if let id = r["id"] as? String, UUID(uuidString: id) != nil { return id }
        return nil
    }

    static func priority(_ value: Any?) -> Int {
        if let n = value as? NSNumber { return n.intValue }
        return ((value as? J)?["value"] as? NSNumber)?.intValue ?? 0
    }

    static func labels(_ value: Any?) -> LinearIssue.Labels {
        let names = (value as? [Any] ?? []).compactMap { $0 as? String ?? ($0 as? J)?["name"] as? String }
        return .init(nodes: names.map { .init(name: $0) })
    }

    static func stateID(_ r: J, in states: [LinearState]) -> String {
        let name = r["status"] as? String ?? ""
        return states.first { $0.name == name }?.id
            ?? states.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id ?? ""
    }

    /// The assignee: a name, or an object with a `name` (and maybe `isMe`). `viewer` is the signed-in user's name,
    /// which tells whether it's them when the reply doesn't say.
    static func assignee(_ value: Any?, viewer: String?) -> LinearIssue.Assignee? {
        if let name = value as? String, !name.isEmpty {
            return .init(name: name, isMe: viewer.map { $0 == name }, avatarUrl: nil)
        }
        guard let object = value as? J, let name = object["name"] as? String, !name.isEmpty else { return nil }
        return .init(name: name, isMe: (object["isMe"] as? Bool) ?? viewer.map { $0 == name },
                     avatarUrl: object["avatarUrl"] as? String)
    }

    static func issue(_ r: J, states: [LinearState], viewer: String? = nil) -> LinearIssue? {
        guard let id = uuid(r), let identifier = r["id"] as? String, let title = r["title"] as? String else { return nil }
        let parent = (r["parentId"] as? String).map { LinearIssue.Parent(id: $0, identifier: $0) }
        let milestone = milestoneID(r)
        return LinearIssue(id: id, identifier: identifier, title: title, description: r["description"] as? String,
                           priority: priority(r["priority"]), url: r["url"] as? String ?? "",
                           updatedAt: r["updatedAt"] as? String ?? "", dueDate: r["dueDate"] as? String, sortOrder: nil,
                           archivedAt: r["archivedAt"] as? String, state: .init(id: stateID(r, in: states)),
                           project: (r["projectId"] as? String).map { .init(id: $0) }, labels: labels(r["labels"]),
                           parent: parent, assignee: assignee(r["assignee"], viewer: viewer),
                           projectMilestone: milestone.map { .init(id: $0) },
                           milestoneUnreported: milestone == nil ? true : nil)
    }

    static func detail(_ r: J, states: [LinearState], comments: LinearIssueDetail.Comments?,
                       viewer: String? = nil) -> LinearIssueDetail? {
        guard let base = issue(r, states: states, viewer: viewer), let teamID = r["teamId"] as? String else { return nil }
        let state = states.first { $0.id == base.state.id }
        let key = base.identifier.split(separator: "-").dropLast().joined(separator: "-")
        return LinearIssueDetail(
            id: base.id, identifier: base.identifier, title: base.title, description: base.description,
            priority: base.priority, url: base.url, updatedAt: base.updatedAt,
            state: .init(id: base.state.id, name: state?.name ?? r["status"] as? String ?? "",
                         type: state?.type ?? r["statusType"] as? String ?? ""),
            team: .init(id: teamID, key: key, name: r["team"] as? String ?? key),
            project: base.project, labels: base.labels, dueDate: base.dueDate, parent: base.parent, comments: comments,
            assignee: base.assignee)
    }

    /// The created or updated issue, read back if the reply leaves out its id, URL or update time.
    private func issueResult(_ reply: Any, fallbackID: String? = nil) async throws -> LinearClient.IssueResult {
        let r = (reply as? J).map { $0["issue"] as? J ?? $0 } ?? [:]
        if let id = Self.uuid(r), let identifier = r["id"] as? String ?? r["identifier"] as? String,
           let url = r["url"] as? String, let updatedAt = r["updatedAt"] as? String {
            return .init(id: id, identifier: identifier, url: url, updatedAt: updatedAt)
        }
        guard let ref = r["id"] as? String ?? r["identifier"] as? String ?? Self.uuid(r) ?? fallbackID,
              let back = try await call("get_issue", ["id": ref, "fields": ["uuid", "url", "updatedAt"]]) as? J,
              let id = Self.uuid(back), let identifier = back["id"] as? String else {
            throw LinearError(message: "Linear did not save the issue.")
        }
        return .init(id: id, identifier: identifier, url: back["url"] as? String ?? "",
                     updatedAt: back["updatedAt"] as? String ?? "")
    }
}
