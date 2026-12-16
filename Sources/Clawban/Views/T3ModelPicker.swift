import SwiftUI

/// A menu of the models T3 Code offers, grouped by provider. Each names its provider, so the closed menu does too.
/// nil is "not set": `unset` says what happens then.
struct T3ModelPicker: View {
    var title: String
    var unset: String
    var providers: [T3Provider]
    @Binding var selection: T3ModelChoice?

    var body: some View {
        Picker(title, selection: $selection) {
            Text(unset).tag(T3ModelChoice?.none)
            // A saved model T3 no longer lists stays selected and visible.
            if let s = selection, T3Models.name(of: s, in: providers) == nil {
                Text(providers.isEmpty ? s.stored : "\(s.stored) (not available in T3)").tag(Optional(s))
            }
            ForEach(providers) { p in
                let shown = p.models.filter { !$0.hidden || selection == T3ModelChoice(provider: p.id, model: $0.slug) }
                if !shown.isEmpty {
                    Section {
                        ForEach(shown) { m in
                            Text("\(m.name) · \(T3Models.label(of: p, in: providers))").tag(Optional(T3ModelChoice(provider: p.id, model: m.slug)))
                        }
                    }
                }
            }
        }
    }
}

/// Settings → Models: the default model, and one per kind of thread.
struct ModelSettingsSection: View {
    @AppStorage(T3Client.providerDefaultsKey) private var provider = ""
    @AppStorage(T3Client.modelDefaultsKey) private var model = ""
    @AppStorage(T3ThreadRole.mate.defaultsKey) private var mate = ""
    @AppStorage(T3ThreadRole.minion.defaultsKey) private var minion = ""
    @AppStorage(T3ThreadRole.agent.defaultsKey) private var agent = ""
    @AppStorage(RuntimeRegistry.rexEnabledKey) private var rexEnabled = false
    @State private var providers: [T3Provider] = []

    /// Hide the "no T3 models found" warning on Rex-only Macs where T3 Code isn't installed.
    static func showsMissingT3ModelsWarning(providersEmpty: Bool, t3Installed: Bool, rexEnabled: Bool) -> Bool {
        providersEmpty && (t3Installed || !rexEnabled)
    }

    var body: some View {
        Section("Models") {
            T3ModelPicker(title: "Default", unset: "Automatic", providers: providers, selection: Binding(
                get: { provider.isEmpty || model.isEmpty ? nil : T3ModelChoice(provider: provider, model: model) },
                set: { provider = $0?.provider ?? ""; model = $0?.model ?? "" }))
            rolePicker(.mate, $mate)
            rolePicker(.minion, $minion)
            rolePicker(.agent, $agent)
            if Self.showsMissingT3ModelsWarning(providersEmpty: providers.isEmpty,
                                                t3Installed: T3Client.isInstalled,
                                                rexEnabled: rexEnabled) {
                Text("Couldn't find any models in T3 Code. Open T3 Code and enable a provider there.")
                    .uiFont(.caption).foregroundStyle(.orange)
            }
            Text("For threads Clawban starts from now on; running threads keep their model. Automatic uses the T3 "
                 + "project's default model, then the model last used in that project. A board can have its own models "
                 + "in Board Settings.")
                .uiFont(.caption).foregroundStyle(.secondary)
        }
        .onAppear { providers = T3Client.isInstalled ? T3Models.load() : [] }
    }

    private func rolePicker(_ role: T3ThreadRole, _ value: Binding<String>) -> some View {
        T3ModelPicker(title: role.label, unset: "Same as default", providers: providers, selection: Binding(
            get: { T3ModelChoice(stored: value.wrappedValue) },
            set: { value.wrappedValue = $0?.stored ?? "" }))
    }
}
