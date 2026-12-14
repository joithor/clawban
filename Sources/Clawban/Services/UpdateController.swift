import Foundation
import Observation
import Sparkle

/// Self-update through Sparkle. Release builds (`scripts/publish-update.sh`) check the appcast on this repo's latest
/// GitHub release every hour, download in the background and offer to install; a local build never updates itself,
/// so one installed with `scripts/install.sh` isn't replaced by an older published release.
@Observable
@MainActor
final class UpdateController: NSObject {
    static let shared = UpdateController()

    /// False for local builds and tests: the menu item and Settings row say so instead.
    let enabled: Bool
    /// Mirrors `SPUUpdater.canCheckForUpdates` (false mid-check).
    private(set) var canCheck = false
    /// Whether Sparkle checks on its own every hour.
    var automaticChecks: Bool {
        get { access(keyPath: \.automaticChecks); return controller?.updater.automaticallyChecksForUpdates ?? false }
        set {
            withMutation(keyPath: \.automaticChecks) { controller?.updater.automaticallyChecksForUpdates = newValue }
        }
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    override init() {
        let flag = (Bundle.main.object(forInfoDictionaryKey: "ClawbanUpdatesEnabled") as? String) == "YES"
        enabled = flag && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        super.init()
        guard enabled else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let value = updater.canCheckForUpdates
            Task { @MainActor [weak self] in self?.canCheck = value }
        }
    }

    /// "0.1.42 (202612141530)".
    var versionLabel: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    func checkForUpdates() { controller?.checkForUpdates(nil) }
}
