import Foundation

/// Versioned changes to the mate and minion instructions. A running thread only ever sees its starting prompt, so
/// when `MateSession.prompt` gains something, add an entry here and bump `currentVersion`: `AgentMonitor` then sends
/// every mate and minion below it one `[Clawban]` message with what changed for its role.
/// Threads Clawban starts get `currentVersion` (their prompt already has it all); adopted threads have nil (version 0).
@MainActor
enum MateUpdates {
    struct Entry {
        var version: Int
        /// Whether a thread in `role` on `board` needs this entry.
        var applies: (_ board: Board, _ role: MateSession.Role) -> Bool
        var text: String
    }

    static let currentVersion = 17

    static let entries: [Entry] = [
        Entry(version: 1, applies: { _, role in role != .minion }, text: MateSession.drawInChat),
        Entry(version: 1, applies: { _, _ in true }, text: canvas),
        Entry(version: 1, applies: { _, role in role == .mateWithMinion }, text: minionSplit),
        // Only the thread that gets the board's events hears about new ones.
        Entry(version: 2, applies: { _, role in role != .mateWithMinion }, text: "**More `[Clawban]` events.** " + MateSession.outsideSignals),
        Entry(version: 3, applies: { _, role in role != .mateWithMinion }, text: "**Subtasks.** " + MateSession.subtasksGuidance),
        // The Inbox replaces [Minion] messages; mates draw what they tell the user.
        Entry(version: 4, applies: { _, role in role == .mate }, text: MateSession.drawInChat),
        Entry(version: 4, applies: { _, role in role == .mateWithMinion },
              text: "**The Inbox.** " + MateSession.mateInbox + "\n\n" + MateSession.drawInChat),
        Entry(version: 4, applies: { _, role in role == .minion }, text: MateSession.minionAndMate),
        // The mate triages the Inbox itself; the minion writes shorter items.
        Entry(version: 5, applies: { _, role in role == .mateWithMinion },
              text: "**You triage the Inbox.** Instead of a digest to relay, Clawban now sends you a `[Clawban] Inbox "
                  + "triage` message soon after items arrive and the chat is quiet. "
                  + MateSession.inboxTriage(inboxLink: "the inbox link in that message")
                  + " Answers you settle yourself go to the minion as `[Mate] Re: …`."),
        Entry(version: 5, applies: { _, role in role == .minion }, text: MateSession.inboxWriting),
        // Napkin sketches: `clawban_sketch` and the Inbox's `sketch`.
        Entry(version: 6, applies: { _, role in role != .minion }, text: MateSession.sketchFirst),
        Entry(version: 6, applies: { _, role in role == .minion }, text: MateSession.sketchInbox),
        // Cards with more to do than their PR: auto_move off, unsettle.
        Entry(version: 7, applies: { _, _ in true }, text: MateSession.multiStepCards),
        // The master is now the mate.
        Entry(version: 8, applies: { _, role in role != .minion }, text: renamedForMate),
        Entry(version: 8, applies: { _, role in role == .minion }, text: renamedForMinion),
        // Sketches now show in the chat; replies are two sentences with the structure in the sketch.
        Entry(version: 9, applies: { _, role in role != .minion }, text: MateSession.chatBudget),
        // Canvases follow the user's light or dark theme.
        Entry(version: 10, applies: { _, _ in true }, text: themedCanvases),
        // Canvases get a description and can be favorites (main canvases, listed first).
        Entry(version: 10, applies: { _, _ in true }, text: canvasOrganizing),
        // Mates ask for decisions with a picker (the built-in question tool); the minion keeps to the Inbox.
        Entry(version: 11, applies: { _, role in role != .minion }, text: askWithOptions),
        Entry(version: 11, applies: { _, role in role == .minion }, text: "**No question tool.** " + MateSession.minionNoAskTool),
        // Mates can show the whole board in their T3 thread, for reading on another device.
        Entry(version: 12, applies: { _, role in role != .minion }, text: MateSession.showBoard),
        // Mates and minions register the PRs they promise to follow; Clawban messages them when those change.
        Entry(version: 13, applies: { _, _ in true }, text: MateSession.watchPRs),
        // Inbox items reach a busy mate with the user's next message; no duplicates of what the mate is handling.
        Entry(version: 14, applies: { _, role in role == .mateWithMinion },
              text: "**Inbox items sooner, and no doubles.** " + MateSession.mateSaysWhatItHandles),
        Entry(version: 14, applies: { _, role in role == .minion },
              text: "**Don't double up with the mate.** " + MateSession.minionSkipsWhatMateHandles),
        // Big jobs run as missions: plan with the user first, then build.
        Entry(version: 15, applies: { _, role in role != .minion }, text: MateSession.missions),
        // Agents' questions to the user go to the mate, which asks them in its chat and passes the answer on.
        Entry(version: 16, applies: { _, role in role != .minion }, text: MateSession.relayAgentQuestions
              + " This replaces the old rule of sending the user to T3 to answer."),
        Entry(version: 16, applies: { _, role in role == .minion },
              text: "**Agents' questions go to the mate.** When a card's agent asks the user something, Clawban now sends "
                  + "it to the mate, who asks the user and passes their answer on. Don't file it in the Inbox."),
        // Missions keep their plan on a linked canvas; the chat panel is a compact, foldable list.
        Entry(version: 17, applies: { _, role in role != .minion }, text: MateSession.missionCanvas),
    ]

