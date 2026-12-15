import Foundation

/// Draws a board as a static HTML page for T3's `html_render`, so the user can see it in the mate's thread on any
/// device T3 runs on. A snapshot: no script, no network. Colors are T3's theme variables (it defines them on `:root`).
/// T3 only opens http(s) links from a page, so `clawban://` links are left out. Pure functions.
enum BoardPage {
    /// Cards a column shows before the rest fold under "Show N more".
    static let columnLimit = 8
    /// The most recent Done and Canceled cards listed.
    static let doneLimit = 10
    /// The frame height for `html_render`: its maximum. T3 measures the page and shrinks the frame to fit.
    static let frameHeight = 2000

    /// `pr` gives GitHub's details for a PR url, when known.
    static func html(board: Board, cards: [Card], now: Date = .now, pr: (String) -> PRDetails? = { _ in nil }) -> String {
        let cards = cards.filter { !$0.pendingArchive }.sorted { $0.sortOrder < $1.sortOrder }
        let columns = board.columns.filter { !$0.hidden }
        let open = columns.filter { !board.isClosedColumn($0.id) }
        let closed = columns.filter { board.isClosedColumn($0.id) }
        let cardHTML = { (c: Card) in card(c, board: board, now: now, pr: pr) }

        var out = "<!doctype html><html><head><meta charset=\"utf-8\">"
            + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
            + "<title>\(esc(board.name))</title><style>\(css)</style></head><body><main>"
        out += header(board, cards: cards, now: now)
        out += needsYou(board, cards: cards, now: now)

        let filled = open.compactMap { col -> (BoardColumn, [Card])? in
            let list = cards.filter { $0.columnID == col.id }
            return list.isEmpty ? nil : (col, list)
        }
        if !filled.isEmpty {
            out += "<div class=\"cols\">"
            for (col, list) in filled {
                out += "<section><h2>\(esc(col.name)) <span class=\"n\">\(list.count)</span></h2>"
                out += list.prefix(columnLimit).map(cardHTML).joined()
                let rest = list.dropFirst(columnLimit)
                if !rest.isEmpty {
                    out += "<details><summary>Show \(rest.count) more</summary>\(rest.map(cardHTML).joined())</details>"
                }
                out += "</section>"
            }
            out += "</div>"
        }
        let empty = open.filter { col in !filled.contains { $0.0.id == col.id } }
        if !empty.isEmpty { out += "<p class=\"dim\">Empty: \(empty.map { esc($0.name) }.joined(separator: ", "))</p>" }

        for col in closed {
            let list = cards.filter { $0.columnID == col.id }.sorted { $0.updatedAt > $1.updatedAt }
            guard !list.isEmpty else { continue }
            out += "<details><summary>\(esc(col.name)) <span class=\"n\">\(list.count)</span></summary><div class=\"cols\">"
            out += list.prefix(doneLimit).map(cardHTML).joined() + "</div>"
            if list.count > doneLimit { out += "<p class=\"dim\">The \(doneLimit) most recent of \(list.count).</p>" }
            out += "</details>"
        }
        return out + "</main></body></html>"
    }

    // MARK: Sections

    private static func header(_ board: Board, cards: [Card], now: Date) -> String {
        let running = cards.filter { $0.agent?.isWorking == true && $0.agent?.needsInput != true }.count
        let time = now.formatted(date: .abbreviated, time: .shortened)
        return "<header><h1>\(esc(board.name))</h1><p class=\"dim\">\(running) agent\(running == 1 ? "" : "s") running"
            + " · Snapshot from \(esc(time))</p></header>"
    }

    /// Cards whose agent waits on the user, then the open Inbox items the mate isn't already talking through.
    private static func needsYou(_ board: Board, cards: [Card], now: Date) -> String {
        let waiting = board.cardsNeedingUser(cards)
        let inbox = board.openInbox.filter { !$0.isHeld }
        guard !waiting.isEmpty || !inbox.isEmpty else { return "<p class=\"clear\">Nothing needs you right now.</p>" }
        var out = "<section class=\"need\"><h2>Needs you <span class=\"n\">\(waiting.count + inbox.count)</span></h2><ul>"
        for c in waiting {
            let s = state(c, board: board)
            let why = (c.agent?.needsInput == true ? c.agent?.waitingRequest : c.agent?.failure)
                .map { "<p>\(esc(MateNotifications.oneLine($0, limit: 200)))</p>" } ?? ""
            out += "<li><div class=\"row\">\(s.map { pill($0.text, $0.tone) } ?? "")\(titleLink(c))</div>\(why)</li>"
        }
        for item in inbox {
            out += "<li><div class=\"row\">\(pill(item.kind.label, item.kind.needsUser ? "warn" : ""))"
                + "<strong>\(esc(item.displaySummary))</strong> <span class=\"dim\">\(InboxActions.age(of: item, now: now)) old</span></div>"
            if !item.choices.isEmpty {
                out += "<p>" + item.choices.enumerated().map { i, o in
                    i == item.pick ? "<b>\(esc(o.label)) (recommended)</b>" : esc(o.label)
                }.joined(separator: " · ") + "</p>"
            }
            out += "</li>"
        }
        return out + "</ul></section>"
    }

