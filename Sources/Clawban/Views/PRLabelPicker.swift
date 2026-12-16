import SwiftUI

/// Board Settings' "Labels for agent PRs" editor. With a repo and a signed-in gh it lists the repo's labels
/// (chips plus a searchable "Add label" popover); otherwise, or when loading fails, a comma-separated text
/// field. Either way it edits `text`, the same comma-separated string the sheet saves.
struct PRLabelPicker: View {
    @Binding var text: String
    /// The board's repo folder (its T3 project's workspaceRoot).
    var repoRoot: String?
    /// The gh binary when installed and signed in.
    var ghPath: String?
    var loader: GitHubLabelLoader
    /// Repos of cards with their own project, other than the board's.
    var otherRepos: [String] = []
    /// A themed one-row layout for "PR Labels…" and the New T3 Session sheet, with its own help text.
    var compact = false
    var compactHelp: String?

    @State private var showingList = false
    @State private var query = ""

    private var selected: [String] { PRLabelLogic.parse(text) }
    private var canPick: Bool { repoRoot != nil && ghPath != nil }
    private var state: GitHubLabelLoader.State? { repoRoot.flatMap { loader.state(for: $0) } }
    private var repoName: String { repoRoot.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "the repo" }

    var body: some View {
        Group {
            if canPick, case .failed(let message)? = state {
                textField
                HStack(alignment: .firstTextBaseline) {
                    Label("Couldn't load labels: \(message)", systemImage: "exclamationmark.triangle.fill")
                        .uiFont(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") { Task { await load(force: true) } }.controlSize(.small)
                }
            } else if canPick {
                picker
            } else {
                textField
            }
            if !helpText.isEmpty { Text(helpText).uiFont(.caption).foregroundStyle(.secondary) }
        }
        .task(id: "\(repoRoot ?? "")|\(ghPath ?? "")") { await load(force: false) }
    }

    private var helpText: String {
        if compact { return compactHelp ?? "" }
        var s = canPick && !isFailed
            ? "GitHub labels from \(repoName), added once to each PR an agent opens for this board."
            : "Comma-separated GitHub labels added once to each PR an agent opens for this board. They must already exist in the repo."
        if !otherRepos.isEmpty {
            s += " Some cards use another repo; the labels must exist in each repo."
        }
        return s
    }

    private var isFailed: Bool {
        if case .failed? = state { return true }
        return false
    }

    private func load(force: Bool) async {
        guard let repoRoot, let ghPath else { return }
        await loader.load(root: repoRoot, force: force, runner: GitHubLabelLoader.ghRunner(ghPath))
    }

    private func setSelected(_ labels: [String]) { text = PRLabelLogic.format(labels) }

    // MARK: Text field fallback

    private var textField: some View {
        TextField("Labels", text: $text, prompt: Text("security-audit, ai-generated"))
    }

    // MARK: Picker

    private var labels: [GitHubLabel]? {
        if case .loaded(let l)? = state { return l }
        return nil
    }

    @ViewBuilder private var picker: some View {
        if compact {
            pickerBody(alignment: .leading)
        } else {
            LabeledContent("Labels") { pickerBody(alignment: .trailing) }
        }
    }

    private func pickerBody(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 6) {
            if !selected.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(selected, id: \.self) { chip($0) }
                }
            }
            HStack(spacing: 6) {
                if labels == nil {
                    ProgressView().controlSize(.small)
                    Text("Loading labels…").uiFont(.caption).foregroundStyle(.secondary)
                }
                Button { query = ""; showingList = true } label: { Label("Add label", systemImage: "plus") }
                    .controlSize(.small)
                    .disabled(labels == nil)
                    .popover(isPresented: $showingList, arrowEdge: .bottom) { list }
            }
        }
    }

    private func chip(_ name: String) -> some View {
        let label = labels.flatMap { GitHubLabelLogic.label(named: name, in: $0) }
        let missing = labels != nil && label == nil
        let bg = label.flatMap { Color(hex: $0.colorHex) } ?? Color.secondary.opacity(0.2)
        let fg: Color = label.map { GitHubLabelLogic.usesDarkText($0.colorHex) ? .black : .white } ?? .primary
        return HStack(spacing: 3) {
            if missing {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(label?.name ?? name).lineLimit(1)
            Button { setSelected(GitHubLabelLogic.toggled(name, in: selected)) } label: {
                Image(systemName: "xmark").uiFont(size: 8, weight: .bold)
            }
            .buttonStyle(.plain)
            .help("Remove \(name)")
        }
        .uiFont(.caption) { $0.weight(.medium) }
        .foregroundStyle(fg)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(bg, in: Capsule())
        .help(missing ? "Not in \(repoName): create it on GitHub or remove it." : (label?.description ?? ""))
    }

    private var list: some View {
        let all = labels ?? []
        let shown = GitHubLabelLogic.filter(all, query: query)
        return VStack(spacing: 0) {
            TextField("Search labels", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(8)
                .onSubmit { if let first = shown.first { toggle(first) } }
            Divider()
            if all.isEmpty {
                Text("\(repoName) has no labels. Create them on GitHub.")
                    .uiFont(.caption).foregroundStyle(.secondary).padding()
                Spacer(minLength: 0)
            } else if shown.isEmpty {
                Text("No labels match.").uiFont(.caption).foregroundStyle(.secondary).padding()
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown) { row($0) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 320, height: 320)
    }

    private func row(_ label: GitHubLabel) -> some View {
        Button { toggle(label) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark")
                    .uiFont(.caption) { $0.weight(.semibold) }
                    .opacity(GitHubLabelLogic.isSelected(label.name, in: selected) ? 1 : 0)
                Circle().fill(Color(hex: label.colorHex) ?? .gray).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label.name)
                    if !label.description.isEmpty {
                        Text(label.description).uiFont(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ label: GitHubLabel) {
        // A selected name in another case is removed; a new one uses the repo's spelling.
        setSelected(GitHubLabelLogic.toggled(label.name, in: selected))
    }
}

/// One card's (or new session's) PR labels, starting from the board's. Any change from the board's becomes the
/// card's override (empty: no labels); "Use board labels" goes back. Used by New T3 Session and "PR Labels…".
struct PRLabelsField: View {
    @Environment(AgentMonitor.self) private var agents
    var boardLabels: [String]
    /// The card's project folder; nil until a project is chosen.
    var repoRoot: String?
    /// The override so far; nil uses the board's.
    var initial: [String]?
    var onChange: ([String]?) -> Void

    @State private var text = ""
    @State private var loader = GitHubLabelLoader()
    @State private var ghPath: String?

    private var override: [String]? { PRLabelLogic.override(PRLabelLogic.parse(text), board: boardLabels) }

    var body: some View {
        let gh = agents.prs.gh
        VStack(alignment: .leading, spacing: 6) {
            PRLabelPicker(text: $text, repoRoot: repoRoot, ghPath: gh == .ready ? ghPath : nil, loader: loader,
                          compact: true, compactHelp: "Added once to each PR this card's agent opens. They must exist in the repo.")
            HStack(spacing: 6) {
                Text(status).uiFont(.caption).foregroundStyle(.secondary)
                if override != nil {
                    Button("Use board labels") { text = PRLabelLogic.format(boardLabels) }
                        .buttonStyle(.link).uiFont(.caption)
                }
            }
        }
        .onAppear { text = PRLabelLogic.format(initial ?? boardLabels) }
        .onChange(of: text) { _, _ in
            if override != initial.map(PRLabelLogic.normalize) { onChange(override) }
        }
        .task(id: gh) { ghPath = await agents.prs.usableGH() }
    }

    private var status: String {
        guard let o = override else { return boardLabels.isEmpty ? "The board has no PR labels." : "The board's labels." }
        if o.isEmpty { return boardLabels.isEmpty ? "No labels." : "No labels: the board's aren't added." }
        return boardLabels.isEmpty ? "This card's own labels." : "Replaces the board's (\(PRLabelLogic.format(boardLabels)))."
    }
}
