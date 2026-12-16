import AppKit
import SwiftUI

/// T3 Code's own app icon (read from the installed app), for buttons that open a thread in T3. Falls back to a
/// symbol when T3 Code isn't installed.
struct T3Logo: View {
    var size: CGFloat = 15

    private static let icon: NSImage? = {
        for folder in ["/Applications/", NSHomeDirectory() + "/Applications/"] {
            for name in ["T3 Code (Beta).app", "T3 Code.app", "T3 Code (Nightly).app"]
            where FileManager.default.fileExists(atPath: folder + name) {
                return NSWorkspace.shared.icon(forFile: folder + name)
            }
        }
        return nil
    }()

    var body: some View {
        if let icon = Self.icon {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            Image(systemName: "arrow.up.forward.app").font(.system(size: size - 2))
        }
    }
}
