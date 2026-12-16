import SwiftUI

/// What the mate chat shows for missions: a row of tabs (the board's general chat and each open mission), the
/// proposal card for a mission the mate suggested, and, for the selected mission, a pinned header and the decisions
/// the mate is waiting on. The chat itself stays the board's one mate thread; picking a mission tells the mate which
/// mission the user is on (clean switching). See docs/missions.md.
struct MissionTabs: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var selected: UUID?
    var select: (UUID?) -> Void

    var body: some View {
        let missions = board.allMissions.filter { $0.isOpen && $0.phase != .proposed }
        if !missions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip("Board", color: nil, badge: nil, isSelected: selected == nil) { select(nil) }
                    ForEach(missions) { m in
                        let p = Missions.progress(of: m, cards: store.cards(in: board.id), board: board)
                        chip(m.title, color: m.questions.isEmpty ? Theme.green : Theme.amber,
                             badge: m.questions.isEmpty ? (p.total > 0 ? "\(p.done)/\(p.total)" : nil) : "asks",
                             isSelected: selected == m.id) { select(m.id) }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }

    private func chip(_ title: String, color: Color?, badge: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let color { Circle().fill(color).frame(width: 6, height: 6) }
                Text(title).lineLimit(1)
                if let badge {
                    Text(badge).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badge == "asks" ? Theme.amber : Theme.textDim)
                }
            }
            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Theme.text : Theme.textDim)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Theme.cardHover : Color.clear))
        }
        .buttonStyle(.plain)
    }
}

/// The cards above the chat: proposals for any mission, then the selected mission's header and questions.
struct MissionTray: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var mission: Mission?
    var send: (String) -> Void

    var body: some View {
        let proposals = board.allMissions.filter { $0.phase == .proposed }
        if !proposals.isEmpty || mission != nil {
            ScrollView {
                VStack(spacing: 8) {
                    if let mission, mission.phase != .proposed {
                        MissionHeader(board: board, mission: mission)
                        ForEach(mission.questions) { q in
                            DecisionCard(board: board, mission: mission, question: q, send: send)
                        }
                    }
                    ForEach(proposals) { m in ProposalCard(board: board, mission: m, send: send) }
                }
                .padding(12)
            }
            .frame(maxHeight: 440)
            .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }
}

/// "Start planning a mission?": nothing exists until the user says so.
private struct ProposalCard: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var mission: Mission
    var send: (String) -> Void
    @State private var autonomy: MissionAutonomy

    init(board: Board, mission: Mission, send: @escaping (String) -> Void) {
        self.board = board; self.mission = mission; self.send = send
        _autonomy = State(initialValue: mission.autonomy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Start planning a mission?").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            label("GOAL"); Text(mission.goal).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text)
            if let ms = mission.milestone { label("LINEAR"); Text(ms).font(.system(size: 12)).foregroundStyle(Theme.textDim) }
            label("HOW IT RUNS")
            VStack(alignment: .leading, spacing: 3) {
                step("1", "Plan", "I ask you one decision at a time. No cards yet.")
                step("2", "Approve", "You approve the plan; then the cards appear.")
                step("3", "Build", "One PR per card, each proven first.")
                step("4", "Closing checks", "Performance and bug sweeps must pass.")
            }
            label("AUTONOMY")
            Picker("", selection: $autonomy) {
                ForEach(MissionAutonomy.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
            Text("Merging is always your call, whichever you pick.").font(.system(size: 11)).foregroundStyle(Theme.textDim)
            HStack(spacing: 8) {
                Button("Start planning") { start() }.buttonStyle(CardButtonStyle(prominent: true))
                Button("Not now") { decline() }.buttonStyle(CardButtonStyle())
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.accent.opacity(0.6)))
    }

    private func label(_ t: String) -> some View {
        Text(t).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textFaint)
    }

    private func step(_ n: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(n).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.textDim).frame(width: 12)
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
            Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textDim)
        }
    }

    private func start() {
        var started = mission
        store.updateMissions(boardID: board.id) { list in
            guard let i = list.firstIndex(where: { $0.id == mission.id }), list[i].phase == .proposed else { return }
            list[i].phase = .planning
            list[i].autonomy = autonomy
            list[i].updatedAt = .now
            started = list[i]
        }
        store.setLiveMission(mission.id, boardID: board.id)
        store.updateMatePanel(for: board.id) { $0.missionID = mission.id; $0.tab = .chat }
        send(Missions.startedMessage(started))
    }

    private func decline() {
        store.updateMissions(boardID: board.id) { list in
            guard let i = list.firstIndex(where: { $0.id == mission.id }), list[i].phase == .proposed else { return }
            list[i].phase = .cancelled
            list[i].updatedAt = .now
        }
        send(Missions.declinedMessage(mission))
    }
}

