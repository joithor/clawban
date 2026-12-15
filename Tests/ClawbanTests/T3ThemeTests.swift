import XCTest
@testable import Clawban

final class T3ThemeTests: XCTestCase {
    // MARK: CSS Color Parsing

    func testParseHexAndFunctions() {
        XCTAssertEqual(ThemeColor.parse("#1d1929")?.cssString, "#1D1929")
        XCTAssertEqual(ThemeColor.parse("#abc")?.cssString, "#AABBCC")
        XCTAssertEqual(ThemeColor.parse("#ff008880")?.a ?? 0, 128.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(ThemeColor.parse("rgb(29, 25, 41)")?.cssString, "#1D1929")
        XCTAssertEqual(ThemeColor.parse("rgba(29, 25, 41, 0.5)")?.a ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(ThemeColor.parse("hsl(270 100% 50%)")?.cssString, "#8000FF")
        XCTAssertNil(ThemeColor.parse("not-a-color"))
        XCTAssertNil(ThemeColor.parse(""))
    }

    func testParseOKLCHMatchesT3IrisExactHex() {
        // Verified against T3 Code's iris dark canvas (#1D1929) and accent (#9D7DF2).
        let canvas = ThemeColor.parse("oklch(0.225975 0.031062 293.741)")
        XCTAssertEqual(canvas?.cssString, "#1D1929")

        let accent = ThemeColor.parse("oklch(0.671712 0.169136 293.929)")
        XCTAssertEqual(accent?.cssString, "#9D7DF2")

        let withAlpha = ThemeColor.parse("oklch(67.1712% 0.169136 293.929 / 50%)")
        XCTAssertEqual(withAlpha?.a ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(withAlpha?.r ?? 0, accent?.r ?? -1, accuracy: 0.02)
    }

    // MARK: Built-in & Derived Palettes

    func testAllBuiltInThemesHaveDistinctSurfacesAndReadableContrast() {
        for preset in T3BuiltInThemes.all {
            for appearance in ThemeAppearance.allCases {
                let p = preset.palette(for: appearance)
                XCTAssertEqual(p.appearance, appearance)
                XCTAssertGreaterThan(p.columnColor.distance(to: p.cardColor), 0.035,
                                     "\(preset.id) \(appearance) card should clearly separate from column")
                XCTAssertGreaterThan(p.cardColor.distance(to: p.cardHoverColor), 0.015,
                                     "\(preset.id) \(appearance) hover should separate from card")
                XCTAssertGreaterThan(p.sidebarColor.distance(to: p.sidebarRowSelectedColor), 0.035,
                                     "\(preset.id) \(appearance) selected sidebar row should separate from sidebar")
                XCTAssertGreaterThanOrEqual(p.textColor.contrastRatio(against: p.cardColor), 6.9,
                                            "\(preset.id) \(appearance) text contrast")
                XCTAssertGreaterThanOrEqual(p.textDimColor.contrastRatio(against: p.cardColor), 4.4,
                                            "\(preset.id) \(appearance) dim text contrast")
                XCTAssertGreaterThanOrEqual(p.sidebarTextColor.contrastRatio(against: p.sidebarRowSelectedColor), 5.4,
                                            "\(preset.id) \(appearance) sidebar selected text contrast")
                XCTAssertGreaterThanOrEqual(p.accentForegroundColor.contrastRatio(against: p.accentColor), 3.4,
                                            "\(preset.id) \(appearance) accent button foreground contrast")
            }
        }
    }

    func testMinimalCustomThemeDerivesFullKanbanHierarchy() {
        let p = ThemePalette.fromT3Colors(
            id: "purple-minimal",
            name: "Purple Minimal",
            appearance: .dark,
            colors: ["canvas": "#161026", "accent": "#a855f7"]
        )
        XCTAssertEqual(p.canvasColor.cssString, "#161026")
        XCTAssertEqual(p.accentColor.cssString, "#A855F7")
        XCTAssertGreaterThan(p.columnColor.distance(to: p.canvasColor), 0.02)
        XCTAssertGreaterThan(p.cardColor.distance(to: p.columnColor), 0.02)
        XCTAssertGreaterThanOrEqual(p.textColor.contrastRatio(against: p.cardColor), 7.0)
    }

    func testLegacyThemeIDNormalization() {
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-iris"), "iris")
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-chat-dark"), "t3-chat")
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-grove"), "grove")
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-ocean"), "ocean")
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-ember"), "ember")
        XCTAssertEqual(T3BuiltInThemes.normalizeID("t3-code"), T3BuiltInThemes.defaultID)
        XCTAssertEqual(T3BuiltInThemes.normalizeID("system"), T3BuiltInThemes.defaultID)
        XCTAssertEqual(T3BuiltInThemes.normalizeID("my-custom"), "my-custom")
    }

    // MARK: Chromium LevelDB (Snappy, WAL .log, SSTable .ldb)

    func testSnappyDecompressionHandlesLiteralsAndBackReferences() {
        // "abcabcabc" = uncompressed len 9, literal "abc" (tag (2<<2)|0 = 0x08), copy len=6 offset=3 (tag ((6-4)<<2)|1 = 0x09, 0x03)
        let compressed: [UInt8] = [9, 0x08, 0x61, 0x62, 0x63, 0x09, 0x03]
        let out = ChromiumLevelDB.snappyDecompress(compressed)
        XCTAssertEqual(out.flatMap { String(bytes: $0, encoding: .utf8) }, "abcabcabc")
    }

    func testChromiumKeyAndValueDecoding() {
        var utf8Key = Data("_t3code://app".utf8)
        utf8Key.append(contentsOf: [0x00, 0x01])
        utf8Key.append(contentsOf: "t3code:theme".utf8)
        let decodedUTF8 = ChromiumLevelDB.decodeLocalStorageKey(utf8Key)
        XCTAssertEqual(decodedUTF8?.origin, "t3code://app")
        XCTAssertEqual(decodedUTF8?.key, "t3code:theme")

        // UTF-16LE key & value
        var utf16Key = Data("_t3code://app".utf8)
        utf16Key.append(contentsOf: [0x00, 0x00])
        utf16Key.append("t3code:theme".data(using: .utf16LittleEndian)!)
        let decodedUTF16 = ChromiumLevelDB.decodeLocalStorageKey(utf16Key)
        XCTAssertEqual(decodedUTF16?.origin, "t3code://app")
        XCTAssertEqual(decodedUTF16?.key, "t3code:theme")

        var utf16Val = Data([0x00])
        utf16Val.append("iris".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(ChromiumLevelDB.decodeLocalStorageValue(utf16Val), "iris")
    }

    func testLevelDBWALAndSSTableSequenceResolutionAndTombstones() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clawban-ldb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // SSTable with seq 10: t3code:theme = "grove", t3code:theme-halves:v1 = {"dark":"ocean"}
        let ldb = buildTestSSTable([
            (lsKey("t3code://app", "t3code:theme"), 10, lsVal("grove")),
            (lsKey("t3code://app", "t3code:theme-halves:v1"), 11, lsVal(#"{"dark":"ocean"}"#)),
        ])
        try ldb.write(to: dir.appendingPathComponent("000001.ldb"))

        // WAL with seq 20: overwrite t3code:theme = "iris", delete t3code:theme-halves:v1, set appearance = "dark"
        let wal = buildTestWAL(baseSeq: 20, ops: [
            .put(lsKey("t3code://app", "t3code:theme"), lsVal("iris")),
            .delete(lsKey("t3code://app", "t3code:theme-halves:v1")),
            .put(lsKey("t3code://app", "t3code:theme-appearance-mode"), lsVal("dark")),
        ])
        try wal.write(to: dir.appendingPathComponent("000002.log"))

        let result = ChromiumLevelDB.readLocalStorage(in: dir)
        XCTAssertEqual(result["t3code:theme"], "iris")
        XCTAssertEqual(result["t3code:theme-appearance-mode"], "dark")
        XCTAssertNil(result["t3code:theme-halves:v1"])
    }

    // MARK: T3ThemeReader & ThemeStore Integration

    func testReaderResolvesSplitHalvesAndEnvironmentCustomThemes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clawban-t3-\(UUID().uuidString)")
        let ldbDir = root.appendingPathComponent("leveldb")
        let themesDir = root.appendingPathComponent("themes")
        try FileManager.default.createDirectory(at: ldbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Publish a custom purple environment theme in ~/.t3/userdata/themes/ultraviolet.json (dark only)
        let customJSON = #"""
        {
          "name": "Ultraviolet",
          "appearance": "dark",
          "colors": {
            "canvas": "#140d24",
            "sidebar": "#1b1130",
            "muted": "#23163d",
            "secondary": "#2c1d4d",
            "accent": "#c084fc",
            "text": "#f8f4ff"
          }
        }
        """#
        try Data(customJSON.utf8).write(to: themesDir.appendingPathComponent("ultraviolet.json"))

        // Local storage picks split halves: light = ocean, dark = ultraviolet
        let wal = buildTestWAL(baseSeq: 1, ops: [
            .put(lsKey("t3code://app", "t3code:theme"), lsVal("iris")),
            .put(lsKey("t3code://app", "t3code:theme-appearance-mode"), lsVal("system")),
            .put(lsKey("t3code://app", "t3code:theme-halves:v1"), lsVal(#"{"light":"ocean","dark":"ultraviolet"}"#)),
        ])
        try wal.write(to: ldbDir.appendingPathComponent("000001.log"))

        let paths = T3ThemeReader.Paths(
            levelDBDirectories: [ldbDir],
            settingsURL: root.appendingPathComponent("settings.json"),
            environmentThemesDir: themesDir,
            environmentIDURL: root.appendingPathComponent("environment-id")
        )
        let snap = T3ThemeReader.read(paths: paths)
        XCTAssertTrue(snap.detected)
        XCTAssertEqual(snap.customThemes.map(\.id), ["ultraviolet"])

        let darkResolved = snap.resolve(systemDark: true)
        XCTAssertEqual(darkResolved?.definition.id, "ultraviolet")
        XCTAssertEqual(darkResolved?.appearance, .dark)
        XCTAssertEqual(darkResolved?.palette.accentColor.cssString, "#C084FC")

        let lightResolved = snap.resolve(systemDark: false)
        XCTAssertEqual(lightResolved?.definition.id, "ocean")
        XCTAssertEqual(lightResolved?.appearance, .light)
    }

    func testReaderHonorsNewerSettingsDefaultThemeUntilApplied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clawban-t3-settings-\(UUID().uuidString)")
        let ldbDir = root.appendingPathComponent("leveldb")
        try FileManager.default.createDirectory(at: ldbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "env-123\n".write(to: root.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        let settings = #"""
        {"defaultTheme":"iris","defaultThemeSetAt":"2026-12-14T10:00:00Z","defaultAppearance":"dark","defaultAppearanceSetAt":"2026-12-14T10:00:00Z"}
        """#
        try Data(settings.utf8).write(to: root.appendingPathComponent("settings.json"))

        // Desktop app still has "grove" in Local Storage and has NOT applied the newer generation yet.
        let wal1 = buildTestWAL(baseSeq: 1, ops: [
            .put(lsKey("t3code://app", "t3code:theme"), lsVal("grove")),
        ])
        try wal1.write(to: ldbDir.appendingPathComponent("000001.log"))

        let paths = T3ThemeReader.Paths(
            levelDBDirectories: [ldbDir],
            settingsURL: root.appendingPathComponent("settings.json"),
            environmentThemesDir: root.appendingPathComponent("themes"),
            environmentIDURL: root.appendingPathComponent("environment-id")
        )
        let beforeApplied = T3ThemeReader.read(paths: paths)
        XCTAssertEqual(beforeApplied.resolve(systemDark: false)?.definition.id, "iris")
        XCTAssertEqual(beforeApplied.resolve(systemDark: false)?.appearance, .dark)

        // Once the desktop app records applying that generation and the user later picks "ember", Local Storage wins.
        let wal2 = buildTestWAL(baseSeq: 10, ops: [
            .put(lsKey("t3code://app", "t3code:default-theme-applied:v2:env-123"), lsVal("iris@2026-12-14T10:00:00Z")),
            .put(lsKey("t3code://app", "t3code:theme"), lsVal("ember")),
        ])
        try wal2.write(to: ldbDir.appendingPathComponent("000002.log"))

        let afterApplied = T3ThemeReader.read(paths: paths)
        XCTAssertEqual(afterApplied.resolve(systemDark: true)?.definition.id, "ember")
    }

    @MainActor
    func testThemeStoreSwitchesBetweenSyncClassicAndPresets() {
        let suite = "clawban.test.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ThemeStore(defaults: defaults, paths: .init(
            levelDBDirectories: [],
            settingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"),
            environmentThemesDir: URL(fileURLWithPath: "/nonexistent/themes"),
            environmentIDURL: URL(fileURLWithPath: "/nonexistent/env-id")
        ), readInitial: false)

        // Default selection is sync; with no T3 detected, falls back to Clawban Classic.
        XCTAssertEqual(store.selection, ThemeStore.syncSelection)
        XCTAssertEqual(store.palette, .classic)

        // When a T3 Iris snapshot arrives, palette updates live and increments revision.
        let rev0 = store.revision
        store.applySnapshot(T3ThemeSnapshot(detected: true, rawThemeID: "iris", appearanceMode: .dark,
                                            halves: .init(), customThemes: []), systemDark: true)
        XCTAssertEqual(store.palette.id, "iris")
        XCTAssertEqual(store.palette.appearance, .dark)
        XCTAssertEqual(store.palette.accentColor.cssString, "#9D7DF2")
        XCTAssertGreaterThan(store.revision, rev0)
        XCTAssertEqual(store.syncStatusText, "Following T3 Code: Iris (Dark)")

        // Manual override ignores T3 snapshot; appearanceMode switches light/dark.
        store.selection = "iris"
        store.appearanceMode = .light
        XCTAssertEqual(store.palette.id, "iris")
        XCTAssertEqual(store.palette.appearance, .light)
        XCTAssertEqual(store.colorScheme, .light)

        // Clawban Classic restores original dark palette.
        store.selection = T3BuiltInThemes.classicID
        XCTAssertEqual(store.palette, .classic)
        XCTAssertFalse(store.selectionSupportsAppearancePicker)
    }

    func testCanvasHTMLUsesActivePaletteCSS() {
        let irisDark = T3BuiltInThemes.iris.palette(for: .dark)
        let cssDark = CanvasHTML.css(for: irisDark)
        XCTAssertTrue(cssDark.contains("color-scheme:dark"))
        XCTAssertTrue(cssDark.contains("--accent:#9D7DF2"))

        let irisLight = T3BuiltInThemes.iris.palette(for: .light)
        let cssLight = CanvasHTML.css(for: irisLight)
        XCTAssertTrue(cssLight.contains("color-scheme:light"))
        XCTAssertTrue(cssLight.contains("--accent:#7253B9"))
    }

    // MARK: LevelDB Test Fixtures

    private enum WALOp { case put(Data, Data), delete(Data) }

    private func lsKey(_ origin: String, _ key: String) -> Data {
        var d = Data("_\(origin)".utf8)
        d.append(contentsOf: [0x00, 0x01])
        d.append(contentsOf: key.utf8)
        return d
    }

    private func lsVal(_ value: String) -> Data {
        var d = Data([0x01])
        d.append(contentsOf: value.utf8)
        return d
    }

    private func appendVarint(_ value: UInt64, to out: inout [UInt8]) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
    }

    private func appendUInt32LE(_ value: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }

    private func appendUInt64LE(_ value: UInt64, to out: inout [UInt8]) {
        appendUInt32LE(UInt32(value & 0xFFFFFFFF), to: &out)
        appendUInt32LE(UInt32(value >> 32), to: &out)
    }

    private func buildTestWAL(baseSeq: UInt64, ops: [WALOp]) -> Data {
        var batch: [UInt8] = []
        appendUInt64LE(baseSeq, to: &batch)
        appendUInt32LE(UInt32(ops.count), to: &batch)
        for op in ops {
            switch op {
            case .put(let k, let v):
                batch.append(1)
                appendVarint(UInt64(k.count), to: &batch)
                batch.append(contentsOf: k)
                appendVarint(UInt64(v.count), to: &batch)
                batch.append(contentsOf: v)
            case .delete(let k):
                batch.append(0)
                appendVarint(UInt64(k.count), to: &batch)
                batch.append(contentsOf: k)
            }
        }
        var record: [UInt8] = [0, 0, 0, 0] // CRC placeholder (not checked by reader)
        record.append(UInt8(batch.count & 0xFF))
        record.append(UInt8((batch.count >> 8) & 0xFF))
        record.append(1) // Full record
        record.append(contentsOf: batch)
        return Data(record)
    }

    private func buildTestSSTable(_ entries: [(Data, UInt64, Data)]) -> Data {
        func makeBlock(_ pairs: [([UInt8], [UInt8])]) -> [UInt8] {
            var block: [UInt8] = []
            for (k, v) in pairs {
                appendVarint(0, to: &block)
                appendVarint(UInt64(k.count), to: &block)
                appendVarint(UInt64(v.count), to: &block)
                block.append(contentsOf: k)
                block.append(contentsOf: v)
            }
            appendUInt32LE(0, to: &block) // restart offset 0
            appendUInt32LE(1, to: &block) // 1 restart
            return block
        }

        let dataPairs: [([UInt8], [UInt8])] = entries.map { userKey, seq, val in
            var ikey = [UInt8](userKey)
            appendUInt64LE((seq << 8) | 1, to: &ikey)
            return (ikey, [UInt8](val))
        }
        let dataBlock = makeBlock(dataPairs)

        var file: [UInt8] = []
        let dataOffset = 0
        let dataSize = dataBlock.count
        file.append(contentsOf: dataBlock)
        file.append(0) // uncompressed
        file.append(contentsOf: [0, 0, 0, 0]) // CRC

        var handle: [UInt8] = []
        appendVarint(UInt64(dataOffset), to: &handle)
        appendVarint(UInt64(dataSize), to: &handle)
        let indexBlock = makeBlock([(dataPairs.last!.0, handle)])

        let indexOffset = file.count
        let indexSize = indexBlock.count
        file.append(contentsOf: indexBlock)
        file.append(0) // uncompressed
        file.append(contentsOf: [0, 0, 0, 0]) // CRC

        var footer: [UInt8] = []
        appendVarint(0, to: &footer); appendVarint(0, to: &footer) // metaindex handle
        appendVarint(UInt64(indexOffset), to: &footer); appendVarint(UInt64(indexSize), to: &footer)
        while footer.count < 40 { footer.append(0) }
        footer.append(contentsOf: [0x57, 0xFB, 0x80, 0x8B, 0x24, 0x75, 0x47, 0xDB])
        file.append(contentsOf: footer)
        return Data(file)
    }
}
