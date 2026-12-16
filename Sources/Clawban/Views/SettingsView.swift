import SwiftUI

struct SettingsView: View {
    @Environment(LinearSync.self) private var linear
    @Environment(AgentMonitor.self) private var agents
    @Environment(LocalAPIServer.self) private var api
    @Environment(DueTodayAutomation.self) private var dueToday
    @AppStorage(DueTodaySettings.autoKey) private var dueAuto = false
    @AppStorage(DueTodaySettings.overdueKey) private var dueOverdue = false
    @AppStorage(DueTodaySettings.mateKey) private var dueMate = true
    @AppStorage(DueTodaySettings.instructionsKey) private var dueInstructions = ""
    @State private var keyDraft = ""
    @State private var checking = false
    @State private var checkResult: String?
    @State private var checkOK = false
    @State private var signingIn = false
    @State private var signInTask: Task<Void, Never>?
    @State private var showKey = false
    @State private var t3ProjectCount = 0
    @AppStorage(LinearOpener.targetKey) private var linearTarget = LinearOpener.Target.donzo.rawValue
    @AppStorage(PROpener.targetKey) private var prTarget = PROpener.Target.browser.rawValue
    @AppStorage(PROpener.templateKey) private var prTemplate = ""
    @AppStorage(MateInstructions.globalKey) private var mateInstructions = ""
    @State private var registering = false
    @State private var registerSteps: [MCPSetup.Step] = []
    @State private var t3Connecting = false
    @State private var t3ConnectError: String?
    @AppStorage(RuntimeRegistry.rexEnabledKey) private var rexEnabled = false
    @State private var showCollapsedT3 = false
    @State private var registeringRexMCP = false
    @State private var rexMCPSteps: [MCPSetup.Step] = []

    var body: some View {
        ScrollViewReader { proxy in
            form
                .onAppear { scrollToTarget(proxy) }
                .onChange(of: SettingsTarget.shared.section) { scrollToTarget(proxy) }
        }
    }

    /// Opened for one integration (from the sidebar): show its section.
    private func scrollToTarget(_ proxy: ScrollViewProxy) {
        guard let section = SettingsTarget.shared.section else { return }
        SettingsTarget.shared.section = nil
        Task {
            // A window that just opened has no rows to scroll to yet.
            try? await Task.sleep(for: .milliseconds(150))
            withAnimation { proxy.scrollTo(section, anchor: .top) }
        }
    }

