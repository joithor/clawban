import AppKit
import SwiftUI

/// Rex's own app icon (read from the installed Rex.app bundle), for buttons that open a pane in Rex.
/// Falls back to a clean terminal SF Symbol when Rex.app isn't installed in a standard Applications location.
struct RexLogo: View {
    var size: CGFloat = 15

    private static let icon: NSImage? = {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexClient.rexAppBundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        for path in [
            "/Applications/Rex.app",
            NSHomeDirectory() + "/Applications/Rex.app",
            NSHomeDirectory() + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app",
        ] where FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return nil
    }()

    private static func sizedIcon(_ size: CGFloat) -> NSImage? {
        guard let base = Self.icon, let copy = base.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    var body: some View {
        if let icon = Self.sizedIcon(size) {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            Image(systemName: "terminal.fill").font(.system(size: max(size - 2, 9)))
        }
    }
}

/// Runtime-aware icon helper rendering `RexLogo` for `.rex` and `T3Logo` for `.t3`.
struct AgentRuntimeLogo: View {
    var runtime: AgentRuntimeKind
    var size: CGFloat = 15

    var body: some View {
        switch runtime {
        case .rex: RexLogo(size: size)
        case .t3: T3Logo(size: size)
        }
    }
}
