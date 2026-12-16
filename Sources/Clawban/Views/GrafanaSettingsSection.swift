import SwiftUI

/// Settings → Grafana: the URL and a service-account token that canvases query (see `GrafanaClient`).
/// The token is saved by `Secrets` (a file only this user can read); it is never shown again, and never reaches a canvas page or the mate.
struct GrafanaSettingsSection: View {
    @AppStorage(GrafanaClient.urlKey) private var url = ""
    @State private var tokenDraft = ""
    @State private var hasToken = false
    @State private var checking = false
    @State private var result: String?
    @State private var ok = false

    var body: some View {
        Section {
            TextField("URL", text: $url, prompt: Text("https://grafana.example.com"))
                .textContentType(.URL)
            SecureField("Service-account token", text: $tokenDraft,
                        prompt: Text(hasToken ? "Saved — type to replace" : "glsa_…"))
            HStack {
                Button("Save & Test") { Task { await saveAndTest() } }
                    .disabled(checking || GrafanaClient.normalizedURL(url) == nil || (tokenDraft.isEmpty && !hasToken))
                if hasToken {
                    Button("Remove Token", role: .destructive) {
                        Secrets.remove(GrafanaClient.keyAccount)
                        hasToken = false
                        tokenDraft = ""
                        result = nil
                    }
                }
                Spacer()
                if checking { ProgressView().controlSize(.small) }
            }
            if let result {
                Label(result, systemImage: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(ok ? .green : .red)
            }
        } header: {
            Text("Grafana").id(IntegrationStatus.Kind.grafana)
                .onAppear { hasToken = Secrets.get(GrafanaClient.keyAccount) != nil }
        } footer: {
            Text("A data source for mates' canvases: they can chart Prometheus and ClickHouse queries live. Create a "
                 + "service account with the Viewer role in Grafana → Administration → Service accounts and paste its "
                 + "token. It is saved on this Mac in a file only you can read; mates never see it, they only name queries Clawban runs. "
                 + "Logs and SQL databases are not queryable.")
                .uiFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func saveAndTest() async {
        checking = true
        defer { checking = false }
        let token = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var client = GrafanaClient(baseURL: GrafanaClient.normalizedURL(url), token: token.isEmpty ? Secrets.get(GrafanaClient.keyAccount) : token)
        client.baseURL = GrafanaClient.normalizedURL(url)
        do {
            let org = try await client.check()
            let sources = try await client.datasources()
            if !token.isEmpty { Secrets.set(token, for: GrafanaClient.keyAccount) }
            hasToken = Secrets.get(GrafanaClient.keyAccount) != nil
            tokenDraft = ""
            ok = true
            result = "Connected to \(org): \(sources.filter(\.allowed).count) queryable datasource(s)"
        } catch {
            ok = false
            result = error.localizedDescription
        }
    }
}