/// The selected mission, pinned: its phase, goal, progress, the user's numbered decisions and what the mate assumed.
private struct MissionHeader: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var mission: Mission
    @State private var showDecisions = false

    var body: some View {
        let progress = Missions.progress(of: mission, cards: store.cards(in: board.id), board: board)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(mission.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer()
                if progress.total > 0 {
                    Text("\(progress.done) of \(progress.total) cards done").font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
            }
            HStack(spacing: 4) {
                ForEach(MissionPhase.steps, id: \.self) { phase in
                    Text(phase.label).font(.system(size: 10, weight: .medium))
                        .foregroundStyle(phase == mission.phase ? Theme.accentForeground : Theme.textFaint)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(phase == mission.phase ? Theme.accent : Theme.cardHover))
                }
            }
            Text(mission.goal).font(.system(size: 12)).foregroundStyle(Theme.textDim)
            Text("\(mission.autonomy.label)" + (mission.milestone.map { "  ·  \($0)" } ?? ""))
                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
            if !mission.decisions.isEmpty || !mission.agentDefaults.isEmpty {
                Button { withAnimation(Theme.snappy) { showDecisions.toggle() } } label: {
                    Label("\(mission.decisions.count) decision\(mission.decisions.count == 1 ? "" : "s"), \(mission.agentDefaults.count) assumed",
                          systemImage: showDecisions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(Theme.textDim)
                if showDecisions {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(mission.decisions) { d in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(d.tag).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(Theme.accent)
                                Text(d.answer).font(.system(size: 12)).foregroundStyle(Theme.text)
                            }
                            .help(d.question)
                        }
                        if !mission.agentDefaults.isEmpty {
                            Text("ASSUMED, NOT DECIDED").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textFaint)
                                .padding(.top, 2)
                            ForEach(mission.agentDefaults, id: \.self) { d in
                                Text("•  \(d)").font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.cardBorder))
    }
}

/// One decision the mate is waiting on: options as buttons, or the user's own words. Answering numbers it (D1, D2, ...)
/// and tells the mate.
private struct DecisionCard: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var mission: Mission
    var question: MissionQuestion
    var send: (String) -> Void
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DECISION D\(mission.nextDecisionNumber)  ·  needs you" + (question.blocks.map { "  ·  blocks \($0)" } ?? ""))
                .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.amber)
            Text(question.question).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
            if let c = question.context { Text(c).font(.system(size: 11.5)).foregroundStyle(Theme.textDim) }
            if !question.options.isEmpty {
                HStack(spacing: 6) {
                    ForEach(question.options, id: \.self) { o in
                        Button(o) { answer(o) }.buttonStyle(CardButtonStyle())
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("Reply in your own words…", text: $typed)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
                    .onSubmit { answer(typed) }
                Button("Send") { answer(typed) }.buttonStyle(CardButtonStyle(prominent: true))
                    .disabled(typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.amber.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.amber.opacity(0.5)))
    }

    private func answer(_ text: String) {
        var made: MissionDecision?
        var updated = mission
        store.updateMissions(boardID: board.id) { list in
            guard let i = list.firstIndex(where: { $0.id == mission.id }) else { return }
            made = list[i].answer(question.id, with: text)
            updated = list[i]
        }
        guard let made else { return }
        send(Missions.answerMessage(updated, made))
    }
}