    private var form: some View {
        Form {
            AppearanceSettingsSection()

            Section {
                HStack {
                    if linear.isSignedIn {
                        Label("Signed in with Linear", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Sign Out", role: .destructive) {
                            signInTask?.cancel()
                            linear.signOut()
                            checkResult = nil
                        }
                    } else {
                        Button(signingIn ? "Waiting for Linear in your browser…" : "Sign in with Linear") {
                            signInTask = Task { await signIn() }
                        }
                        .disabled(signingIn)
                        if signingIn {
                            Button("Cancel") { signInTask?.cancel() }
                        }
                        Spacer()
                    }
                    if checking || signingIn { ProgressView().controlSize(.small) }
                }
                DisclosureGroup("Use a personal API key instead", isExpanded: $showKey) {
                    SecureField("Personal API key", text: $keyDraft, prompt: Text("lin_api_…"))
                    HStack {
                        Button("Save & Test") { Task { await saveAndTest() } }
                            .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty || checking)
                        if linear.apiKey != nil {
                            Button("Remove Key", role: .destructive) {
                                linear.removeKey()
                                keyDraft = ""
                                checkResult = nil
                            }
                        }
                        Spacer()
                    }
                    Link("Open Linear API settings", destination: URL(string: "https://linear.app/settings/account/security")!)
                        .uiFont(.caption)
                }
                if let checkResult {
                    Label(checkResult, systemImage: checkOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(checkOK ? .green : .red)
                }
            } header: {
                Text("Linear").id(IntegrationStatus.Kind.linear)
            } footer: {
                Text("Signs in through Linear's MCP server (mcp.linear.app) in your browser: no API key to create. "
                     + "Linear's MCP server can't archive, so deleting a card cancels its issue; an API key archives it. "
                     + "The sign-in is used over an API key when both are set. Both are saved on this Mac in a file only you can read, so updates keep them.")
                .uiFont(.caption)
                .foregroundStyle(.secondary)
            }

            GrafanaSettingsSection()

            Section {
                Picker("Open Linear tickets in", selection: $linearTarget) {
                    Text(LinearOpener.donzoInstalled ? "Donzo" : "Donzo (not installed)")
                        .tag(LinearOpener.Target.donzo.rawValue)
                    Text("Browser").tag(LinearOpener.Target.browser.rawValue)
                }
            } header: {
                Text("Linear tickets")
            } footer: {
                Text("Tickets Donzo tracks open as that task; anything else opens on linear.app. Right-click a card for \"Open on linear.app\".")
                    .uiFont(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Open pull requests in", selection: $prTarget) {
                    Text("Browser").tag(PROpener.Target.browser.rawValue)
                    Text(PROpener.donzoInstalled ? "Donzo Code" : "Donzo Code (not installed)")
                        .tag(PROpener.Target.donzoCode.rawValue)
                    Text("Custom…").tag(PROpener.Target.custom.rawValue)
                }
                if prTarget == PROpener.Target.custom.rawValue {
                    TextField("URL template", text: $prTemplate, prompt: Text("myapp://pr/{owner}/{repo}/{number}"))
                        .font(.system(.body, design: .monospaced))
                }
            } header: {
                Text("Pull requests")
            } footer: {
                Text(prTarget == PROpener.Target.custom.rawValue
                     ? "Placeholders: {owner} {repo} {number} {url} (URL-encoded). Falls back to GitHub if nothing handles the link."
                     : "Used by Review and Open. Right-click a PR for \"Open on GitHub\".")
                    .uiFont(.caption).foregroundStyle(.secondary)
            }

            Section {
                TextEditor(text: $mateInstructions)
                    .uiFont(size: 12)
                    .frame(minHeight: 90)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            } header: {
                Text("Mate instructions (all boards)")
            } footer: {
                Text("Standing instructions every board's mate follows, e.g. \"Once an agent is done and has a PR, make sure it is "
                     + "green, my PR bot has commented and no comments are left open.\" Each board can add its own in Board Settings. "
                     + "Mates re-read them with every status check.")
                    .uiFont(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Build it automatically each day", isOn: $dueAuto)
                Toggle("Include overdue tickets", isOn: $dueOverdue)
                Toggle("Start a mate on it (when instructions are set)", isOn: $dueMate)
                TextEditor(text: $dueInstructions)
                    .uiFont(size: 12)
                    .frame(minHeight: 80)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Button(dueToday.isRunning ? "Building…" : "Build Today's Board Now") {
                        Task { _ = try? await dueToday.run(overdue: dueOverdue) }
                    }
                    .disabled(dueToday.isRunning)
                    if let text = dueToday.lastError ?? dueToday.lastOutcome {
                        Text(text).uiFont(.caption)
                            .foregroundStyle(dueToday.lastError == nil ? Color.secondary : Color.red)
                    }
                }
            } header: {
                Text("Due Today board")
            } footer: {
                Text(rexEnabled
                     ? "A board of the open Linear tickets assigned to you that are due today, made new each day and topped up as "
                       + "tickets come due. The instructions tell its mate how to triage and run the day. It inherits the agent workspace "
                       + "of your last Due Today board (or your Misc board) so the mate can start."
                     : "A board of the open Linear tickets assigned to you that are due today, made new each day and topped up as "
                       + "tickets come due. The instructions tell its mate how to triage and run the day. It takes the T3 project "
                       + "of your last Due Today board (or your Misc board) so the mate can start.")
                    .uiFont(.caption).foregroundStyle(.secondary)
            }

            RexSettingsSection()

            if RexSettingsSection.shouldCollapseT3Section(t3Installed: T3Client.isInstalled, rexEnabled: rexEnabled) {
                Section {
                    DisclosureGroup("T3 Code (not installed)", isExpanded: $showCollapsedT3) {
                        t3SectionContent
                    }
                } header: {
                    Text("T3 Code").id(IntegrationStatus.Kind.t3)
                }
            } else {
                Section {
                    t3SectionContent
                } header: {
                    Text("T3 Code").id(IntegrationStatus.Kind.t3)
                }

                ModelSettingsSection()
            }
            UpdatesSettingsSection()
            NotificationSettingsSection()

            mcpSection
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 600)
        .onAppear {
            keyDraft = linear.apiKey ?? ""
            showKey = linear.apiKey != nil
        }
        .task { t3ProjectCount = await Task.detached { T3Client.isInstalled ? T3Client.projects().count : 0 }.value }
        .task {
            if T3Client.isInstalled || !rexEnabled {
                await agents.refreshT3Control()
            }
        }
    }

