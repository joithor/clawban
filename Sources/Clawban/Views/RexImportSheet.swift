import SwiftUI

/// Pure logic for `RexImportSheet` session discovery, deduplication, and filtering.
enum RexImportLogic {
    struct PaneCandidate: Identifiable, Hashable, Sendable {
        var sessionID: String
        var sessionLabel: String
        var windowID: String
        var windowLabel: String
        var blockID: String
        var blockLabel: String?
        var creatorName: String?
        var inferredCLI: RexCLIProvider
        var cwd: String?

        var id: String { "\(sessionID)|\(blockID)" }

        var displayTitle: String {
            let generic: Set<String> = ["shell", "terminal", "zsh", "bash"]
            if let b = blockLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !b.isEmpty, !generic.contains(b.lowercased()) {
                return b
            }
            let w = windowLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !w.isEmpty, !generic.contains(w.lowercased()), !w.hasPrefix("window:"), !w.lowercased().hasPrefix("window ") {
                return w
            }
            if let cwd, !cwd.isEmpty {
                let folder = URL(fileURLWithPath: cwd).lastPathComponent
                if !folder.isEmpty && folder != "/" { return folder }
            }
            return sessionLabel
        }

        /// Compact display form (`block:01a27c2c`) for narrow list rows; full ID stays in tooltip/accessibility.
        var shortBlockID: String {
            blockID.count > 14 ? String(blockID.prefix(14)) : blockID
        }
    }

    static func inferCLI(creatorName: String?, blockLabel: String?, windowLabel: String?) -> RexCLIProvider {
        let joined = [creatorName, blockLabel, windowLabel].compactMap { $0?.lowercased() }.joined(separator: " ")
        if joined.contains("codex") { return .codex }
        if joined.contains("agy") || joined.contains("antigravity") { return .agy }
        return .claude
    }

    /// Returns the board name if `(sessionID, blockID)` is already imported on a card or bound as a mate/minion.
    static func existingBoardName(sessionID: String, blockID: String, in data: AppData) -> String? {
        if let card = data.cards.first(where: { $0.agent?.rex?.sessionID == sessionID && $0.agent?.rex?.blockID == blockID }) {
            return data.boards.first(where: { $0.id == card.boardID })?.name ?? "a board"
        }
        if let board = data.boards.first(where: {
            ($0.mate?.rex?.sessionID == sessionID && $0.mate?.rex?.blockID == blockID)
                || ($0.minion?.rex?.sessionID == sessionID && $0.minion?.rex?.blockID == blockID)
        }) {
            return board.name
        }
        return nil
    }

    static func filter(_ items: [PaneCandidate], query: String) -> [PaneCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { item in
            item.displayTitle.lowercased().contains(q)
                || item.sessionLabel.lowercased().contains(q)
                || item.windowLabel.lowercased().contains(q)
                || item.blockID.lowercased().contains(q)
                || item.inferredCLI.rawValue.contains(q)
                || (item.cwd?.lowercased().contains(q) == true)
        }
    }