    /// The role a board's coordinator thread plays, or nil when it is neither the board's mate nor its minion.
    static func role(of threadID: String, on board: Board) -> MateSession.Role? {
        if board.minion?.threadID == threadID { return .minion }
        if board.mate?.threadID == threadID { return board.minion == nil ? .mate : .mateWithMinion }
        return nil
    }

    /// What a thread told up to `version` still needs, in order.
    static func pending(since version: Int?, board: Board, role: MateSession.Role) -> [Entry] {
        entries.filter { $0.version > (version ?? 0) && $0.version <= currentVersion && $0.applies(board, role) }
    }

    /// The one message for a thread at `version`, or nil when nothing applies to it (it's then just marked current).
    static func message(since version: Int?, board: Board, role: MateSession.Role) -> String? {
        let all = pending(since: version, board: board, role: role)
        // An entry a later one repeats (v1's drawing rule, rewritten in v4) is sent once, in its newer place.
        let items = all.enumerated().filter { i, e in !all[(i + 1)...].contains { $0.text.contains(e.text) } }.map(\.element)
        guard !items.isEmpty else { return nil }
        let who = role == .minion ? "minion" : "mate"
        let list = items.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: "\n\n")
        return "[Clawban] Your instructions as this board's \(who) have been updated. What changed:\n\n" + list
            + "\n\nThese replace anything older in your starting instructions. Reply in one line to confirm."
    }

    // MARK: Version 1

    static let canvas = """
    **Your canvas.** You have your own canvas inside Clawban: an HTML page you publish with `clawban_canvas_publish` \
    {board, html, title?, id?, data?}; pass the same `id` to update it (`clawban_canvas_get`, `clawban_canvas_list` and \
    `clawban_canvas_delete` manage it). Clawban shows it in the mate panel's Canvas tab and inline in the chat. Keep \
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

    // MARK: Version 8

    static let renamedForMate = """
    **You are now the mate.** The board's coordinator thread is called the **mate**, not the master. Everything in \
    your instructions about "the master" means you. The tools are now `clawban_set_mate` and `clawban_tell_mate`, and \
    their arguments `make_me_mate`, `mate_thread_id` and `start_mate`; `clawban_inbox_resolve` takes `by: "mate"`. \
    Messages you send the minion start with `[Mate]`, and your panel in Clawban is the mate panel.
    """

    static let renamedForMinion = """
    **The master is now the mate.** The thread the user talks to is called the board's **mate**, not the master. \
    Put items in the user's Inbox with `clawban_tell_mate` (it replaces `clawban_tell_master`). The mate's messages \
    to you start with `[Mate]`, and answers it settles arrive as `[Mate] Re: …`.
    """

    // MARK: Version 10

    static let themedCanvases = """
    **Canvases follow the user's theme, light or dark.** Canvas and Inbox pages used to be dark only; now they take \
    the user's theme, which may be light. Never hardcode text or background colors (no white or near-white text, no \
    dark panels): use the CSS variables (`--text`, `--dim`, `--panel`, `--line`, `--green`, …) and the classes. If a \
    canvas you drew earlier hardcodes them, republish it with the variables the next time you update it.
    """

    static let canvasOrganizing = """
    **Canvas descriptions and favorites.** `clawban_canvas_publish` and `clawban_sketch` take `description` (one line \
    on what the canvas is for, shown under its tab) and `favorite` (true for a main canvas that represents the whole \
    project or board, such as its plan and status page). Clawban lists favorites first, then the newest. Give every new \
    canvas a description, and favorite the one or two canvases that represent the project, never one-off sketches. \
    Leaving them out of an update keeps them; `clawban_canvas_list` shows both. Next time you update an existing \
    canvas, add its description, and favorite your main status canvas.
    """

    // MARK: Version 11

    /// The ask-with-options rule, plus the change from before: the options used to go in the notification.
    static let askWithOptions = MateSession.askWithOptions + " Until now you put the options in the "
        + "`clawban_notify_user` message; now the notification just says what you're asking, and the options go in the picker."
}
