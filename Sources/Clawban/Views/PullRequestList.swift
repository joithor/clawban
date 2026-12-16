import AppKit
import SwiftUI

// MARK: Helpers

enum PRActions {
    /// Opens per Settings → "Open pull requests in".
    static func open(_ url: String) { PROpener.open(url) }

    static func openOnGitHub(_ url: String) { PROpener.openOnGitHub(url) }

    static func copy(_ url: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    /// "owner/repo" from a GitHub PR URL.
    static func repo(_ ref: PullRequestRef) -> String {
        if let r = ref.repository, !r.isEmpty { return r }
        let parts = URL(string: ref.url)?.pathComponents.filter { $0 != "/" } ?? []
        return parts.count >= 2 ? "\(parts[0])/\(parts[1])" : ref.url
    }
}

extension Theme {
    @MainActor static func prColor(_ s: PRState) -> Color {
        switch s {
        case .open, .unknown: green
        case .draft: textDim
        case .merged: purple
        case .closed: red.opacity(0.8)
        }
    }

    @MainActor static func prColor(_ a: PRAggregate) -> Color {
        switch a {
        case .failing: red
        case .merged: purple
        case .open: green
        case .draft: textDim
        case .closed, .none: textFaint
        }
    }
}

struct PRStateIcon: View {
    var state: PRState
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.prColor(state))
            .frame(width: 14)
            .help(state.rawValue.capitalized)
    }

    private var symbol: String {
        switch state {
        case .open, .unknown: "arrow.triangle.pull"
        case .draft: "circle.dashed"
        case .merged: "arrow.triangle.merge"
        case .closed: "xmark.circle"
        }
    }
}

struct ChecksDot: View {
    var checks: PRChecks
    var body: some View {
        Group {
            switch checks {
            case .passing: Circle().fill(Theme.green)
            case .failing: Circle().fill(Theme.red)
            case .pending: Circle().fill(Theme.amber)
            case .none: Circle().strokeBorder(Theme.textFaint, lineWidth: 1)
            }
        }
        .frame(width: 7, height: 7)
        .frame(width: 12, height: 12)
        .contentShape(Rectangle())
        .help(checks == .none ? "No checks" : "Checks \(checks.rawValue)")
    }
}

struct ReviewChip: View {
    var review: PRReview
    var body: some View {
        switch review {
        case .approved: Chip(text: "Approved", tint: Theme.green, symbol: "checkmark")
        case .changesRequested: Chip(text: "Changes", tint: Color.orange, symbol: "arrow.uturn.backward")
        case .reviewRequired: Chip(text: "Review", tint: Theme.amber, symbol: "eye")
        case .none: EmptyView()
        }
    }
}

struct QueueChip: View {
    var position: Int?
    var body: some View {
        Chip(text: position.map { "In merge queue #\($0)" } ?? "In merge queue", tint: Theme.purple, symbol: "arrow.triangle.merge")
    }
}

/// Compact icons for a sidebar To Review row: review state, failing checks, merge queue (with position) and how
/// many PRs are open. The full wording is in `status.text` (the row's hover text).
struct ReviewStatusIndicators: View {
    var status: PRLogic.ReviewStatus
    var runtime: AgentRuntimeKind = .t3

    var body: some View {
        HStack(spacing: 3) {
            if status.inMergeQueue {
                Image(systemName: "arrow.triangle.merge").foregroundStyle(Theme.purple)
                if let p = status.queuePosition {
                    Text(verbatim: String(p)).foregroundStyle(Theme.purple)
                }
            }
            if status.checksFailing {
                Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.red)
            }
            switch status.review {
            case .approved?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green)
            case .changesRequested?: Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(Color.orange)
            // Pending is what To Review means; the hover text still says so.
            case .pending?, nil: EmptyView()
            }
            if status.liveCount > 1 {
                Text(verbatim: "×" + String(status.liveCount)).foregroundStyle(Theme.textDim)
            }
        }
        .font(.system(size: 10.5, weight: .semibold))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.text)
    }
}

/// Approved / changes requested / merge queue / auto-merge chips for a card's open PRs.
struct PRBadgeChips: View {
    @Environment(AgentMonitor.self) private var agents
    var pullRequests: [PullRequestRef]

    var body: some View {
        let badges = PRLogic.badges(pullRequests.map { ($0, agents.prs.box($0.url).details) })
        HStack(spacing: 4) {
            ForEach(badges, id: \.self) { b in
                switch b {
                case .approved(let n): Chip(text: n > 1 ? "\(n) approved" : "Approved", tint: Theme.green, symbol: "checkmark")
                case .changesRequested(let n): Chip(text: n > 1 ? "\(n) changes requested" : "Changes requested", tint: Color.orange, symbol: "arrow.uturn.backward")
                case .queued(let pos, let n):
                    if n > 1 { Chip(text: "\(n) in merge queue", tint: Theme.purple, symbol: "arrow.triangle.merge") } else { QueueChip(position: pos) }
                case .autoMerge(let n): Chip(text: n > 1 ? "\(n) auto-merge" : "Auto-merge", symbol: "bolt.horizontal")
                }
            }
        }
    }
}

