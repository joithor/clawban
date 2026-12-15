import SwiftUI

// MARK: Logic

extension PRLogic {
    /// The PRs a Review button offers: open or draft (gh's state when cached, otherwise T3's), most urgent first.
    /// Merged, closed and PRs neither side has reported are left out.
    static func reviewable(_ prs: [(PullRequestRef, PRDetails?)]) -> [PullRequestRef] {
        let kept = prs.filter { let s = state($0.0, $0.1); return s == .open || s == .draft }
            .map { PRItem(cardID: UUID(uuid: UUID_NULL), ref: $0.0, details: $0.1) }
        return sorted(kept).map(\.ref)
    }

    /// "Review" for one PR, "Review 3" for several.
    static func reviewLabel(_ count: Int) -> String {
        count > 1 ? "Review " + String(count) : "Review"
    }

    /// Hover text for a Review button: where a click goes, per Settings → "Open pull requests in".
    static func reviewHelp(_ prs: [PullRequestRef], target: PROpener.Target) -> String {
        guard prs.count == 1 else { return "Choose which of \(prs.count) open PRs to review" }
        let place = switch target {
        case .browser: "in the browser"
        case .donzoCode: "in Donzo Code"
        case .custom: "with your custom link (Settings)"
        }
        return "Review PR " + numberLabel(prs[0].number) + " " + place
    }
}

// MARK: Button

/// Review for a card's open PRs, on board cards and sidebar To Review rows. One PR: a click opens it via `PROpener`
/// (browser, Donzo Code or a custom URL, per Settings). Several: a click shows a popover to pick one, or open all.
/// A click-to-open popover rather than hover: hover popovers flicker in lists and vanish on the way to the rows.
struct PRReviewButton: View {
    enum Style { case card, compact }

    @Environment(AgentMonitor.self) private var agents
    var pullRequests: [PullRequestRef]
    var style: Style = .card
    @State private var picking = false

    var body: some View {
        let prs = PRLogic.reviewable(pullRequests.map { ($0, agents.prs.box($0.url).details) })
        if !prs.isEmpty {
            styled(Button {
                if prs.count == 1 { PRActions.open(prs[0].url) } else { picking.toggle() }
            } label: {
                label(prs.count)
            })
            .help(PRLogic.reviewHelp(prs, target: PROpener.currentTarget))
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                PRReviewPicker(pullRequests: prs) { picking = false }.environment(agents)
            }
        }
    }

    @ViewBuilder
    private func label(_ count: Int) -> some View {
        switch style {
        case .card:
            Text(verbatim: PRLogic.reviewLabel(count))
        case .compact:
            HStack(spacing: 1) {
                Image(systemName: "arrow.up.forward.square")
                if count > 1 { Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)) }
            }
            .accessibilityLabel(PRLogic.reviewLabel(count))
        }
    }

    @ViewBuilder
    private func styled(_ button: some View) -> some View {
        switch style {
        case .card: button.buttonStyle(CardButtonStyle(prominent: true))
        case .compact: button.buttonStyle(CompactReviewButtonStyle())
        }
    }
}

/// A small icon button that lights up blue on hover, sized for a sidebar row.
private struct CompactReviewButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(hovering ? Theme.accent : Theme.textDim)
            .padding(.horizontal, 3)
            .padding(.vertical, 1.5)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.28 : (hovering ? 0.16 : 0)),
                        in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Theme.snappy, value: hovering)
    }
}

// MARK: Picker

/// The popover behind a Review button with several PRs: one row per PR (click to open it) and "Open all".
struct PRReviewPicker: View {
    @Environment(AgentMonitor.self) private var agents
    var pullRequests: [PullRequestRef]
    var dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Review which PR?")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                if agents.prs.isRefreshing { Spinner(color: Theme.textDim, size: 10) }
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(pullRequests, id: \.url) { pr in
                    PRReviewPickerRow(ref: pr) { open([pr]) }
                }
            }
            Divider()
            HStack {
                GHHint()
                Spacer()
                Button("Open all \(pullRequests.count)") { open(pullRequests) }
                    .buttonStyle(CardButtonStyle(prominent: true))
            }
        }
        .padding(10)
        .frame(width: 400)
        .background(Theme.column)
        // Fills in titles and checks for PRs not fetched lately; cached ones aren't refetched.
        .task { await agents.prs.refresh(pullRequests.map(\.url), force: false) }
    }

    private func open(_ prs: [PullRequestRef]) {
        for pr in prs { PRActions.open(pr.url) }
        dismiss()
    }
}

/// One PR in the picker: state, number and title over the repo, then review and checks when gh has them.
private struct PRReviewPickerRow: View {
    @Environment(AgentMonitor.self) private var agents
    var ref: PullRequestRef
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        let d = agents.prs.box(ref.url).details
        let state = PRLogic.state(ref, d)
        Button(action: action) {
            HStack(spacing: 7) {
                PRStateIcon(state: state)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(verbatim: PRLogic.numberLabel(ref.number))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textDim)
                        if let title = d?.title, !title.isEmpty {
                            Text(title)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Text(PRActions.repo(ref))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textFaint)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let d {
                    if state == .open { ReviewChip(review: d.review) }
                    ChecksDot(checks: d.checks)
                }
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering ? Theme.accent : Theme.textFaint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovering ? Theme.ink.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(d.map { "\($0.title)\n\(ref.url)" } ?? ref.url)
    }
}
