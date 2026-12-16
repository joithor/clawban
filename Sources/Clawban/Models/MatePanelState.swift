import Foundation

/// The mate panel's tabs.
enum MatePanelTab: String, Codable, CaseIterable {
    case chat = "Chat", minion = "Minion", canvas = "Canvas"
}

/// How a board's mate panel was left: open or closed, which tab, how wide. Each board has its own.
struct MatePanelState: Codable, Equatable {
    var isOpen = false
    var tab: MatePanelTab = .chat
    /// The width the user dragged it to; nil until they do (the default width applies).
    var width: Double?
    /// The mission the chat is showing; nil is the board's general chat.
    var missionID: UUID?
}

/// Where each board's mate panel state is saved: one JSON dictionary (board id to state) in UserDefaults.
/// Not in store.json, so opening a panel doesn't count as a change to the boards.
enum MatePanelStates {
    static let key = "masterPanelStates"

    static func load(from defaults: UserDefaults) -> [UUID: MatePanelState] {
        guard let raw = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: MatePanelState].self, from: raw) else { return [:] }
        var states: [UUID: MatePanelState] = [:]
        for (id, state) in decoded { if let uuid = UUID(uuidString: id) { states[uuid] = state } }
        return states
    }

    /// Saves `states`, leaving out boards whose panel is as a new board's would be.
    static func save(_ states: [UUID: MatePanelState], to defaults: UserDefaults) {
        var out: [String: MatePanelState] = [:]
        for (id, state) in states where state != MatePanelState() { out[id.uuidString] = state }
        if out.isEmpty { defaults.removeObject(forKey: key); return }
        if let raw = try? JSONEncoder().encode(out) { defaults.set(raw, forKey: key) }
    }
}
