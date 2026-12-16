import Foundation

struct LinearError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

struct GraphQLEnvelope<T: Decodable>: Decodable {
    struct GQLError: Decodable { var message: String }
    var data: T?
    var errors: [GQLError]?
}

struct LinearTeam: Decodable, Identifiable, Hashable {
    var id: String
    var key: String
    var name: String
}

struct LinearProject: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var state: String?
}

/// A project the user is a member or the lead of (`myProjects`), with the teams it belongs to.
struct LinearMyProject: Decodable, Identifiable, Hashable {
    struct Teams: Decodable, Hashable { var nodes: [LinearTeam] }
    var id: String
    var name: String
    var url: String?
    var teams: Teams
}

struct LinearState: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var type: String
    var position: Double
    var color: String?
}

/// A project milestone, the Linear side of a Mission.
struct LinearMilestone: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var description: String?
    var updatedAt: String?
}

/// What an issue write does to the issue's project milestone: leave it, move it to one, or take it out of any.
enum LinearMilestoneChange: Equatable {
    case keep
    case set(String)
    case clear
}

struct LinearIssue: Decodable, Identifiable {
    struct Ref: Decodable { var id: String }
    /// The issue this one is a sub-issue of.
    struct Parent: Decodable, Hashable { var id: String; var identifier: String }
    struct Labels: Decodable {
        struct L: Decodable { var name: String }
        var nodes: [L]
    }
    var id: String
    var identifier: String
    var title: String
    var description: String?
    var priority: Int
    var url: String
    var updatedAt: String
    var dueDate: String?
    var sortOrder: Double?
    var archivedAt: String?
    var state: Ref
    var project: Ref?
    var labels: Labels?
    /// Nil for a top-level issue (and when a response leaves it out).
    var parent: Parent?
    /// Nil when unassigned (and when a response leaves it out).
    var assignee: Assignee?
    /// The project milestone the issue belongs to (GraphQL only reports it when asked for).
    var projectMilestone: Ref?
    /// Set by the MCP backend when its reply carried no milestone we could read: that is "unknown", not "cleared".
    /// Nil from GraphQL, which always says.
    var milestoneUnreported: Bool?
}

extension LinearIssue {
    /// Who the issue is assigned to. `isMe` is Linear's flag for the signed-in user.
    struct Assignee: Decodable, Hashable {
        var name: String
        var isMe: Bool?
        var avatarUrl: String?
    }
}

extension CardAssignee {
    /// The card's copy of an issue's assignee; nil when the issue is unassigned.
    init?(_ assignee: LinearIssue.Assignee?) {
        guard let assignee, !assignee.name.isEmpty else { return nil }
        self.init(name: assignee.name, isYou: assignee.isMe == true, avatarURL: assignee.avatarUrl)
    }
}

/// One issue in full, for importing it as a card or using it as an agent prompt.
struct LinearIssueDetail: Decodable, Identifiable {
    struct Team: Decodable { var id: String; var key: String; var name: String }
    struct State: Decodable { var id: String; var name: String; var type: String }
    struct Comment: Decodable {
        struct User: Decodable { var name: String }
        var body: String
        var createdAt: String
        var user: User?
    }
    struct Comments: Decodable { var nodes: [Comment] }
    var id: String
    var identifier: String
    var title: String
    var description: String?
    var priority: Int
    var url: String
    var updatedAt: String
    var state: State
    var team: Team
    var project: LinearIssue.Ref?
    var labels: LinearIssue.Labels?
    /// "2026-12-31". Optional: older fixtures and responses may leave it out.
    var dueDate: String?
    /// The issue this one is a sub-issue of; nil for a top-level one.
    var parent: LinearIssue.Parent?
    /// Only fetched when asked for.
    var comments: Comments?
    /// Nil when unassigned.
    var assignee: LinearIssue.Assignee?

    var labelNames: [String] { labels?.nodes.map(\.name) ?? [] }
}

/// A `searchIssues` hit: enough to pick one from a list.
struct LinearIssueHit: Decodable, Identifiable, Hashable {
    struct State: Decodable, Hashable { var name: String }
    struct Ref: Decodable, Hashable { var id: String }
    var id: String
    var identifier: String
    var title: String
    var state: State?
    /// For narrowing hits to a board's team and project.
    var team: Ref?
    var project: Ref?
}

