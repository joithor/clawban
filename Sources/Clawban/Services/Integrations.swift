import Foundation
import Observation

/// One outside service Clawban uses, as the sidebar's status and its popover show it. Add a service by adding a case
/// to `Kind` and a function that builds its status; the footer stays one line however many there are.
struct IntegrationStatus: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case t3, rex, linear, grafana

        var name: String {
            switch self {
            case .t3: "T3 Code"
            case .rex: "Rex"
            case .linear: "Linear"
            case .grafana: "Grafana"
            }
        }
    }

    /// Worst last, so the footer can show the highest.
    enum Level: Int, Comparable {
        /// Optional and not set up: nothing to fix.
        case off
        case ok
        case busy
        /// Something needs the user to set it up.
        case needsSetup
        case failing

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        var needsAttention: Bool { self >= .needsSetup }
    }

    /// What the popover's button does.
    enum Action: Equatable {
        /// Give Clawban its T3 session, right there.
        case connectT3
        case enableRex
        case retryRex
        case syncLinear
        /// Open Settings at the service's section.
        case setUp
    }

    var kind: Kind
    var level: Level
    var detail: String
    var action: Action?
    var actionTitle: String?

    var id: Kind { kind }

    // MARK: Services

    /// T3 Code is only "Connected" when Clawban can both read threads (the CLI) and change them (`control`, the
    /// session token): settling, renaming and answering need the second.
    static func t3(installed: Bool, reachable: Bool?, control: T3Server.Connection?) -> IntegrationStatus {
        guard installed else {
            return .init(kind: .t3, level: .needsSetup, detail: "The T3 Code CLI wasn't found (~/.t3/bin/t3).",
                         action: .setUp, actionTitle: "Set Up…")
        }
        if reachable == false || control == .serverDown {
            return .init(kind: .t3, level: .failing, detail: "Not reachable. Is T3 Code running?")
        }
        switch control {
        case .notConnected?:
            return .init(kind: .t3, level: .needsSetup,
                         detail: "Clawban can see threads but can't settle or rename them until you connect it.",
                         action: .connectT3, actionTitle: "Connect")
        case .rejected(let why)?:
            return .init(kind: .t3, level: .failing, detail: why, action: .connectT3, actionTitle: "Reconnect")
        case .connected?:
            return .init(kind: .t3, level: .ok, detail: "Connected")
        case .serverDown?, nil:
            return .init(kind: .t3, level: .busy, detail: "Checking…")
        }
    }

    static func rex(installed: Bool, enabled: Bool, reachable: Bool?) -> IntegrationStatus {
        guard enabled else {
            return .init(kind: .rex, level: installed ? .needsSetup : .off,
                         detail: installed ? "Rex CLI detected on this Mac. Enable Rex Runtime to run agents in Rex." : "Not enabled",
                         action: installed ? .enableRex : .setUp,
                         actionTitle: installed ? "Enable Rex…" : "Set Up…")
        }
        guard installed else {
            return .init(kind: .rex, level: .failing,
                         detail: "Rex CLI wasn't found in trusted directories.",
                         action: .setUp, actionTitle: "Set Up…")
        }
        switch reachable {
        case true?:
            return .init(kind: .rex, level: .ok, detail: "Connected")
        case false?:
            return .init(kind: .rex, level: .failing,
                         detail: "Rex server not reachable. Open Rex.app or start an agent.",
                         action: .retryRex, actionTitle: "Retry")
        case nil:
            return .init(kind: .rex, level: .busy, detail: "Checking…")
        }
    }

    /// `needed`: there are boards that sync with Linear, so being signed out is a problem rather than a choice.
    static func linear(configured: Bool, needed: Bool, syncing: Bool, error: String?, syncedAt: Date?,
                       now: Date = .now) -> IntegrationStatus {
        guard configured else {
            return .init(kind: .linear, level: needed ? .needsSetup : .off,
                         detail: needed ? "Sign in to sync your Linear boards." : "Not set up",
                         action: .setUp, actionTitle: "Set Up…")
        }
        if syncing { return .init(kind: .linear, level: .busy, detail: "Syncing…") }
        if let error {
            return .init(kind: .linear, level: .failing, detail: error, action: .syncLinear, actionTitle: "Try Again")
        }
        let detail = syncedAt.map { at in
            now.timeIntervalSince(at) < 60 ? "Synced just now"
                : "Synced \(at.formatted(.relative(presentation: .named)))"
        } ?? "Connected"
        return .init(kind: .linear, level: .ok, detail: detail, action: .syncLinear, actionTitle: "Sync Now")
    }

    enum GrafanaCheck: Equatable {
        case off
        /// Saved but not tried yet: never called connected.
        case saved
        case connected(String)
        case failed(String)
    }

    static func grafana(_ check: GrafanaCheck) -> IntegrationStatus {
        switch check {
        case .off: .init(kind: .grafana, level: .off, detail: "Not set up", action: .setUp, actionTitle: "Set Up…")
        case .saved: .init(kind: .grafana, level: .busy, detail: "Checking…")
        case .connected(let org): .init(kind: .grafana, level: .ok, detail: "Connected to \(org)")
        case .failed(let why): .init(kind: .grafana, level: .failing, detail: why, action: .setUp, actionTitle: "Fix…")
        }
    }

    // MARK: Footer

    /// The footer's one line: what's wrong, else how many are connected.
    static func summary(_ all: [IntegrationStatus]) -> (text: String, level: Level) {
        let bad = all.filter(\.level.needsAttention)
        let level = bad.map(\.level).max()
        if let level, bad.count > 1 { return ("\(bad.count) integrations need attention", level) }
        if let level, let one = bad.first {
            return (level == .needsSetup ? "\(one.kind.name) needs setup" : "\(one.kind.name) has a problem", level)
        }
        // One still being checked or syncing isn't news, so it doesn't change the line.
        let on = all.filter { $0.level == .ok || $0.level == .busy }.count
        if on == 0 { return ("Set up integrations", .off) }
        return ("\(on) integration\(on == 1 ? "" : "s") connected", all.contains { $0.level == .ok } ? .ok : .busy)
    }
}

/// Which section Settings should scroll to when it's opened from elsewhere.
@MainActor @Observable
final class SettingsTarget {
    static let shared = SettingsTarget()
    var section: IntegrationStatus.Kind?
}
