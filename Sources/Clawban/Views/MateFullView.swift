import SwiftUI

/// The mate's full view (docs/missions.md, "Full view"): the mate takes the window instead of the board. On the left
/// the board's chat and every open mission (phase, "asks", progress), recently done ones below; on the right the
/// selected one's chat, the same `MissionTray` and `MateConversation` the docked panel shows. Opt-in per board
/// (`MatePanelState.fullView`); Esc or the button goes back to the board.
struct MateFullView: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board

    /// How wide the tray and the transcript may get, so lines stay readable in a wide window.
    static let readableWidth: CGFloat = 860

    private var selectedMission: Mission? {
        Missions.boardFilter(store.matePanel(for: board.id).missionID, in: board.allMissions)
    }

    private func close() {
        withAnimation(Theme.snappy) { store.updateMatePanel(for: board.id) { $0.fullView = false } }
    }

    var body: some View {
        HStack(spacing: 0) {
            if let m = board.mate {
                let chat = MateChat.forAgent(m.threadID, runtime: m.effectiveRuntime, rex: m.rex,
                                             workspaceRoot: board.rex?.repoPath, rexRuntime: agents.rexRuntime)
                MateThreadList(board: board, selected: selectedMission?.id, close: close) {
                    store.switchMission($0, board: board, chat: chat)
                }
                .frame(width: 250)
                Rectangle().fill(Theme.hairlineStrong).frame(width: 1)
                VStack(spacing: 0) {
                    header(chat: chat, mate: m)
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    MissionTray(board: board, mission: selectedMission, inFullView: true) { text in
                        Task { _ = await chat.send(text, images: []) }
                    }
                    .frame(maxWidth: Self.readableWidth)
                    .frame(maxWidth: .infinity)
                    MateConversation(board: board, chat: chat, openCanvas: openCanvas)
                        .id(m.threadID)
                        .frame(maxWidth: Self.readableWidth)
                        .frame(maxWidth: .infinity)
                }
                .background(Theme.column)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
        .modifier(MateThreadPolling(boardID: board.id, mateLink: board.mate, workspaceRoot: board.rex?.repoPath, updateMateLink: true))
    }

    private func header(chat: MateChat, mate: MateLink) -> some View {
        HStack(spacing: 8) {
            Text(selectedMission?.title ?? "Board chat").uiFont(size: 13, weight: .semibold).foregroundStyle(Theme.text)
                .lineLimit(1)
            MateStatusChip(chat: chat)
            Spacer()
            Button(AgentOpener.openLabel(for: mate.effectiveRuntime)) {
                let fallback = chat.snapshot?.link
                Task { @MainActor in _ = await AgentOpener.open(mate: mate, fallbackLink: fallback, store: store) }
            }
            .buttonStyle(CardButtonStyle())
            .lineLimit(1)
            .fixedSize()
            .disabled(!AgentOpener.canOpen(mate: mate, fallbackLink: chat.snapshot?.link))
            Button(action: close) {
                Image(systemName: "arrow.down.right.and.arrow.up.left").uiFont(size: 11, weight: .semibold)
                    .foregroundStyle(Theme.textDim)
            }
            .buttonStyle(.plain)
            .help("Back to the board (Esc)")
            .accessibilityLabel("Back to the board")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    /// The canvas lives in the docked panel's Canvas tab: go back to the board with it open.
    private func openCanvas() {
        withAnimation(Theme.snappy) {
            store.updateMatePanel(for: board.id) { $0.fullView = false; $0.isOpen = true; $0.tab = .canvas }
        }
    }
}

/// The full view's left column: the board's chat, each open mission, recently done ones. Its own view, since it reads
/// every card of the board for progress; the chat beside it doesn't re-evaluate for that.
private struct MateThreadList: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var selected: UUID?
    var close: () -> Void
    var select: (UUID?) -> Void

    var body: some View {
        let open = board.allMissions.filter { $0.isOpen && $0.phase != .proposed }
        let done = board.allMissions.filter { $0.phase == .done }.sorted { $0.updatedAt > $1.updatedAt }.prefix(5)
        let cards = open.isEmpty ? [] : store.cards(in: board.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "sailboat.fill").foregroundStyle(Theme.amber)
                Text("\(board.name) mate").uiFont(size: 13, weight: .semibold).foregroundStyle(Theme.text).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("Board")
                    row(title: "Board chat", color: Theme.textFaint, detail: nil, badge: nil, isSelected: selected == nil) {
                        select(nil)
                    }
                    section("Missions").padding(.top, 10)
                    if open.isEmpty {
                        Text("No open missions. Ask the mate for one when a job is big.")
                            .uiFont(size: 11).foregroundStyle(Theme.textFaint)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    ForEach(open) { m in
                        let p = Missions.progress(of: m, cards: cards, board: board)
                        let asks = !m.questions.isEmpty
                        row(title: m.title, color: asks || m.phase == .approve ? Theme.amber : Theme.green,
                            detail: m.shownPhase.label + (p.total > 0 ? "  ·  \(p.done)/\(p.total)" : ""),
                            badge: asks ? "asks" : m.phase == .approve ? "approve" : nil,
                            isSelected: selected == m.id) { select(m.id) }
                    }
                    if !done.isEmpty {
                        section("Recently done").padding(.top, 10)
                        ForEach(Array(done)) { m in
                            HStack(spacing: 7) {
                                Image(systemName: "checkmark.circle").uiFont(size: 10)
                                Text(m.title).lineLimit(1)
                                Spacer(minLength: 4)
                                Text("done").uiFont(size: 10)
                            }
                            .uiFont(size: 12)
                            .foregroundStyle(Theme.textFaint)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .help(m.goal)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
            Button(action: close) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.split.3x1")
                    Text("Show board")
                    Text("esc").uiFont(size: 10, weight: .medium).foregroundStyle(Theme.textFaint)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CardButtonStyle())
            .keyboardShortcut(.escape, modifiers: [])
            .help("Back to the board (Esc)")
            .padding(12)
        }
        .background(Theme.canvas)
    }

    private func section(_ title: String) -> some View {
        Text(title).uiFont(size: 11, weight: .medium).foregroundStyle(Theme.textFaint)
            .padding(.horizontal, 10).padding(.bottom, 2)
    }

    private func row(title: String, color: Color, detail: String?, badge: String?, isSelected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).uiFont(size: 12.5, weight: isSelected ? .semibold : .regular)
                        .foregroundStyle(isSelected ? Theme.text : Theme.textDim).lineLimit(1)
                    if let detail {
                        Text(detail).uiFont(size: 10.5).foregroundStyle(Theme.textFaint).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let badge {
                    Text(badge).uiFont(size: 10, weight: .semibold).foregroundStyle(Theme.amber)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.amber.opacity(0.15)))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(isSelected ? Theme.cardHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
