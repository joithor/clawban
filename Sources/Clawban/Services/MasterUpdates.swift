import Foundation

/// Versioned changes to the master and minion instructions. A running thread only ever sees its starting prompt, so
/// when `MasterSession.prompt` gains something, add an entry here and bump `currentVersion`: `AgentMonitor` then sends
/// every master and minion below it one `[Clawban]` message with what changed for its role.
/// Threads Clawban starts get `currentVersion` (their prompt already has it all); adopted threads have nil (version 0).
@MainActor
enum MasterUpdates {
    struct Entry {
        var version: Int
        /// Whether a thread in `role` on `board` needs this entry.
        var applies: (_ board: Board, _ role: MasterSession.Role) -> Bool
        var text: String
    }

    static let currentVersion = 7

    static let entries: [Entry] = [
        Entry(version: 1, applies: { _, role in role != .minion }, text: MasterSession.drawInChat),
        Entry(version: 1, applies: { _, _ in true }, text: canvas),
        Entry(version: 1, applies: { _, role in role == .masterWithMinion }, text: minionSplit),
        // Only the thread that gets the board's events hears about new ones.
        Entry(version: 2, applies: { _, role in role != .masterWithMinion }, text: "**More `[Clawban]` events.** " + MasterSession.outsideSignals),
        Entry(version: 3, applies: { _, role in role != .masterWithMinion }, text: "**Subtasks.** " + MasterSession.subtasksGuidance),
        // The Inbox replaces [Minion] messages; masters draw what they tell the user.
        Entry(version: 4, applies: { _, role in role == .master }, text: MasterSession.drawInChat),
        Entry(version: 4, applies: { _, role in role == .masterWithMinion },
              text: "**The Inbox.** " + MasterSession.masterInbox + "\n\n" + MasterSession.drawInChat),
        Entry(version: 4, applies: { _, role in role == .minion }, text: MasterSession.minionAndMaster),
        // The master triages the Inbox itself; the minion writes shorter items.
        Entry(version: 5, applies: { _, role in role == .masterWithMinion },
              text: "**You triage the Inbox.** Instead of a digest to relay, Clawban now sends you a `[Clawban] Inbox "
                  + "triage` message soon after items arrive and the chat is quiet. "
                  + MasterSession.inboxTriage(inboxLink: "the inbox link in that message")
                  + " Answers you settle yourself go to the minion as `[Master] Re: …`."),
        Entry(version: 5, applies: { _, role in role == .minion }, text: MasterSession.inboxWriting),
        // Napkin sketches: `clawban_sketch` and the Inbox's `sketch`.
        Entry(version: 6, applies: { _, role in role != .minion }, text: MasterSession.sketchFirst),
        Entry(version: 6, applies: { _, role in role == .minion }, text: MasterSession.sketchInbox),
        // Cards with more to do than their PR: auto_move off, unsettle.
        Entry(version: 7, applies: { _, _ in true }, text: MasterSession.multiStepCards),
    ]

    /// The role a board's coordinator thread plays, or nil when it is neither the board's master nor its minion.
    static func role(of threadID: String, on board: Board) -> MasterSession.Role? {
        if board.minion?.threadID == threadID { return .minion }
        if board.master?.threadID == threadID { return board.minion == nil ? .master : .masterWithMinion }
        return nil
    }

    /// What a thread told up to `version` still needs, in order.
    static func pending(since version: Int?, board: Board, role: MasterSession.Role) -> [Entry] {
        entries.filter { $0.version > (version ?? 0) && $0.version <= currentVersion && $0.applies(board, role) }
    }

    /// The one message for a thread at `version`, or nil when nothing applies to it (it's then just marked current).
    static func message(since version: Int?, board: Board, role: MasterSession.Role) -> String? {
        let all = pending(since: version, board: board, role: role)
        // An entry a later one repeats (v1's drawing rule, rewritten in v4) is sent once, in its newer place.
        let items = all.enumerated().filter { i, e in !all[(i + 1)...].contains { $0.text.contains(e.text) } }.map(\.element)
        guard !items.isEmpty else { return nil }
        let who = role == .minion ? "minion" : "master"
        let list = items.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: "\n\n")
        return "[Clawban] Your instructions as this board's \(who) have been updated. What changed:\n\n" + list
            + "\n\nThese replace anything older in your starting instructions. Reply in one line to confirm."
    }

    // MARK: Version 1

    static let canvas = """
    **Your canvas.** You have your own canvas inside Clawban: an HTML page you publish with `clawban_canvas_publish` \
    {board, html, title?, id?, data?}; pass the same `id` to update it (`clawban_canvas_get`, `clawban_canvas_list` and \
    `clawban_canvas_delete` manage it). Clawban shows it in the master panel's Canvas tab and inline in the chat. Keep \
    one canvas per board and keep it current after every meaningful change and every `[Clawban]` event: where the \
    project stands, what is running, what is waiting on the user (a short "what I need from you" callout at the top), \
    what is blocked and by what, with a flow or dependency diagram of the plan and small charts. Read live card data \
    from `clawban.board` in the page (it updates itself) instead of copying it in, and write your own analysis and \
    diagrams around it; the tool's description lists the page's helpers. If Grafana is set up, check a query with \
    `clawban_grafana_query` (`clawban_grafana_datasources` lists the sources), then declare it in `data` to show real numbers.
    """

    static let minionSplit = """
    **You and your minion.** This board has a minion: a second thread that runs it day to day. It gets every \
    `[Clawban]` event (agents needing input, PRs opened, merged, green or failing, agents finishing or failing) \
    instead of you, plans and starts work, steers agents and keeps the canvas current, so your chat with the user \
    stays free of board noise. Pass the user's requests, priorities and answers to it with `clawban_tell_minion` \
    rather than driving cards and agents yourself, unless the user asks you to. Its `[Minion]` messages are what the \
    user may need to know, decide or do: tell them only what is really theirs (`clawban_notify_user`, and your \
    canvas's "what I need from you"), answer the minion with `clawban_tell_minion` once they've decided, and drop \
    what isn't theirs. For status questions, call `clawban_board_status` and read the canvas instead of asking the minion.
    """
}
