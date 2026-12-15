import Foundation

/// "Switch Thread…": point a card at another of its T3 threads, e.g. one left running after the card was linked
/// to a later start. The offered threads are the card's past threads and threads with the same title as its
/// current one (Clawban starts every thread for a card with the same `[🦞 board] …` title), never one a mate or
/// another card holds.
enum ThreadSwitch {
    /// The most past threads a card keeps.
    static let historyLimit = 20

    /// `history` with `threadID` added last (moved there if already in it), minus `current`, capped.
    static func remember(_ threadID: String, in history: [String]?, current: String?) -> [String] {
        let key = T3Import.key(threadID)
        var out = (history ?? []).filter { T3Import.key($0) != key }
        out.append(threadID)
        if let current { out.removeAll { T3Import.key($0) == T3Import.key(current) } }
        return Array(out.suffix(historyLimit))
    }

    /// The threads to offer for `card`, running or waiting ones first, then newest. Sub-threads are left out.
    static func candidates(for card: Card, threads: [T3ThreadSummary], data: AppData) -> [T3ThreadSummary] {
        let claims = T3Import.claims(data)
        let currentKey = card.agent.map { T3Import.key($0.threadID) }
        let past = Set((card.pastThreadIDs ?? []).map(T3Import.key))
        let title = card.agent?.threadTitle.map(ThreadTitle.stripped).flatMap { $0.isEmpty ? nil : $0 }
        return threads
            .filter { t in
                let key = T3Import.key(t.id)
                guard key != currentKey, t.parentThreadID == nil else { return false }
                switch claims[key] {
                case .mate: return false
                case .card(let cardID, _, _) where cardID != card.id: return false
                default: break
                }
                return past.contains(key) || (title != nil && ThreadTitle.stripped(t.title) == title)
            }
            .sorted { a, b in
                let la = live(a), lb = live(b)
                if la != lb { return la }
                return (a.updatedAt ?? a.createdAt ?? .distantPast) > (b.updatedAt ?? b.createdAt ?? .distantPast)
            }
    }

    private static func live(_ t: T3ThreadSummary) -> Bool { T3Import.agent(for: t).isLive }

    /// The card's agent once switched to `thread`. Clawban's mark stays as it was: a thread Clawban started (and
    /// titled) is already marked, and one the user started is never renamed.
    static func agent(switchingTo thread: T3ThreadSummary, from old: CardAgent?) -> CardAgent {
        var agent = T3Import.agent(for: thread)
        agent.titlePrefixed = old?.titlePrefixed == nil ? nil : true
        return agent
    }
}