    /// Loads all live panes across Rex sessions via read-only `--autostart=false` calls with bounded concurrency
    /// and structured cancellation.
    static func discoverPanes(client: RexClient, maxConcurrency: Int = 5) async throws -> [PaneCandidate] {
        try Task.checkCancellation()
        let sessions = try await client.listSessions()
        try Task.checkCancellation()

        // Step 1: inspect sessions with bounded concurrency.
        var inspections: [(RexClient.SessionSummary, RexClient.SessionInspection)] = []
        try await withThrowingTaskGroup(of: (RexClient.SessionSummary, RexClient.SessionInspection)?.self) { group in
            var idx = 0
            for _ in 0..<min(maxConcurrency, sessions.count) {
                let s = sessions[idx]; idx += 1
                group.addTask {
                    try Task.checkCancellation()
                    guard let insp = try? await client.inspectSession(sessionID: s.sessionID) else { return nil }
                    return (s, insp)
                }
            }
            while let next = try await group.next() {
                if let pair = next { inspections.append(pair) }
                if idx < sessions.count {
                    let s = sessions[idx]; idx += 1
                    group.addTask {
                        try Task.checkCancellation()
                        guard let insp = try? await client.inspectSession(sessionID: s.sessionID) else { return nil }
                        return (s, insp)
                    }
                }
            }
        }
        try Task.checkCancellation()

        // Step 2: flatten blocks and fetch foreground process snapshots with bounded concurrency.
        struct BlockWork: Sendable {
            var session: RexClient.SessionSummary
            var window: RexClient.WindowSummary
            var block: RexClient.BlockSummary
        }
        var work: [BlockWork] = []
        for (s, insp) in inspections {
            for w in insp.windows {
                for b in w.blocks {
                    work.append(BlockWork(session: s, window: w, block: b))
                }
            }
        }

        var out: [PaneCandidate] = []
        try await withThrowingTaskGroup(of: PaneCandidate.self) { group in
            var idx = 0
            for _ in 0..<min(maxConcurrency, work.count) {
                let item = work[idx]; idx += 1
                group.addTask {
                    try Task.checkCancellation()
                    let proc = try? await client.blockProcess(sessionID: item.session.sessionID, blockID: item.block.blockID)
                    let procHint = [proc?.foregroundName, proc?.foregroundArgv0, proc?.foregroundPath, item.block.creatorName]
                        .compactMap { $0 }.joined(separator: " ")
                    let cli = inferCLI(
                        creatorName: procHint,
                        blockLabel: item.block.label,
                        windowLabel: item.window.label
                    )
                    return PaneCandidate(
                        sessionID: item.session.sessionID,
                        sessionLabel: item.session.label,
                        windowID: item.window.windowID,
                        windowLabel: item.window.label,
                        blockID: item.block.blockID,
                        blockLabel: item.block.label,
                        creatorName: proc?.foregroundName ?? item.block.creatorName,
                        inferredCLI: cli,
                        cwd: proc?.foregroundCwd
                    )
                }
            }
            while let candidate = try await group.next() {
                out.append(candidate)
                if idx < work.count {
                    let item = work[idx]; idx += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let proc = try? await client.blockProcess(sessionID: item.session.sessionID, blockID: item.block.blockID)
                        let cli = inferCLI(
                            creatorName: proc?.foregroundName ?? item.block.creatorName,
                            blockLabel: item.block.label,
                            windowLabel: item.window.label
                        )
                        return PaneCandidate(
                            sessionID: item.session.sessionID,
                            sessionLabel: item.session.label,
                            windowID: item.window.windowID,
                            windowLabel: item.window.label,
                            blockID: item.block.blockID,
                            blockLabel: item.block.label,
                            creatorName: proc?.foregroundName ?? item.block.creatorName,
                            inferredCLI: cli,
                            cwd: proc?.foregroundCwd
                        )
                    }
                }
            }
        }
        return out.sorted { ($0.sessionLabel, $0.windowLabel, $0.blockID) < ($1.sessionLabel, $1.windowLabel, $1.blockID) }
    }
}

