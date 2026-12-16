import SwiftUI

/// Why a card stays where it is although its agent may have opened a PR: the run is still going, or T3 still holds
/// the thread for background work (watching the PR's checks, a subagent…), which T3 shows as "Waiting · …".
/// Cards move on (e.g. to In Review) only once `CardAgent.isWorking` turns false; this says so on the card.
enum AgentHold {
    struct Reason: Equatable {
        /// Short line next to the spinner, e.g. `Watching PR #25296` or `Agent working`.
        var text: String
        /// Hover text: what it's waiting on and where the card goes next.
        var help: String
        /// A run is going (the view adds the elapsed time), rather than background work after the run.
        var running: Bool
    }

    /// The hold, or nil when the agent isn't working or needs the user (needs-input takes precedence).
    /// - Parameters:
    ///   - column: the card's current column name, e.g. `Doing`.
    ///   - nextColumn: where the card moves once the agent is done (the board's review column for an open PR),
    ///     or nil when cards don't move on their own.
    static func reason(_ agent: CardAgent, column: String?, nextColumn: String?) -> Reason? {
        guard !agent.needsInput, agent.isWorking else { return nil }
        let stays = "Stays in \(column ?? "this column") until the agent is done"
        let next = nextColumn.map { "Moves to \($0) when it finishes." } ?? "Ready for you when it finishes."
        let prs = agent.pullRequests.filter { $0.state == "open" }.map { PRLogic.numberLabel($0.number) }
        if agent.status.isActive {
            let whereRunning = agent.effectiveRuntime == .rex ? "Rex" : "T3"
            let because = prs.isEmpty ? "the agent is running in \(whereRunning)."
                : "the agent is still running in \(whereRunning), though "
                    + (prs.count > 1 ? "PRs \(prs.joined(separator: ", ")) are" : "PR \(prs[0]) is") + " open."
            return Reason(text: "Agent working", help: "\(stays): \(because) \(next)", running: true)
        }
        let label = agent.backgroundWork ?? T3BackgroundWork.fallbackLabel
        return Reason(text: label, help: "\(stays): T3 shows the thread as Waiting · \(t3Wording(label)). \(next)",
                      running: false)
    }

    /// `Watching PR #1` → `Watching pull request #1`, as T3's sidebar words it.
    static func t3Wording(_ label: String) -> String {
        label.replacingOccurrences(of: "Watching PRs ", with: "Watching pull requests ")
            .replacingOccurrences(of: "Watching PR ", with: "Watching pull request ")
    }

    /// The column the card moves to once the agent is done, or nil when it doesn't move on its own.
    static func nextColumn(_ agent: CardAgent, board: Board, autoMove: Bool) -> String? {
        guard autoMove else { return nil }
        if agent.allPRsDone { return board.column(for: .done)?.name }
        if agent.hasOpenPR { return board.column(for: .review)?.name }
        return nil
    }
}

/// The agent's claw + what the agent is still doing, with the reason on hover.
struct AgentHoldLine: View {
    var reason: AgentHold.Reason
    var startedAt: Date

    var body: some View {
        HStack(spacing: 6) {
            AgentClaw(working: reason.running, color: reason.running ? Theme.working : Theme.textDim)
            if reason.running {
                // Ticks once a minute, on the minute since the start: a per-second tick re-rendered and re-laid
                // out every card's canvas each second.
                TimelineView(.periodic(from: startedAt, by: 60)) { ctx in
                    Text("\(reason.text) · \(Elapsed.minutes(ctx.date.timeIntervalSince(startedAt)))").monospacedDigit()
                }
            } else {
                Text(verbatim: reason.text).lineLimit(1)
            }
        }
        .foregroundStyle(reason.running ? Theme.working : Theme.textDim)
        .contentShape(Rectangle())
        .help(reason.help)
    }
}
