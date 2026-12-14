import SwiftUI

/// Settings → Updates: the version, whether Clawban checks GitHub releases by itself, and a button to check now.
struct UpdatesSettingsSection: View {
    @State private var updates = UpdateController.shared

    var body: some View {
        Section {
            LabeledContent("Version", value: updates.versionLabel)
            if updates.enabled {
                Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticChecks },
                                                                        set: { updates.automaticChecks = $0 }))
                Button("Check for Updates…") { updates.checkForUpdates() }.disabled(!updates.enabled)
                if !updates.canCheck {
                    Text("An update check is in progress. If it gets stuck, Clawban resets it after 15 minutes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("This is a local build, so it doesn't update itself. Releases published from GitHub do.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Updates")
        }
    }
}
