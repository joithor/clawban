import Foundation

/// Which cards and PRs to refresh when the app is brought back to the front, and whether to do it at all.
/// Pure, so it's tested without gh or t3.
enum ActivationRefresh {
    /// Least time between two refreshes.
    static let minInterval: TimeInterval = 10
    /// Most gh / t3 processes at once.
    static let maxConcurrent = 4

    static func shouldRun(now: Date, last: Date?, inFlight: Bool) -> Bool {
        if inFlight { return false }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= minInterval
    }

    /// Cards with a thread worth asking their runtime about (missing threads and settled Rex cards stay as they are).
    static func agentTargets(_ cards: [Card]) -> [UUID] {
        cards.filter { card in
            guard let agent = card.agent, agent.status != .missing else { return false }
            if agent.effectiveRuntime == .rex && agent.isSettled { return false }
            return true
        }.map(\.id)
    }

    /// PR urls on `cards`, without repeats, whose state can still change: open, draft or not yet known.
    /// Merged and closed ones stay on the slow schedule.
    static func prTargets(_ cards: [Card], details: (String) -> PRDetails?) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for ref in cards.flatMap({ $0.agent?.pullRequests ?? [] }) {
            guard PRLogic.state(ref, details(ref.url)).isLive, seen.insert(ref.url).inserted else { continue }
            out.append(ref.url)
        }
        return out
    }

    static func chunks<T>(_ items: [T]) -> [[T]] {
        stride(from: 0, to: items.count, by: maxConcurrent).map { Array(items[$0..<min($0 + maxConcurrent, items.count)]) }
    }
}
