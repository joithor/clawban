import CoreGraphics
import Foundation

/// Where the app keeps its preferences. A `-demo` run uses its own suite, so profiling and UI work
/// never touch the real app's saved panel widths or board scroll offsets.
enum AppDefaults {
    static let demoSuite = "app.clawban.demo"
    static let current: UserDefaults = {
        let args = ProcessInfo.processInfo.arguments
        guard (args.contains("-demo") || args.contains("-demo-rex")),
              let d = UserDefaults(suiteName: demoSuite) else { return .standard }
        return d
    }()
}

/// Width limits of a resizable side panel, and the UserDefaults key its width is saved under.
/// One saved width per panel kind, shared by every board; the mate panel's is per board (`AppStore.matePanels`),
/// and its key here holds only the width from before that, the default for boards without their own.
struct PanelWidth: Equatable {
    var key: String
    var min: CGFloat
    var max: CGFloat
    var ideal: CGFloat
    /// The most of the room it docks in the panel may take, so the board keeps some space.
    var maxFraction: CGFloat = 1

    static let card = PanelWidth(key: "cardPanelWidth", min: 340, max: 900, ideal: 400, maxFraction: 0.75)
    static let mate = PanelWidth(key: "masterPanelWidth", min: 300, max: 4000, ideal: 380, maxFraction: 0.75)
    /// The split view enforces these itself; only the saved width needs clamping.
    static let sidebar = PanelWidth(key: "sidebarWidth", min: 200, max: 420, ideal: 230)

    /// The largest width that fits `available` (0 while unmeasured: no room cap). Never below `min`.
    func upperBound(available: CGFloat) -> CGFloat {
        guard available > 0 else { return max }
        return Swift.max(min, Swift.min(max, (available * maxFraction).rounded(.down)))
    }

    /// `width` clamped to the limits and the room. A saved width wider than a now-smaller window shrinks
    /// to fit; non-finite values fall back to `ideal`.
    func clamp(_ width: CGFloat, available: CGFloat = 0) -> CGFloat {
        let w = width.isFinite ? width : ideal
        return Swift.min(upperBound(available: available), Swift.max(min, w))
    }

    /// The saved width, clamped; `ideal` when none was saved yet.
    func saved(in defaults: UserDefaults = AppDefaults.current) -> CGFloat {
        guard let w = defaults.object(forKey: key) as? Double else { return ideal }
        return clamp(CGFloat(w))
    }

    func save(_ width: CGFloat, in defaults: UserDefaults = AppDefaults.current) {
        defaults.set(Double(clamp(width).rounded()), forKey: key)
    }

    /// The width while dragging an edge that sits on the panel's leading side: dragging left widens it.
    func dragged(from start: CGFloat, translation: CGFloat, available: CGFloat) -> CGFloat {
        clamp(start - translation, available: available)
    }
}
