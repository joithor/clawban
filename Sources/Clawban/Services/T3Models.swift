import Foundation

/// A provider instance id plus model slug, always passed to `t3 thread start` together.
struct T3ModelChoice: Hashable, Codable, Sendable {
    var provider: String
    var model: String
}

/// Stored in UserDefaults as `provider/model`. Split at the first slash: slugs can contain one, instance ids can't.
extension T3ModelChoice {
    init?(stored: String?) {
        guard let parts = stored?.split(separator: "/", maxSplits: 1), parts.count == 2 else { return nil }
        self.init(provider: String(parts[0]), model: String(parts[1]))
    }

    var stored: String { "\(provider)/\(model)" }
}

/// What a thread Clawban starts is for. Each can have its own model.
enum T3ThreadRole: String, CaseIterable, Identifiable, Sendable {
    case mate, minion, agent

    var id: String { rawValue }
    var label: String {
        switch self {
        case .mate: "Mates"
        case .minion: "Minions"
        case .agent: "Card agents"
        }
    }
    /// UserDefaults key of this role's model (`T3ModelChoice.stored`); empty or missing uses the default model.
    var defaultsKey: String { "t3Model.\(rawValue)" }
}

/// A board's own models; a nil one follows Settings.
struct BoardModels: Codable, Hashable {
    var mate: T3ModelChoice?
    var minion: T3ModelChoice?
    var agent: T3ModelChoice?

    var isEmpty: Bool { mate == nil && minion == nil && agent == nil }

    subscript(role: T3ThreadRole) -> T3ModelChoice? {
        get {
            switch role {
            case .mate: mate
            case .minion: minion
            case .agent: agent
            }
        }
        set {
            switch role {
            case .mate: mate = newValue
            case .minion: minion = newValue
            case .agent: agent = newValue
            }
        }
    }
}

/// A provider set up in T3 Code and the models it offers.
struct T3Provider: Equatable, Identifiable {
    struct Model: Equatable, Identifiable {
        var slug: String
        var name: String
        var aliases: [String] = []
        /// Hidden from T3's model picker by the user: left out of Clawban's too, but still usable by name.
        var hidden = false
        var id: String { slug }
    }

    var id: String
    var name: String
    var models: [Model]
}

/// The models T3 Code offers. T3's CLI can't list them, so this reads (only) the provider snapshots T3 keeps in
/// `~/.t3/caches/<instance>.json`, and the models hidden in T3's settings.
enum T3Models {
    private static var t3Home: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")
    }

    /// The enabled providers that have models, by name. Empty when T3's files can't be read.
    static func load(caches: URL = t3Home.appendingPathComponent("caches"),
                     settings: URL = t3Home.appendingPathComponent("userdata/settings.json")) -> [T3Provider] {
        let hidden = hiddenModels(settingsJSON: try? Data(contentsOf: settings))
        let files = (try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { provider(snapshotJSON: $0, hidden: hidden) } }
            .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    /// One provider snapshot, or nil when it's disabled, has no models, or the file is something else.
    static func provider(snapshotJSON data: Data, hidden: [String: Set<String>] = [:]) -> T3Provider? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["instanceId"] as? String, !id.isEmpty, obj["enabled"] as? Bool == true else { return nil }
        let models = (obj["models"] as? [[String: Any]] ?? []).compactMap { m -> T3Provider.Model? in
            guard let slug = m["slug"] as? String, !slug.isEmpty else { return nil }
            return T3Provider.Model(slug: slug, name: m["name"] as? String ?? slug, aliases: m["aliases"] as? [String] ?? [],
                                    hidden: hidden[id]?.contains(slug) == true)
        }
        return models.isEmpty ? nil : T3Provider(id: id, name: obj["displayName"] as? String ?? id, models: models)
    }

    /// Instance id → the slugs the user hid in T3's model picker.
    static func hiddenModels(settingsJSON data: Data?) -> [String: Set<String>] {
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prefs = obj["providerModelPreferences"] as? [String: Any] else { return [:] }
        return prefs.compactMapValues { ($0 as? [String: Any])?["hiddenModels"] as? [String] }.mapValues(Set.init)
    }

    /// "Claude Opus 5.5", or nil when T3 doesn't offer the model (any more).
    static func name(of choice: T3ModelChoice, in providers: [T3Provider]) -> String? {
        providers.first { $0.id == choice.provider }?.models.first { $0.slug == choice.model }?.name
    }

    /// The provider's name, with its instance id when another provider has the same name.
    static func label(of provider: T3Provider, in providers: [T3Provider]) -> String {
        providers.filter { $0.name == provider.name }.count > 1 ? "\(provider.name) (\(provider.id))" : provider.name
    }

    /// Finds the model an agent asked for by slug, name or alias, optionally narrowed to a provider (id or name,
    /// also as `provider/model`). Throws with the available models when there's no match or more than one.
    static func resolve(model: String, provider: String?, in providers: [T3Provider]) throws -> T3ModelChoice {
        var model = model, provider = provider
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        if provider == nil, let q = T3ModelChoice(stored: model),
           providers.isEmpty || providers.contains(where: { same($0.id, q.provider) }) {
            (provider, model) = (q.provider, q.model)
        }
        if providers.isEmpty {
            guard let provider else {
                throw T3Error(message: "Couldn't read T3 Code's models, so pass `provider` (T3's provider instance id) with the model's exact id.")
            }
            return T3ModelChoice(provider: provider, model: model)
        }
        let matches = providers
            .filter { p in provider.map { same(p.id, $0) || same(p.name, $0) } ?? true }
            .compactMap { p in
                (p.models.first { same($0.slug, model) }
                    ?? p.models.first { m in same(m.name, model) || m.aliases.contains { same($0, model) } })
                    .map { T3ModelChoice(provider: p.id, model: $0.slug) }
            }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            throw T3Error(message: "Several providers offer \"\(model)\": pass `provider` as one of "
                          + matches.map(\.provider).joined(separator: ", ") + ".")
        }
        let available = providers.compactMap { p -> String? in
            let shown = p.models.filter { !$0.hidden }.map(\.slug)
            return shown.isEmpty ? nil : "\(p.id): \(shown.joined(separator: ", "))"
        }
        throw T3Error(message: "T3 Code has no model \"\(model)\"" + (provider.map { " from provider \"\($0)\"" } ?? "")
                      + ". Available: " + available.joined(separator: "; ") + ".")
    }
}