// MARK: Row

/// One PR on one line: state, number, title, review, checks, diff size, copy and open.
struct PullRequestRow: View {
    @Environment(AgentMonitor.self) private var agents
    var ref: PullRequestRef
    var selected = false
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        // Reading through the box means only this row redraws when this PR refreshes.
        let d = agents.prs.box(ref.url).details
        let state = PRLogic.state(ref, d)
        let title = d.map { $0.title.isEmpty ? PRActions.repo(ref) : $0.title } ?? PRActions.repo(ref)
        HStack(spacing: 7) {
            PRStateIcon(state: state)
            Text(verbatim: "#\(ref.number)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textDim)
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(state.isLive ? Theme.text : Theme.textDim)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(d.map { "\($0.title)\n\($0.headRefName ?? "")" } ?? ref.url)
            if let d {
                if state == .open {
                    if d.inMergeQueue { QueueChip(position: d.queuePosition) }
                    ReviewChip(review: d.review)
                    if d.autoMerge && !d.inMergeQueue { Chip(text: "Auto-merge", symbol: "bolt.horizontal") }
                }
                if state.isLive { ChecksDot(checks: d.checks) }
                if let a = d.additions, let r = d.deletions {
                    HStack(spacing: 3) {
                        Text(verbatim: "+\(a)").foregroundStyle(Theme.green.opacity(0.9))
                        Text(verbatim: "−\(r)").foregroundStyle(Theme.red.opacity(0.9))
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .fixedSize()
                }
            }
            Button {
                PRActions.copy(ref.url)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "link")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(copied ? Theme.green : Theme.textDim)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy link")
            Button("Open") { PRActions.open(ref.url) }
                .buttonStyle(CardButtonStyle(tint: selected ? Theme.accent : nil))
                .help(PROpener.currentTarget == .browser ? "Open in the browser" : "Open in your chosen app (Settings)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(selected ? Theme.accent.opacity(0.16) : (hovering ? Theme.ink.opacity(0.05) : .clear),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Theme.accent.opacity(0.45) : .clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Open") { PRActions.open(ref.url) }
            Button("Open on GitHub") { PRActions.openOnGitHub(ref.url) }
            Button("Copy Link") { PRActions.copy(ref.url) }
        }
    }
}

// MARK: List

/// Every PR in `pullRequests` as compact rows, most urgent first. Reusable in the card detail panel.
struct PullRequestList: View {
    @Environment(AgentMonitor.self) private var agents
    var pullRequests: [PullRequestRef]

    var body: some View {
        let card = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let sorted = PRLogic.sorted(pullRequests.map { PRItem(cardID: card, ref: $0, details: agents.prs.details($0.url)) })
        VStack(alignment: .leading, spacing: 2) {
            ForEach(sorted) { PullRequestRow(ref: $0.ref) }
        }
        .onAppear { Task { await agents.prs.refresh(pullRequests.map(\.url), force: true) } }
    }
}

/// A note when gh can't add titles, checks and reviews.
struct GHHint: View {
    @Environment(AgentMonitor.self) private var agents
    var body: some View {
        switch agents.prs.gh {
        case .missing:
            Text("Install the GitHub CLI (gh) to see titles, checks and reviews.")
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
        case .signedOut:
            Text("Run `gh auth login` to see titles, checks and reviews.")
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
        case .unknown, .ready:
            if let until = agents.prs.pausedUntil {
                Text("GitHub rate limit low · PR updates paused until \(until.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    .help("Clawban stops polling PRs while fewer than \(PRPolling.lowRemaining) GitHub API points are left this hour.")
            }
        }
    }
}

/// The popover behind a card's PR stage.
struct CardPRPopover: View {
    @Environment(AgentMonitor.self) private var agents
    var card: Card

    var body: some View {
        let prs = card.agent?.pullRequests ?? []
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let l = card.linearIssue {
                    Text(l.identifier).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textFaint)
                }
                Text(prs.count == 1 ? "1 pull request" : "\(prs.count) pull requests")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                if agents.prs.isRefreshing { Spinner(color: Theme.textDim, size: 10) }
            }
            PullRequestList(pullRequests: prs)
            GHHint()
        }
        .padding(12)
        .frame(width: 470)
        .background(Theme.column)
    }
}
