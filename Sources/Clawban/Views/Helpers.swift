import SwiftUI

extension Color {
    init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

extension Priority {
    var tint: Color {
        switch self {
        case .urgent: .red
        case .high: .orange
        case .medium: .yellow
        case .low: .blue
        case .none: .secondary
        }
    }
}

extension CardAgent {
    var tint: Color {
        if needsInput { return .orange }
        if status.isActive || isBackgroundWorking { return .blue }
        if allPRsDone { return .purple }
        if hasOpenPR { return .green }
        if status.isFinishedBadly { return .red }
        return .secondary
    }

    var symbol: String {
        if needsInput { return "questionmark.bubble.fill" }
        if status.isActive { return "gearshape.2.fill" }
        if isBackgroundWorking { return "hourglass" }
        if allPRsDone { return "arrow.triangle.merge" }
        if hasOpenPR { return "arrow.triangle.pull" }
        if status.isFinishedBadly { return "xmark.octagon.fill" }
        return "checkmark.circle.fill"
    }
}

extension CardAgent {
    /// `tint`, amber like needs-input when it's the user's turn (see `Board.awaitsUser(_:)`).
    func tint(awaitingUser: Bool) -> Color { awaitingUser && !needsInput ? .orange : tint }
    func symbol(awaitingUser: Bool) -> String {
        awaitingUser && !needsInput ? "arrowshape.turn.up.left.fill" : symbol
    }
}

/// The "Your turn" state: the agent finished and handed the work back without a PR.
enum YourTurn {
    static let help = "The agent finished without opening a PR and nothing is running, so the next step is yours. "
        + "It clears when you reply, a PR opens or the card moves to Done. Done with it? Settle the thread "
        + "(right-click the card or use the card panel)."
}

struct AgentPill: View {
    var agent: CardAgent
    /// It's the user's turn: show "Your turn" in amber, like needs-input.
    var awaitingUser = false
    var body: some View {
        let tint = agent.tint(awaitingUser: awaitingUser)
        // A layer-driven spinner while it runs: SwiftUI's own symbol effects redraw the window every frame.
        Label {
            Text(agent.displayState(awaitingUser: awaitingUser))
        } icon: {
            if agent.status.isActive {
                Spinner(color: tint, size: 9, lineWidth: 1.4)
            } else {
                Image(systemName: agent.symbol(awaitingUser: awaitingUser))
            }
        }
            .uiFont(.caption2) { $0.weight(.semibold) }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .help(awaitingUser && !agent.needsInput ? YourTurn.help : "")
    }
}

enum DueFormat {
    static func text(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: .now)
    }
}

let boardSymbols = [
    "house", "cart", "checklist", "hammer", "wrench.and.screwdriver", "briefcase", "book", "dumbbell",
    "leaf", "car", "gift", "airplane", "dollarsign.circle", "heart", "sparkles", "shippingbox",
    "chevron.left.forwardslash.chevron.right", "terminal", "server.rack", "flag", "lightbulb", "star",
]