/// How the app talks to Linear: a personal API key (GraphQL API), or the tokens from signing in through Linear's MCP
/// server (its tools, see `LinearMCPClient`).
enum LinearAuth {
    case apiKey(String)
    case oauth(LinearOAuthSession)
}

/// Minimal client for Linear: GraphQL with an API key, the MCP server's tools with a sign-in.
struct LinearClient {
    var auth: LinearAuth
    var session: URLSession = .shared
    static let endpoint = URL(string: "https://api.linear.app/graphql")!

    init(auth: LinearAuth, session: URLSession = .shared) {
        self.auth = auth
        self.session = session
    }

    init(apiKey: String, session: URLSession = .shared) {
        self.init(auth: .apiKey(apiKey), session: session)
    }

    /// Set when signed in through Linear's MCP server: its tokens only work there, so every call goes through its tools.
    var mcp: LinearMCPClient? {
        if case .oauth(let s) = auth { return LinearMCPClient(auth: s, session: session) }
        return nil
    }

    func query<T: Decodable>(_ query: String, variables: [String: Any] = [:], as: T.Type) async throws -> T {
        guard case .apiKey(let key) = auth else {
            throw LinearError(message: "Linear's GraphQL API needs an API key; a sign-in goes through the MCP server.")
        }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        request.timeoutInterval = 30

        let (body, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        let envelope: GraphQLEnvelope<T>
        do {
            envelope = try JSONDecoder().decode(GraphQLEnvelope<T>.self, from: body)
        } catch {
            if status == 401 || status == 400 && String(decoding: body, as: UTF8.self).contains("authentication") {
                throw LinearError(message: "Linear rejected the API key.")
            }
            throw LinearError(message: "Linear returned HTTP \(status): \(String(decoding: body.prefix(300), as: UTF8.self))")
        }
        if let errors = envelope.errors, !errors.isEmpty {
            throw LinearError(message: errors.map(\.message).joined(separator: "; "))
        }
        guard let data = envelope.data else { throw LinearError(message: "Linear returned no data (HTTP \(status)).") }
        return data
    }

    // MARK: Reads

    func viewerName() async throws -> String {
        if let mcp { return try await mcp.viewerName() }
        struct R: Decodable { struct V: Decodable { var name: String; var email: String? }; var viewer: V }
        return try await query("query { viewer { name email } }", as: R.self).viewer.name
    }

    func teams() async throws -> [LinearTeam] {
        if let mcp { return try await mcp.teams() }
        struct R: Decodable { struct C: Decodable { var nodes: [LinearTeam] }; var teams: C }
        return try await query("query { teams(first: 100) { nodes { id key name } } }", as: R.self)
            .teams.nodes.sorted { $0.name < $1.name }
    }

    func projects(teamID: String) async throws -> [LinearProject] {
        if let mcp { return try await mcp.projects(teamID: teamID) }
        struct R: Decodable {
            struct T: Decodable { struct C: Decodable { var nodes: [LinearProject] }; var projects: C }
            var team: T
        }
        let q = """
        query($id: String!) { team(id: $id) { projects(first: 100, orderBy: updatedAt) { nodes { id name state } } } }
        """
        return try await query(q, variables: ["id": teamID], as: R.self).team.projects.nodes
    }

    /// Projects the signed-in user is a member or the lead of that aren't completed or canceled, with their teams.
    func myProjects() async throws -> [LinearMyProject] {
        if let mcp { return try await mcp.myProjects() }
        struct R: Decodable {
            struct C: Decodable {
                struct P: Decodable { var hasNextPage: Bool; var endCursor: String? }
                var nodes: [LinearMyProject]
                var pageInfo: P
            }
            var projects: C
        }
        let q = """
        query($filter: ProjectFilter, $after: String) {
          projects(first: 100, after: $after, filter: $filter, orderBy: updatedAt) {
            nodes { id name url teams(first: 10) { nodes { id key name } } }
            pageInfo { hasNextPage endCursor }
          }
        }
        """
        let me: [String: Any] = ["isMe": ["eq": true]]
        let filter: [String: Any] = [
            "or": [["members": ["some": me]], ["lead": me]],
            "completedAt": ["null": true],
            "canceledAt": ["null": true],
        ]
        var all: [LinearMyProject] = []
        var after: String?
        for _ in 0..<5 {
            var vars: [String: Any] = ["filter": filter]
            if let after { vars["after"] = after }
            let page = try await query(q, variables: vars, as: R.self).projects
            all += page.nodes
            guard page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor else { break }
            after = cursor
        }
        return all
    }

    func states(teamID: String) async throws -> [LinearState] {
        if let mcp { return try await mcp.states(teamID: teamID) }
        struct R: Decodable {
            struct T: Decodable { struct C: Decodable { var nodes: [LinearState] }; var states: C }
            var team: T
        }
        let q = """
        query($id: String!) { team(id: $id) { states(first: 100) { nodes { id name type position color } } } }
        """
        return try await query(q, variables: ["id": teamID], as: R.self).team.states.nodes
            .sorted { $0.position < $1.position }
    }

    /// All non-archived issues of a team, optionally limited to one project.
    func issues(teamID: String, projectID: String?) async throws -> [LinearIssue] {
        if let mcp { return try await mcp.issues(teamID: teamID, projectID: projectID) }
        struct R: Decodable {
            struct C: Decodable {
                struct P: Decodable { var hasNextPage: Bool; var endCursor: String? }
                var nodes: [LinearIssue]
                var pageInfo: P
            }
            var issues: C
        }
        let q = """
        query($filter: IssueFilter, $after: String) {
          issues(first: 100, after: $after, filter: $filter) {
            nodes {
              id identifier title description priority url updatedAt dueDate sortOrder archivedAt
              state { id } project { id } projectMilestone { id } labels { nodes { name } } parent { id identifier } assignee { name isMe avatarUrl }
            }
            pageInfo { hasNextPage endCursor }
          }
        }
        """
        var filter: [String: Any] = ["team": ["id": ["eq": teamID]]]
        if let projectID { filter["project"] = ["id": ["eq": projectID]] }

        var all: [LinearIssue] = []
        var after: String?
        for _ in 0..<20 { // cap at 2,000 issues
            var vars: [String: Any] = ["filter": filter]
            if let after { vars["after"] = after }
            let page = try await query(q, variables: vars, as: R.self).issues
            all += page.nodes
            guard page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor else { break }
            after = cursor
        }
        return all
    }

    /// Open issues assigned to the signed-in user that are due on `day` ("yyyy-MM-dd"), or on or before it with
    /// `includeOverdue`. Completed and canceled issues are left out.
    func dueIssues(day: String, includeOverdue: Bool) async throws -> [LinearIssueDetail] {
        if let mcp { return try await mcp.dueIssues(day: day, includeOverdue: includeOverdue) }
        struct R: Decodable {
            struct C: Decodable {
                struct P: Decodable { var hasNextPage: Bool; var endCursor: String? }
                var nodes: [LinearIssueDetail]
                var pageInfo: P
            }
            var issues: C
        }
        let q = """
        query($filter: IssueFilter, $after: String) {
          issues(first: 100, after: $after, filter: $filter) {
            nodes {
              id identifier title description priority url updatedAt dueDate
              state { id name type } team { id key name } project { id } labels { nodes { name } } parent { id identifier } assignee { name isMe avatarUrl }
            }
            pageInfo { hasNextPage endCursor }
          }
        }
        """
        let filter: [String: Any] = [
            "assignee": ["isMe": ["eq": true]],
            "dueDate": [includeOverdue ? "lte" : "eq": day],
            "state": ["type": ["nin": ["completed", "canceled"]]],
        ]
        var all: [LinearIssueDetail] = []
        var after: String?
        for _ in 0..<5 {
            var vars: [String: Any] = ["filter": filter]
            if let after { vars["after"] = after }
            let page = try await query(q, variables: vars, as: R.self).issues
            all += page.nodes
            guard page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor else { break }
            after = cursor
        }
        return all
    }

    /// One issue by id or identifier (Linear's `issue(id:)` takes either). With `comments`, its comments too.
    func issue(idOrIdentifier: String, comments: Bool = false) async throws -> LinearIssueDetail {
        if let mcp { return try await mcp.issue(idOrIdentifier: idOrIdentifier, comments: comments) }
        struct R: Decodable { var issue: LinearIssueDetail? }
        let q = """
        query($id: String!, $withComments: Boolean!) {
          issue(id: $id) {
            id identifier title description priority url updatedAt dueDate
            state { id name type } team { id key name } project { id } labels { nodes { name } } parent { id identifier } assignee { name isMe avatarUrl }
            comments(first: 50) @include(if: $withComments) { nodes { body createdAt user { name } } }
          }
        }
        """
        guard let issue = try await query(q, variables: ["id": idOrIdentifier, "withComments": comments], as: R.self).issue else {
            throw LinearError(message: "Linear has no issue \(idOrIdentifier).")
        }
        return issue
    }

    /// Full-text issue search, best matches first.
    func searchIssues(_ term: String, first: Int = 10) async throws -> [LinearIssueHit] {
        if let mcp { return try await mcp.searchIssues(term, first: first) }
        struct R: Decodable { struct C: Decodable { var nodes: [LinearIssueHit] }; var searchIssues: C }
        let q = """
        query($term: String!, $first: Int) { searchIssues(term: $term, first: $first) { nodes { id identifier title state { name } team { id } project { id } } } }
        """
        return try await query(q, variables: ["term": term, "first": first], as: R.self).searchIssues.nodes
    }

    // MARK: Writes

    struct IssueResult: Decodable {
        var id: String
        var identifier: String
        var url: String
        var updatedAt: String
    }

    func createIssue(teamID: String, projectID: String?, stateID: String?, title: String,
                     description: String, priority: Int, dueDate: String?,
                     milestone: LinearMilestoneChange = .keep) async throws -> IssueResult {
        if let mcp {
            return try await mcp.createIssue(teamID: teamID, projectID: projectID, stateID: stateID, title: title,
                                             description: description, priority: priority, dueDate: dueDate,
                                             milestone: milestone)
        }
        struct R: Decodable { struct P: Decodable { var success: Bool; var issue: IssueResult? }; var issueCreate: P }
        var input: [String: Any] = ["teamId": teamID, "title": title, "priority": priority]
        if !description.isEmpty { input["description"] = description }
        if let projectID { input["projectId"] = projectID }
        if let stateID { input["stateId"] = stateID }
        if let dueDate { input["dueDate"] = dueDate }
        Self.apply(milestone, to: &input)
        let q = """
        mutation($input: IssueCreateInput!) { issueCreate(input: $input) { success issue { id identifier url updatedAt } } }
        """
        let r = try await query(q, variables: ["input": input], as: R.self).issueCreate
        guard r.success, let issue = r.issue else { throw LinearError(message: "Linear did not create the issue.") }
        return issue
    }

    /// `teamID` / `projectID` re-home the issue (a card moved to another board); `clearProject` takes it out of its
    /// project (when it changes team and the new board has none). Left alone when nil / false.
    func updateIssue(id: String, stateID: String?, title: String, description: String,
                     priority: Int, dueDate: String?, teamID: String? = nil, projectID: String? = nil,
                     clearProject: Bool = false,
                     milestone: LinearMilestoneChange = .keep) async throws -> IssueResult {
        if let mcp {
            return try await mcp.updateIssue(id: id, stateID: stateID, title: title, description: description,
                                             priority: priority, dueDate: dueDate, teamID: teamID,
                                             projectID: projectID, clearProject: clearProject, milestone: milestone)
        }
        struct R: Decodable { struct P: Decodable { var success: Bool; var issue: IssueResult? }; var issueUpdate: P }
        var input: [String: Any] = ["title": title, "description": description, "priority": priority,
                                    "dueDate": dueDate ?? NSNull()]
        if let stateID { input["stateId"] = stateID }
        if let teamID { input["teamId"] = teamID }
        if let projectID { input["projectId"] = projectID } else if clearProject { input["projectId"] = NSNull() }
        Self.apply(milestone, to: &input)
        let q = """
        mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success issue { id identifier url updatedAt } } }
        """
        let r = try await query(q, variables: ["id": id, "input": input], as: R.self).issueUpdate
        guard r.success, let issue = r.issue else { throw LinearError(message: "Linear did not update the issue.") }
        return issue
    }

    /// `projectMilestoneId` in an issue input: absent for keep, null for clear.
    static func apply(_ change: LinearMilestoneChange, to input: inout [String: Any]) {
        switch change {
        case .keep: break
        case .set(let id): input["projectMilestoneId"] = id
        case .clear: input["projectMilestoneId"] = NSNull()
        }
    }

    // MARK: Milestones

    /// A project's milestones and its URL.
    func projectMilestones(projectID: String) async throws -> (url: String?, milestones: [LinearMilestone]) {
        if let mcp { return try await mcp.projectMilestones(projectID: projectID) }
        struct R: Decodable {
            struct P: Decodable {
                struct C: Decodable { var nodes: [LinearMilestone] }
                var url: String?
                var projectMilestones: C
            }
            var project: P
        }
        let q = """
        query($id: String!) { project(id: $id) { url projectMilestones(first: 100) { nodes { id name description updatedAt } } } }
        """
        let p = try await query(q, variables: ["id": projectID], as: R.self).project
        return (p.url, p.projectMilestones.nodes)
    }

    func createMilestone(projectID: String, name: String, description: String?) async throws -> LinearMilestone {
        if let mcp { return try await mcp.createMilestone(projectID: projectID, name: name, description: description) }
        struct R: Decodable { struct P: Decodable { var success: Bool; var projectMilestone: LinearMilestone? }; var projectMilestoneCreate: P }
        var input: [String: Any] = ["projectId": projectID, "name": name]
        if let description { input["description"] = description }
        let q = """
        mutation($input: ProjectMilestoneCreateInput!) { projectMilestoneCreate(input: $input) { success projectMilestone { id name description updatedAt } } }
        """
        let r = try await query(q, variables: ["input": input], as: R.self).projectMilestoneCreate
        guard r.success, let m = r.projectMilestone else { throw LinearError(message: "Linear did not create the milestone.") }
        return m
    }

    func updateMilestone(id: String, name: String, description: String?) async throws -> LinearMilestone {
        if let mcp { return try await mcp.updateMilestone(id: id, name: name, description: description) }
        struct R: Decodable { struct P: Decodable { var success: Bool; var projectMilestone: LinearMilestone? }; var projectMilestoneUpdate: P }
        var input: [String: Any] = ["name": name]
        if let description { input["description"] = description }
        let q = """
        mutation($id: String!, $input: ProjectMilestoneUpdateInput!) { projectMilestoneUpdate(id: $id, input: $input) { success projectMilestone { id name description updatedAt } } }
        """
        let r = try await query(q, variables: ["id": id, "input": input], as: R.self).projectMilestoneUpdate
        guard r.success, let m = r.projectMilestone else { throw LinearError(message: "Linear did not update the milestone.") }
        return m
    }

    /// Only move an issue into a milestone (or out of any, with nil).
    func setIssueMilestone(id: String, milestoneID: String?) async throws {
        if let mcp { return try await mcp.setIssueMilestone(id: id, milestoneID: milestoneID) }
        struct R: Decodable { struct P: Decodable { var success: Bool }; var issueUpdate: P }
        let q = """
        mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }
        """
        let r = try await query(q, variables: ["id": id, "input": ["projectMilestoneId": milestoneID.map { $0 as Any } ?? NSNull()]], as: R.self).issueUpdate
        guard r.success else { throw LinearError(message: "Linear did not update the issue.") }
    }

    /// The workflow states of the team that owns `issueID`, in board order.
    func issueTeamStates(issueID: String) async throws -> [LinearState] {
        if let mcp { return try await mcp.issueTeamStates(issueID: issueID) }
        struct R: Decodable {
            struct I: Decodable {
                struct T: Decodable { struct C: Decodable { var nodes: [LinearState] }; var states: C }
                var team: T
            }
            var issue: I
        }
        let q = """
        query($id: String!) { issue(id: $id) { team { states(first: 100) { nodes { id name type position color } } } } }
        """
        return try await query(q, variables: ["id": issueID], as: R.self).issue.team.states.nodes
            .sorted { $0.position < $1.position }
    }

    /// The workflow states of each of the given teams, in the team's order.
    func teamStates(teamIDs: [String]) async throws -> [String: [LinearState]] {
        if let mcp { return try await mcp.teamStates(teamIDs: teamIDs) }
        struct R: Decodable {
            struct T: Decodable { struct C: Decodable { var nodes: [LinearState] }; var states: C }
            var team: T
        }
        let q = """
        query($id: String!) { team(id: $id) { states(first: 100) { nodes { id name type position color } } } }
        """
        var out: [String: [LinearState]] = [:]
        for id in teamIDs {
            out[id] = try await query(q, variables: ["id": id], as: R.self).team.states.nodes.sorted { $0.position < $1.position }
        }
        return out
    }

    /// Only change the workflow state of an issue.
    func setIssueState(id: String, stateID: String) async throws {
        if let mcp { return try await mcp.setIssueState(id: id, stateID: stateID) }
        struct R: Decodable { struct P: Decodable { var success: Bool }; var issueUpdate: P }
        let q = """
        mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }
        """
        let r = try await query(q, variables: ["id": id, "input": ["stateId": stateID]], as: R.self).issueUpdate
        guard r.success else { throw LinearError(message: "Linear did not update the issue.") }
    }

    struct ProjectResult: Decodable {
        var id: String
        var name: String
        var url: String?
    }

    func createProject(name: String, description: String?, teamIDs: [String]) async throws -> ProjectResult {
        if let mcp { return try await mcp.createProject(name: name, description: description, teamIDs: teamIDs) }
        struct R: Decodable { struct P: Decodable { var success: Bool; var project: ProjectResult? }; var projectCreate: P }
        var input: [String: Any] = ["name": name, "teamIds": teamIDs]
        if let description, !description.isEmpty { input["description"] = description }
        let q = """
        mutation($input: ProjectCreateInput!) { projectCreate(input: $input) { success project { id name url } } }
        """
        let r = try await query(q, variables: ["input": input], as: R.self).projectCreate
        guard r.success, let project = r.project else { throw LinearError(message: "Linear did not create the project.") }
        return project
    }

    func archiveIssue(id: String) async throws {
        if let mcp { return try await mcp.archiveIssue(id: id) }
        struct R: Decodable { struct P: Decodable { var success: Bool }; var issueArchive: P }
        let q = "mutation($id: String!) { issueArchive(id: $id) { success } }"
        _ = try await query(q, variables: ["id": id], as: R.self)
    }
}

enum LinearDates {
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        return fastUTC(s) ?? fractional.date(from: s) ?? plain.date(from: s)
    }

