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
    /// "Show on board": the board shows only this mission's cards. Follows the chat to another mission, and is
    /// cleared by the Board chat or when the mission is done or cancelled.
    var filterMissionID: UUID?
    /// The mate takes the window instead of the board (the board stays the default).
    var fullView = false
    /// The mission panel above the chat is folded to one line.
    var missionCollapsed = false
    /// The canvas the Canvas tab opens on (a mission's "Canvas" button sets it); nil picks the board's preferred one.
    var canvasID: String?

    /// Shows `id`'s chat (nil: the board's chat). A board filter moves with it to the new mission; the Board chat
    /// clears it.
    mutating func select(missionID id: UUID?) {
        missionID = id
        if filterMissionID != nil { filterMissionID = id }
    }

    /// Clears the filter when its mission isn't one of `open` any more (done, cancelled or gone).
    mutating func dropFilter(unlessIn open: Set<UUID>) {
        if let f = filterMissionID, !open.contains(f) { filterMissionID = nil }
    }
}

extension MatePanelState {
    /// Every field has a default, so state saved by an older version (without the newer fields) still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        isOpen = try c.decodeIfPresent(Bool.self, forKey: .isOpen) ?? false
        tab = (try? c.decodeIfPresent(MatePanelTab.self, forKey: .tab)) ?? .chat
        width = try c.decodeIfPresent(Double.self, forKey: .width)
        missionID = try c.decodeIfPresent(UUID.self, forKey: .missionID)
        filterMissionID = try c.decodeIfPresent(UUID.self, forKey: .filterMissionID)
        fullView = try c.decodeIfPresent(Bool.self, forKey: .fullView) ?? false
        missionCollapsed = try c.decodeIfPresent(Bool.self, forKey: .missionCollapsed) ?? false
        canvasID = try c.decodeIfPresent(String.self, forKey: .canvasID)
    }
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
