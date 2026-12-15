import AppKit
import XCTest
@testable import Clawban

@MainActor
final class SettingsFreezeTests: XCTestCase {
    func testThemeLightDarkToggleDoesNotFreezeMainWindow() {
        let themes = ThemeStore.shared
        let savedSelection = themes.selection
        let savedAppearance = themes.appearanceMode
        let savedSelectionDefault = UserDefaults.standard.object(forKey: ThemeStore.selectionDefaultsKey)
        let savedAppearanceDefault = UserDefaults.standard.object(forKey: ThemeStore.appearanceDefaultsKey)

        defer {
            themes.selection = savedSelection
            themes.appearanceMode = savedAppearance
            if let savedSelectionDefault {
                UserDefaults.standard.set(savedSelectionDefault, forKey: ThemeStore.selectionDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ThemeStore.selectionDefaultsKey)
            }
            if let savedAppearanceDefault {
                UserDefaults.standard.set(savedAppearanceDefault, forKey: ThemeStore.appearanceDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ThemeStore.appearanceDefaultsKey)
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        // Regression for WindowThemeBridge writing window.appearance synchronously while
        // ClawbanApp's .preferredColorScheme owns the same NSWindow appearance.
        let transitions: [(String, AppearanceMode, ThemeAppearance)] = [
            ("iris", .light, .light),
            ("iris", .dark, .dark),
            ("grove", .light, .light),
            ("grove", .dark, .dark),
            (T3BuiltInThemes.classicID, .dark, .dark),
        ]

        for (selection, mode, expectedAppearance) in transitions {
            let start = Date()
            themes.selection = selection
            themes.appearanceMode = mode
            XCTAssertEqual(themes.palette.appearance, expectedAppearance)
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.15))
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 2.0, "Theme switch to \(selection)/\(mode.rawValue) stalled the main thread")
        }
    }

    func testTranscriptScrollPinThreshold() {
        // Before layout has measured content/container, stay pinned.
        XCTAssertTrue(TranscriptScrollPin.isAtBottom(offset: 0, content: 0, container: 800))
        XCTAssertTrue(TranscriptScrollPin.isAtBottom(offset: 0, content: 4000, container: 0))

        // At bottom and within the 60pt tolerance.
        XCTAssertTrue(TranscriptScrollPin.isAtBottom(offset: 3200, content: 4000, container: 800))
        XCTAssertTrue(TranscriptScrollPin.isAtBottom(offset: 3140, content: 4000, container: 800))

        // Scrolled past the 60pt threshold.
        XCTAssertFalse(TranscriptScrollPin.isAtBottom(offset: 3139, content: 4000, container: 800))
        XCTAssertFalse(TranscriptScrollPin.isAtBottom(offset: 2000, content: 4000, container: 800))
    }

    func testMateChatRetainsDraftAcrossThreadLookups() {
        let id = "test-draft-\(UUID().uuidString)"
        let chat = MateChat.forThread(id)
        chat.draft = "half-typed message"
        chat.setAsideRequestID = "req-42"

        let reopened = MateChat.forThread(id)
        XCTAssertEqual(reopened.draft, "half-typed message")
        XCTAssertEqual(reopened.setAsideRequestID, "req-42")
    }
}
