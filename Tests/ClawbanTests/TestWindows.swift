import AppKit

extension NSWindow {
    /// A real window for layout tests that nobody sees: fully transparent and click-through, so tests running on a Mac
    /// someone is using (the CI runner) don't flash windows or catch their clicks. Layout, scrolling and `sendEvent`
    /// work as in a visible window. `CLAWBAN_SHOW_TEST_WINDOWS=1` shows them, for debugging a test.
    static func forTest(_ rect: NSRect, styleMask: NSWindow.StyleMask = [.titled]) -> NSWindow {
        let window = NSWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if ProcessInfo.processInfo.environment["CLAWBAN_SHOW_TEST_WINDOWS"] == nil {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.transient, .ignoresCycle]
        }
        return window
    }
}