    private static func card(_ c: Card, board: Board, now: Date, pr: (String) -> PRDetails?) -> String {
        var meta: [String] = []
        if let l = c.linearIssue { meta.append(link(l.identifier, l.url, cls: "id")) }
        if c.priority == .urgent || c.priority == .high { meta.append(pill(c.priority.label, c.priority == .urgent ? "bad" : "warn")) }
        if let due = c.dueDate {
            let late = !board.isClosedColumn(c.columnID) && due < Calendar.current.startOfDay(for: now)
            let day = due.formatted(.dateTime.month(.abbreviated).day())
            meta.append(late ? pill("Overdue \(day)", "bad") : "<span class=\"dim\">Due \(esc(day))</span>")
        }
        if c.isHandsOff { meta.append("<span class=\"dim\">Hands-off</span>") }

        var work: [String] = []
        if let s = state(c, board: board) { work.append(pill(s.text, s.tone)) }
        let prs = c.agent?.pullRequests ?? []
        work += prs.prefix(4).map { prLink($0, details: pr($0.url)) }
        if prs.count > 4 { work.append("<span class=\"dim\">+\(prs.count - 4) PRs</span>") }

        return "<article>\(titleLink(c))" + [meta, work].filter { !$0.isEmpty }
            .map { "<div class=\"row\">\($0.joined(separator: " "))</div>" }.joined() + "</article>"
    }

    // MARK: Pieces

    /// The agent's state as the app words it, with the tone of its pill. Nil without an agent.
    static func state(_ c: Card, board: Board) -> (text: String, tone: String)? {
        guard let a = c.agent else { return nil }
        let text = a.displayState(awaitingUser: board.awaitsUser(c))
        if a.needsInput || board.awaitsUser(c) { return (text, "warn") }
        if board.hasFailedAgent(c) { return (text, "bad") }
        if a.isWorking { return (text, "info") }
        return (text, a.hasOpenPR || a.allPRsDone ? "good" : "")
    }

    /// "#31 · checks failing · approved", linked to the PR.
    private static func prLink(_ ref: PullRequestRef, details d: PRDetails?) -> String {
        let state = d?.state ?? ref.state
        var parts = ["#\(ref.number)"]
        if let state, state != "open" { parts.append(state) } else if d?.isDraft == true { parts.append("draft") }
        if let d, d.state == "open" {
            switch d.checks {
            case .passing: parts.append("checks passing")
            case .failing: parts.append("checks failing")
            case .pending: parts.append("checks running")
            case .none: break
            }
            switch d.review {
            case .approved: parts.append("approved")
            case .changesRequested: parts.append("changes requested")
            case .reviewRequired, .none: break
            }
        }
        let bad = d?.state == "open" && (d?.checks == .failing || d?.review == .changesRequested)
        return link(parts.joined(separator: " · "), ref.url, cls: bad ? "pr bad" : "pr")
    }

    /// The title, opening the agent's thread when there is one, else the Linear issue.
    private static func titleLink(_ c: Card) -> String {
        link(c.title, c.agent?.link ?? c.linearIssue?.url, cls: "title")
    }

    private static func pill(_ text: String, _ tone: String) -> String { "<span class=\"pill \(tone)\">\(esc(text))</span>" }

    /// A link when `url` is http(s); otherwise the plain text.
    static func link(_ text: String, _ url: String?, cls: String) -> String {
        guard let url, let scheme = URL(string: url)?.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return "<span class=\"\(cls)\">\(esc(text))</span>"
        }
        return "<a class=\"\(cls)\" href=\"\(esc(url))\">\(esc(text))</a>"
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let css = """
    main{display:grid;gap:18px;overflow-wrap:anywhere}h1,h2,p,ul{margin:0;padding:0}h1{font-size:18px;line-height:1.3}\
    h2,summary{font-size:13px;font-weight:600}.n,.dim{color:var(--muted-foreground);font-weight:400}.dim{font-size:12px}\
    .clear{color:var(--success-foreground)}\
    .cols{display:grid;gap:18px 14px;align-items:start}\
    @media(min-width:560px){.cols{grid-template-columns:repeat(auto-fit,minmax(160px,1fr))}}\
    section{display:grid;gap:8px;min-width:0}section>details{display:grid;gap:8px}\
    article{background:var(--card);color:var(--card-foreground);border:1px solid var(--border);border-radius:var(--radius);\
    padding:10px 12px;display:grid;gap:7px;min-width:0}details article{margin-top:8px}details .cols{gap:0 14px}\
    .row{display:flex;flex-wrap:wrap;gap:5px 8px;align-items:center;font-size:12px}\
    a{color:inherit;text-decoration:underline;text-decoration-color:color-mix(in srgb,currentColor 40%,transparent);text-underline-offset:3px}\
    a:hover{text-decoration-color:currentColor}.title{font-size:14px;font-weight:500;line-height:1.4}\
    .id,.pr{color:var(--muted-foreground);padding:3px 0}.pr.bad{color:var(--destructive-foreground)}\
    .pill{font-size:11px;font-weight:600;line-height:1.5;padding:1px 8px;border-radius:99px;border:1px solid var(--border);max-width:100%;box-sizing:border-box}\
    .pill.warn{color:var(--warning-foreground);background:var(--warning-surface);border-color:transparent}\
    .pill.bad{color:var(--destructive-foreground);background:var(--destructive-surface);border-color:transparent}\
    .pill.good{color:var(--success-foreground)}.pill.info{color:var(--info-foreground)}\
    .need ul{list-style:none;display:grid;gap:10px}.need li{display:grid;gap:3px;border-top:1px solid var(--border);padding-top:10px}\
    .need li p{font-size:13px;color:var(--muted-foreground)}.need li b{color:var(--foreground)}.need strong{font-size:14px;font-weight:500}\
    summary{cursor:pointer;padding:6px 0}
    """
}
