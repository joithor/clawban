import SwiftUI
import UserNotifications

/// Settings → Notifications: whether macOS lets Clawban notify, a test notification, and a way to fix it.
/// The app is ad-hoc signed, so a reinstall can reset or lose the permission.
struct NotificationSettingsSection: View {
    @State private var status: UNAuthorizationStatus?
    @State private var alertStyle: UNAlertStyle?
    @State private var sentTest = false

    static let systemSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!

    var body: some View {
        Section {
            LabeledContent("Permission") {
                Label(NotificationStatusText.status(status), systemImage: NotificationStatusText.symbol(status))
                    .foregroundStyle(NotificationStatusText.isAllowed(status) ? .green : status == .denied ? .red : .secondary)
            }
            if NotificationStatusText.isAllowed(status), let alertStyle {
                LabeledContent("Alert style") {
                    Text(NotificationStatusText.alertStyle(alertStyle))
                        .foregroundStyle(alertStyle == .none ? .orange : .secondary)
                }
            }
            HStack {
                if status == .notDetermined {
                    Button("Request Permission") { Task { await requestPermission() } }
                }
                if status == .denied || alertStyle == UNAlertStyle.none {
                    Button("Open Notification Settings") { NSWorkspace.shared.open(Self.systemSettingsURL) }
                }
                Button("Send Test Notification") {
                    AgentMonitor.deliverNotification(title: "Clawban test notification",
                                                     body: "Agent notifications will look like this.",
                                                     id: "clawban-test", cardID: nil)
                    sentTest = true
                    Task { await refresh() }
                }
                .disabled(status == .denied)
                Spacer()
                if sentTest { Text("Sent").uiFont(.caption).foregroundStyle(.secondary) }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text(NotificationStatusText.footer(status, alertStyle: alertStyle))
                .uiFont(.caption).foregroundStyle(.secondary)
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        status = settings.authorizationStatus
        alertStyle = settings.alertStyle
    }

    private func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        await refresh()
    }
}

/// Wording for the notification permission state.
enum NotificationStatusText {
    static func isAllowed(_ s: UNAuthorizationStatus?) -> Bool {
        s == .authorized || s == .provisional
    }

    static func status(_ s: UNAuthorizationStatus?) -> String {
        switch s {
        case nil: "Checking…"
        case .authorized?: "Allowed"
        case .provisional?: "Allowed quietly (provisional)"
        case .denied?: "Off"
        case .notDetermined?: "Not asked yet"
        @unknown default: "Unknown"
        }
    }

    static func symbol(_ s: UNAuthorizationStatus?) -> String {
        if isAllowed(s) { return "checkmark.circle.fill" }
        return s == .denied ? "xmark.octagon.fill" : "questionmark.circle"
    }

    static func alertStyle(_ a: UNAlertStyle) -> String {
        switch a {
        case .banner: "Banners"
        case .alert: "Alerts"
        case .none: "None (Notification Center only)"
        @unknown default: "Unknown"
        }
    }

    static func footer(_ s: UNAuthorizationStatus?, alertStyle: UNAlertStyle?) -> String {
        switch s {
        case .denied?:
            return "macOS has notifications off for Clawban, so you won't hear when an agent needs input. "
                + "Turn on Allow Notifications for Clawban in System Settings → Notifications."
        case .notDetermined?:
            return "Clawban hasn't been allowed to notify yet. Request permission to hear when an agent needs input."
        default:
            if isAllowed(s), alertStyle == UNAlertStyle.none {
                return "Notifications are allowed but don't show on screen. Pick Banners or Alerts for Clawban in "
                    + "System Settings → Notifications."
            }
            return "Clawban notifies when an agent needs input and when a PR is green and ready for review. Your mates can also notify you with a question. Reinstalling the app "
                + "can reset this permission."
        }
    }
}
