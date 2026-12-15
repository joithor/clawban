import CoreGraphics
import Foundation
import Observation
import Sparkle

/// Self-update through Sparkle. Release builds (`scripts/publish-update.sh`) check the appcast on this repo's latest
/// GitHub release every 30 minutes, download in the background and offer to install; a local build never updates
/// itself, so one installed with `scripts/install.sh` isn't replaced by an older published release.
///
/// Sparkle has no way to cancel a session, and while one is open `canCheckForUpdates` is false (the greyed-out
/// "Check for Updates"). A session that never ends (a hung request, a prompt window lost behind others) would block
/// every later check, so a watchdog rebuilds the updater once checks have been blocked for `StuckWatch.limit`.
///
/// With "automatically download and install" on (`SUAutomaticallyUpdate`, the checkbox in Sparkle's update alert),
/// Sparkle downloads an update and holds it until the app quits. Clawban stays open for days, so the update never
/// lands, and later releases aren't fetched while one waits. Sparkle hands us a block that installs it right away;
/// Clawban runs it once the Mac has been idle for `WaitingUpdate.idleLimit`, or when "Restart to Update" is clicked.
struct WaitingUpdate {
    /// How long the Mac must go without keyboard or mouse input before a waiting update installs and relaunches.
    static let idleLimit: TimeInterval = 10 * 60

    static func shouldInstall(idleFor seconds: TimeInterval) -> Bool { seconds >= idleLimit }

    /// Seconds since the last keyboard, mouse or trackpad event in this login session.
    static func systemIdleSeconds() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }
}

struct StuckWatch: Equatable {
    /// How long checks may stay blocked before the updater is rebuilt.
    static let limit: TimeInterval = 15 * 60
    /// When checks became blocked, nil while they're allowed.
    private(set) var blockedSince: Date?

    /// Feed the current `canCheck`; true when it has been blocked past the limit (and the clock restarts).
    mutating func isStuck(canCheck: Bool, now: Date) -> Bool {
        if canCheck { blockedSince = nil; return false }
        guard let since = blockedSince else { blockedSince = now; return false }
        guard now.timeIntervalSince(since) >= Self.limit else { return false }
        blockedSince = now
        return true
    }
}

@Observable
@MainActor
final class UpdateController: NSObject {
    static let shared = UpdateController()

    /// False for local builds and tests: the menu item and Settings row say so instead.
    let enabled: Bool
    /// Mirrors `SPUUpdater.canCheckForUpdates` (false mid-check).
    private(set) var canCheck = false
    /// Version of a downloaded update waiting to install (e.g. "0.1.132"), nil when none is waiting.
    private(set) var waitingVersion: String?
    /// Whether Sparkle checks on its own every 30 minutes.
    var automaticChecks: Bool {
        get { access(keyPath: \.automaticChecks); return controller?.updater.automaticallyChecksForUpdates ?? false }
        set {
            withMutation(keyPath: \.automaticChecks) { controller?.updater.automaticallyChecksForUpdates = newValue }
        }
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private var stuck = StuckWatch()
    @ObservationIgnored private var lastBackgroundCheck = Date()
    @ObservationIgnored private var installWaiting: (() -> Void)?
    nonisolated static let checkInterval: TimeInterval = 30 * 60

    override init() {
        let flag = (Bundle.main.object(forInfoDictionaryKey: "ClawbanUpdatesEnabled") as? String) == "YES"
        enabled = flag && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        super.init()
        guard enabled else { return }
        startUpdater()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func startUpdater() {
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        controller.updater.updateCheckInterval = Self.checkInterval
        self.controller = controller
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let value = updater.canCheckForUpdates
            Task { @MainActor [weak self] in self?.canCheck = value }
        }
    }

    /// Once a minute: install a waiting update once the Mac is idle, rebuild a stuck updater, and make sure a
    /// background check has run in the last 30 minutes even if Sparkle's own timer was lost (sleep, a reset).
    func tick(now: Date = Date(), idleSeconds: TimeInterval = WaitingUpdate.systemIdleSeconds()) {
        guard let controller else { return }
        if installWaiting != nil, WaitingUpdate.shouldInstall(idleFor: idleSeconds) {
            installWaitingUpdate()
            return
        }
        if stuck.isStuck(canCheck: controller.updater.canCheckForUpdates, now: now) {
            observation = nil
            installWaiting = nil           // the block belongs to the session being dropped
            waitingVersion = nil
            self.controller = nil          // dropping it ends the stuck session
            startUpdater()
            lastBackgroundCheck = now
            self.controller?.updater.checkForUpdatesInBackground()
            return
        }
        if automaticChecks, now.timeIntervalSince(lastBackgroundCheck) >= Self.checkInterval {
            lastBackgroundCheck = now
            if controller.updater.canCheckForUpdates { controller.updater.checkForUpdatesInBackground() }
        }
    }

    /// "0.1.42 (202612141530)".
    var versionLabel: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    func checkForUpdates() { controller?.checkForUpdates(nil) }

    /// Quits, installs the waiting update and relaunches. No-op when nothing is waiting.
    func installWaitingUpdate() {
        guard let install = installWaiting else { return }
        installWaiting = nil
        waitingVersion = nil
        install()
    }

    fileprivate func updateIsWaiting(version: String, install: @escaping () -> Void) {
        installWaiting = install
        waitingVersion = version
    }
}

extension UpdateController: SPUUpdaterDelegate {
    /// Sparkle downloaded an update and will install it when the app quits. Keep the block that installs it now.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        MainActor.assumeIsolated { updateIsWaiting(version: version, install: immediateInstallHandler) }
        return true
    }
}