/// Keyboard-accessible sheet to import active Rex sessions/panes as hands-off cards,
/// also used for day-0 guided `"Use Rex Runtime"` onboarding.
struct RexImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.dismiss) private var dismiss
    @AppStorage(RuntimeRegistry.rexEnabledKey) private var rexEnabled = false

    /// Target board for imported cards; nil auto-creates/reuses `"Rex Sessions"` personal board.
    var boardID: UUID?
    var columnID: UUID? = nil
    /// When true, presents the guided enable-Rex onboarding header and enables Rex Runtime on import/enable.
    var onboardingMode: Bool = false

    @State private var query = ""
    @State private var items: [RexImportLogic.PaneCandidate] = []
    @State private var loading = true
    @State private var error: String?
    @State private var importError: String?
    @State private var highlightedID: String?
    @State private var createTicketChoice: Bool?
    @FocusState private var searchFocused: Bool

    private var targetBoard: Board? { boardID.flatMap { store.board($0) } }
    private var filtered: [RexImportLogic.PaneCandidate] { RexImportLogic.filter(items, query: query) }

    private var currentSelection: RexImportLogic.PaneCandidate? {
        filtered.first { $0.id == highlightedID } ?? filtered.first
    }

    private var createTicket: Binding<Bool> {
        Binding(
            get: { createTicketChoice ?? targetBoard?.createsTicketsForSessions ?? true },
            set: { createTicketChoice = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(
                title: onboardingMode ? "Use Rex Runtime" : "Import Rex Session",
                systemImage: "terminal",
                subtitle: onboardingMode
                    ? "Enable Rex Runtime to launch and track Claude Code, Codex, and Antigravity panes. "
                        + "Import any active Rex panes below as hands-off cards."
                    : "Import an active Rex pane as a hands-off card so you can track its status and PRs on this board."
            )

            if onboardingMode && !rexEnabled {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                    Text("Enabling Rex Runtime keeps all T3 boards untouched and lets you link boards to local git repos.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                    Spacer()
                    Button("Enable Rex Runtime") {
                        rexEnabled = true
                        agents.syncRexEventStreamState()
                    }
                    .buttonStyle(CardButtonStyle(prominent: true))
                    .accessibilityLabel("Enable Rex Runtime")
                }
                .padding(10)
                .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.75))
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textDim)
                TextField("Filter Rex sessions, panes, CLI, or folder…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .accessibilityLabel("Filter Rex sessions")
                    .onSubmit {
                        if let current = currentSelection { importCandidate(current) }
                    }
                Button { Task { await loadPanes() } } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textDim)
                .disabled(loading)
                .help("Refresh Rex sessions")
                .accessibilityLabel("Refresh Rex sessions")
            }
            .panelField(focused: searchFocused)

            Group {
                if loading {
                    HStack(spacing: 8) {
                        Spinner(color: Theme.accent, size: 12)
                        Text("Inspecting active Rex sessions…").font(.system(size: 12)).foregroundStyle(Theme.textDim)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    VStack(spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12)).foregroundStyle(Theme.amber)
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await loadPanes() } }
                            .buttonStyle(CardButtonStyle())
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filtered.isEmpty {
                    Text(items.isEmpty ? "No active Rex panes found. Start a session in Rex.app and click Refresh."
                                       : "No Rex panes match \"\(query)\".")
                        .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(filtered) { item in
                                    paneRow(item, highlighted: item.id == currentSelection?.id)
                                        .id(item.id)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .onChange(of: highlightedID) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }
            }
            .frame(height: 300)

            if targetBoard?.isLinear == true {
                CreateTicketToggle(isOn: createTicket)
            }

            if let importError {
                Label(importError, systemImage: "exclamationmark.octagon.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.red)
            }

            HStack(spacing: 8) {
                Text("↑/↓ select · ↩ import · esc close")
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                Spacer()
                Button(onboardingMode ? "Done" : "Cancel") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button {
                    if let current = currentSelection { importCandidate(current) }
                } label: {
                    Label("Import Pane", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(CardButtonStyle(prominent: true))
                .disabled(currentSelection == nil || existingBoard(for: currentSelection) != nil)
                .accessibilityLabel("Import selected Rex pane")
            }
        }
        .padding(16)
        .frame(width: 580)
        .background(Theme.column)
        .onKeyPress(.downArrow) { moveHighlight(by: 1); return .handled }
        .onKeyPress(.upArrow) { moveHighlight(by: -1); return .handled }
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
        .onChange(of: query) { highlightedID = nil }
        .task { await loadPanes() }
    }

    private func existingBoard(for item: RexImportLogic.PaneCandidate?) -> String? {
        guard let item else { return nil }
        return RexImportLogic.existingBoardName(sessionID: item.sessionID, blockID: item.blockID, in: store.data)
    }

    private func paneRow(_ item: RexImportLogic.PaneCandidate, highlighted: Bool) -> some View {
        let onBoard = existingBoard(for: item)
        return Button {
            if highlightedID == item.id, onBoard == nil {
                importCandidate(item)
            } else {
                highlightedID = item.id
            }
        } label: {
            HStack(spacing: 8) {
                RexLogo(size: 15)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(onBoard == nil ? Theme.text : Theme.textDim)
                            .lineLimit(1)
                        Chip(text: item.inferredCLI.rawValue, mono: true)
                    }
                    HStack(spacing: 6) {
                        Text(item.sessionLabel)
                        if let cwd = item.cwd, !cwd.isEmpty {
                            Text("· " + cwd.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                        }
                    }
                    .font(.system(size: 11)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let onBoard {
                    Chip(text: "On \(onBoard)", tint: Theme.textDim)
                        .accessibilityLabel("Already imported on \(onBoard)")
                } else {
                    Text(item.shortBlockID)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Theme.textFaint)
                        .lineLimit(1)
                        .fixedSize()
                        .help(item.blockID)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Theme.ink.opacity(highlighted ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.displayTitle), \(item.inferredCLI.displayName), session \(item.sessionLabel)")
        .accessibilityValue(onBoard.map { "On \($0)" } ?? "Available to import")
        .accessibilityAction(named: "Import Pane") {
            if onBoard == nil { importCandidate(item) }
        }
    }

    private func moveHighlight(by delta: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.id == currentSelection?.id } ?? 0
        highlightedID = list[min(max(idx + delta, 0), list.count - 1)].id
    }

    private func loadPanes() async {
        loading = true
        error = nil
        let client = agents.rexRuntime?.rexClient ?? RexClient()
        do {
            // Runs in structured task so dismissing the sheet cancels in-flight Rex probes cleanly.
            let found = try await RexImportLogic.discoverPanes(client: client)
            guard !Task.isCancelled else { return }
            items = found
            if highlightedID == nil { highlightedID = found.first?.id }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            items = []
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func importCandidate(_ item: RexImportLogic.PaneCandidate) {
        importError = nil
        guard existingBoard(for: item) == nil else { return }
        if onboardingMode && !rexEnabled {
            rexEnabled = true
            agents.syncRexEventStreamState()
        }
        do {
            let ticket = targetBoard?.isLinear == true ? createTicket.wrappedValue : nil
            let card = try store.importRexSession(
                sessionID: item.sessionID,
                windowID: item.windowID,
                blockID: item.blockID,
                title: item.displayTitle,
                repoPath: item.cwd,
                cli: item.inferredCLI,
                boardID: boardID,
                columnID: columnID,
                createLinearIssue: ticket
            )
            if let ticket, let boardID {
                store.setCreateTicketForSessions(ticket, for: boardID)
            }
            Task { await agents.refresh(cardID: card.id) }
            dismiss()
        } catch {
            importError = error.localizedDescription
        }
    }
}
