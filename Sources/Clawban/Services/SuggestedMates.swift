import Foundation

/// The Linear projects the user is a member or the lead of that have no board yet, offered in the sidebar as
/// "Suggested mates": one click opens New Board for the project with a mate ready to start.
@MainActor
@Observable
final class SuggestedMates {
    static let dismissedKey = "suggestedMates.dismissed"
    /// Whether the sidebar section is folded up.
    static let collapsedKey = "suggestedMates.collapsed"
    static let interval: Duration = .seconds(900)

    /// Every active project the user is on, as last fetched. `visible(boards:)` filters it.
    private(set) var projects: [LinearMyProject] = []
    private(set) var lastError: String?
    private(set) var dismissed: Set<String>

    @ObservationIgnored private let defaults: UserDefaults
    /// Fetches the projects; replaced in tests.
    @ObservationIgnored var fetch: (_ client: LinearClient) async throws -> [LinearMyProject] = { client in
        try await client.myProjects()
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
    }

    /// The projects to suggest: not dismissed, and not already mirrored by a board.
    func visible(linkedProjectIDs linked: Set<String>) -> [LinearMyProject] {
        Self.suggestions(projects: projects, linkedProjectIDs: linked, dismissed: dismissed)
    }

    static func suggestions(projects: [LinearMyProject], linkedProjectIDs linked: Set<String>,
                            dismissed: Set<String>) -> [LinearMyProject] {
        return projects.filter { !linked.contains($0.id) && !dismissed.contains($0.id) && !$0.teams.nodes.isEmpty }
    }

    /// `client` is nil when Linear isn't connected, which clears the suggestions.
    func refresh(client: LinearClient?) async {
        guard let client else {
            projects = []
            lastError = nil
            return
        }
        do {
            projects = try await fetch(client)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Made-up projects for `-demo`.
    func loadDemo() {
        let team = LinearTeam(id: "demo-team", key: "TRL", name: "Trailhead")
        projects = ["Offline maps", "Billing revamp", "Onboarding checklist"].map {
            LinearMyProject(id: "demo-\($0)", name: $0, url: nil, teams: .init(nodes: [team]))
        }
    }

    func dismiss(_ projectID: String) {
        dismissed.insert(projectID)
        defaults.set(dismissed.sorted(), forKey: Self.dismissedKey)
    }

    func restoreDismissed() {
        dismissed = []
        defaults.removeObject(forKey: Self.dismissedKey)
    }

    /// What New Board starts with for `project`: its first team, and the T3 or Rex workspace of the newest board
    /// on that team that has one, so the mate can start without setup.
    static func prefill(
        for project: LinearMyProject,
        boards: [Board],
        rexEnabled: Bool = RuntimeRegistry.rexEnabled()
    ) -> BoardPrefill {
        let teams = project.teams.nodes
        let onTeam = boards.filter { b in
            let usable = rexEnabled ? b.hasAgentWorkspace : (b.t3 != nil)
            return usable && teams.contains { $0.id == b.linear?.teamID }
        }
        .max { $0.sortOrder < $1.sortOrder }
        let team = onTeam.flatMap { b in teams.first { $0.id == b.linear?.teamID } } ?? teams[0]
        return BoardPrefill(name: project.name, teamID: team.id, projectID: project.id,
                            t3: onTeam?.t3, rex: rexEnabled ? onTeam?.rex : nil, startMate: true)
    }
}

/// A New Board sheet filled in ahead of time (from a suggested mate).
struct BoardPrefill: Identifiable, Hashable {
    var name: String
    var teamID: String
    var projectID: String
    var t3: T3Link?
    var rex: RexWorkspaceLink? = nil
    /// Start a mate (and minion) once the board is made.
    var startMate: Bool
    var id: String { projectID }
}