    @ViewBuilder
    private var t3SectionContent: some View {
        LabeledContent("CLI") {
            Text(T3Client.isInstalled ? "~/.t3/bin/t3" : "Not found").foregroundStyle(.secondary)
        }
        LabeledContent("Projects") { Text("\(t3ProjectCount)").foregroundStyle(.secondary) }
        LabeledContent("Status") {
            Text(!T3Client.isInstalled ? "Not installed"
                 : agents.t3Reachable == false ? "Not reachable — is T3 Code running?" : "OK")
                .foregroundStyle(.secondary)
        }
        LabeledContent("Thread control") {
            HStack(spacing: 8) {
                if t3Connecting { ProgressView().controlSize(.small) }
                Text(!T3Client.isInstalled ? "Unavailable" : (agents.t3Control?.label ?? "Checking…"))
                    .foregroundStyle(T3Client.isInstalled && agents.t3Control == .connected ? .green : .secondary)
                if case .rejected? = agents.t3Control {
                    Button("Reconnect") { Task { await connectT3() } }.disabled(t3Connecting)
                }
                if T3Server.hasToken {
                    Button("Disconnect") {
                        T3Server.disconnect()
                        Task { await agents.refreshT3Control() }
                    }
                } else {
                    Button("Connect") { Task { await connectT3() } }
                        .disabled(t3Connecting || !T3Client.isInstalled)
                }
            }
        }
        if let t3ConnectError {
            Text(t3ConnectError).uiFont(.caption).foregroundStyle(.red)
        }
        Text("Thread control lets Clawban settle T3 threads. It uses a T3 session limited to reading and "
             + "operating threads. Disconnect forgets it here; revoke it in T3 or with `t3 auth session revoke`.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func connectT3() async {
        t3Connecting = true
        t3ConnectError = await agents.connectT3()
        t3Connecting = false
    }

    private var bridge: String { LocalAPIServer.bridgePath }

    @ViewBuilder
    private var mcpSection: some View {
        Section {
            LabeledContent("Bridge") {
                Text(bridge).uiFont(.caption) { $0.monospaced() }.foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            }
            LabeledContent("Local server") {
                if api.isRunning, let port = api.port {
                    Label("Running on 127.0.0.1:\(String(port)) · \(api.callCount) call(s)", systemImage: "circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label(api.lastError ?? "Not running", systemImage: "circle").foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Add to T3 Code / Claude Code") { register() }
                    .disabled(registering || MCPSetup.claudePath() == nil)
                Spacer()
                if registering { ProgressView().controlSize(.small) }
            }
            if rexEnabled {
                HStack(spacing: 8) {
                    Button("Add to Codex") { registerCodexMCP() }
                        .disabled(registeringRexMCP)
                        .accessibilityLabel("Add Clawban MCP server to Codex config")
                    Button("Add to Antigravity (agy)") { registerAntigravityMCP() }
                        .disabled(registeringRexMCP)
                        .accessibilityLabel("Add Clawban MCP server to Antigravity config")
                    Spacer()
                    if registeringRexMCP { ProgressView().controlSize(.small) }
                }
                ForEach(Array(rexMCPSteps.enumerated()), id: \.offset) { _, step in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(step.label, systemImage: step.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(step.ok ? .green : .red)
                        if !step.output.isEmpty {
                            Text(step.output).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
            }
            ForEach(Array(registerSteps.enumerated()), id: \.offset) { _, step in
                VStack(alignment: .leading, spacing: 2) {
                    Label(step.label, systemImage: step.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(step.ok ? .green : .red)
                    if !step.output.isEmpty {
                        Text(step.output).uiFont(.caption) { $0.monospaced() }.foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            snippet("Codex (~/.codex/config.toml)", MCPSetup.codexSnippet(bridge: bridge))
            snippet("Other MCP clients (JSON)", MCPSetup.jsonSnippet(bridge: bridge))
        } header: {
            Text("MCP")
        } footer: {
            Text(mcpFooter)
                .uiFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Built in steps: one long concatenation is too slow for the type checker.
    private var mcpFooter: String {
        let t3Dir: String = MCPSetup.t3ClaudeConfigDir().map { " (" + $0.replacingOccurrences(of: MCPSetup.home, with: "~") + ")" } ?? ""
        let cli: String = MCPSetup.claudePath() == nil ? ". Claude Code's CLI wasn't found." : "."
        return "Lets agents in T3 Code, Claude Code or Codex create boards, add cards, start agents and report progress. "
            + "The button registers the bridge with Claude Code for T3 Code's Claude config" + t3Dir
            + " and for your default Claude config" + cli
    }

    private func snippet(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).uiFont(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .controlSize(.small)
            }
            Text(text).uiFont(.caption) { $0.monospaced() }.textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func register() {
        registering = true
        registerSteps = []
        let bridge = bridge
        Task {
            let steps = await Task.detached { MCPSetup.register(bridge: bridge) }.value
            registerSteps = steps
            registering = false
        }
    }

    private func registerCodexMCP() {
        registeringRexMCP = true
        let bridge = bridge
        Task {
            let step = await Task.detached { MCPSetup.registerCodex(bridge: bridge) }.value
            rexMCPSteps = [step]
            registeringRexMCP = false
        }
    }

    private func registerAntigravityMCP() {
        registeringRexMCP = true
        let bridge = bridge
        Task {
            let step = await Task.detached { MCPSetup.registerAntigravity(bridge: bridge) }.value
            rexMCPSteps = [step]
            registeringRexMCP = false
        }
    }

    private func signIn() async {
        signingIn = true
        defer { signingIn = false; signInTask = nil }
        do {
            let name = try await linear.signIn()
            checkOK = true
            checkResult = "Connected as \(name)"
            await linear.syncAll()
        } catch is CancellationError {
            checkResult = nil
        } catch {
            checkOK = false
            checkResult = error.localizedDescription
        }
    }

    private func saveAndTest() async {
        checking = true
        defer { checking = false }
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let name = try await LinearClient(apiKey: key).viewerName()
            linear.saveKey(key)
            checkOK = true
            checkResult = "Connected as \(name)"
            await linear.syncAll()
        } catch {
            checkOK = false
            checkResult = error.localizedDescription
        }
    }
}

struct MenuBarView: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    @Environment(\.openWindow) private var openWindow
    @AppStorage("quickAddBoard") private var quickAddBoard: String = ""
    @State private var title = ""
    @State private var added: String?

    /// Menus can't host the animated icon view: emoji go in the title, images as a static thumbnail.
    @ViewBuilder
    private func quickAddLabel(_ b: Board) -> some View {
        switch b.icon {
        case .emoji(let e)?:
            Text("\(e) \(b.name)")
        case .image(let name)?:
            if let thumb = BoardIconCache.shared.thumbnail(name, in: store.iconsDirectory, size: 16) {
                Label { Text(b.name) } icon: { Image(nsImage: thumb) }
            } else {
                Label(b.name, systemImage: b.symbol)
            }
        case nil:
            Label(b.name, systemImage: b.symbol)
        }
    }

    private var targetBoard: Board? {
        store.board(UUID(uuidString: quickAddBoard)) ?? store.boards.first { !$0.isLinear } ?? store.boards.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quick add").uiFont(.headline)
            HStack {
                TextField("New card…", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Picker("", selection: Binding(get: { targetBoard?.id.uuidString ?? "" }, set: { quickAddBoard = $0 })) {
                    ForEach(store.boards) { b in quickAddLabel(b).tag(b.id.uuidString) }
                }
                .labelsHidden()
                .frame(width: 120)
            }
            if let added { Text(added).uiFont(.caption).foregroundStyle(.secondary) }

            let agentCards = store.agentCardsInFlight
                .sorted { (store.needsUser($0) ? 0 : 1) < (store.needsUser($1) ? 0 : 1) }
            if !agentCards.isEmpty {
                Divider()
                Text("Agents").uiFont(.headline)
                ForEach(agentCards) { card in
                    Button {
                        Task { @MainActor in _ = await AgentOpener.open(card: card, store: store) }
                    } label: {
                        HStack {
                            let yourTurn = store.awaitsUser(card)
                            Image(systemName: card.agent?.symbol(awaitingUser: yourTurn) ?? "gearshape")
                                .foregroundStyle(card.agent?.tint(awaitingUser: yourTurn) ?? .secondary)
                            Text(card.title).lineLimit(1)
                            Spacer()
                            Text(card.agent?.displayState(awaitingUser: yourTurn) ?? "").uiFont(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()
            HStack {
                Button("Open Clawban") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func add() {
        guard let board = targetBoard,
              let column = board.column(for: .todo) ?? board.column(for: .backlog) ?? board.columns.first(where: { !$0.hidden }),
              store.addCard(title: title, boardID: board.id, columnID: column.id) != nil else { return }
        added = "Added to \(board.name) → \(column.name)"
        title = ""
    }
}