    /// Linear's timestamps are always `yyyy-MM-ddTHH:mm:ss(.fff)Z`. Parsed by hand: a sync parses one per
    /// issue on the main thread, and NSISO8601DateFormatter made that a visible hitch on big boards.
    static func fastUTC(_ s: String) -> Date? {
        let b = Array(s.utf8)
        guard b.count >= 20, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58, b.last == 90 else { return nil }
        func num(_ i: Int, _ n: Int) -> Int? {
            var v = 0
            for k in i..<(i + n) { let d = Int(b[k]) - 48; guard (0...9).contains(d) else { return nil }; v = v * 10 + d }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2),
              let sec = num(17, 2), (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, sec < 61 else { return nil }
        var frac = 0.0
        if b.count > 20 {
            guard b[19] == 46, b.count > 21 else { return nil }
            var scale = 0.1
            for k in 20..<(b.count - 1) {
                let digit = Int(b[k]) - 48
                guard (0...9).contains(digit) else { return nil }
                frac += Double(digit) * scale; scale /= 10
            }
        } else if b[19] != 90 { return nil }
        // Days from civil (Howard Hinnant's algorithm).
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        return Date(timeIntervalSince1970: Double(days * 86400 + h * 3600 + mi * 60 + sec) + frac)
    }

    /// Linear's TimelessDate: yyyy-MM-dd in the user's calendar.
    static func day(_ date: Date?) -> String? {
        guard let date else { return nil }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func fromDay(_ s: String?) -> Date? {
        guard let s else { return nil }
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }
}
