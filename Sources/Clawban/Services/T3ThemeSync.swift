import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: Read-only Chromium LevelDB reader (Snappy + SSTable .ldb + WAL .log)

/// Pure-Swift, read-only reader for Chromium's `Local Storage/leveldb` directory (used by T3 Code's Electron app).
/// Reads both `.ldb` SSTables (Snappy or uncompressed blocks) and `.log` write-ahead logs, resolving keys by highest
/// sequence number and honoring deletion tombstones. Never locks or modifies files.
enum ChromiumLevelDB {
    /// Decodes a Chromium Local Storage directory into `[key: value]` for the preferred origin (falling back to any
    /// origin that holds `t3code:theme` when the desktop origin isn't present, e.g. local web dev).
    static func readLocalStorage(in directory: URL, preferredOrigin: String = "t3code://app") -> [String: String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [:] }
        var entries: [Data: (seq: UInt64, value: Data?)] = [:]

        func merge(key: Data, seq: UInt64, value: Data?) {
            guard key.first == 0x5F else { return } // '_' prefix for Local Storage origin entries
            if let existing = entries[key], existing.seq > seq { return }
            entries[key] = (seq, value)
        }

        for name in names.sorted() {
            let url = directory.appendingPathComponent(name)
            if name.hasSuffix(".ldb") || name.hasSuffix(".sst") {
                if let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                    parseSSTable(data, emit: merge)
                }
            } else if name.hasSuffix(".log") {
                if let data = try? Data(contentsOf: url) {
                    parseWAL(data, emit: merge)
                }
            }
        }

        // Partition decoded keys by origin.
        var byOrigin: [String: [String: String]] = [:]
        for (rawKey, record) in entries {
            guard let rawVal = record.value,
                  let (origin, key) = decodeLocalStorageKey(rawKey),
                  let value = decodeLocalStorageValue(rawVal) else { continue }
            byOrigin[origin, default: [:]][key] = value
        }

        if let preferred = byOrigin[preferredOrigin] { return preferred }
        if let match = byOrigin.first(where: { $0.value["t3code:theme"] != nil }) { return match.value }
        return byOrigin.values.first ?? [:]
    }

    // MARK: Chromium key/value encoding

    /// Chromium Local Storage keys are `_<origin>\x00\x01<utf8-key>` or `_<origin>\x00\x00<utf16le-key>`.
    static func decodeLocalStorageKey(_ raw: Data) -> (origin: String, key: String)? {
        guard raw.count >= 4, raw[raw.startIndex] == 0x5F else { return nil } // '_'
        let body = raw.dropFirst()
        guard let sep = body.firstIndex(of: 0x00), sep < raw.endIndex - 1 else { return nil }
        guard let origin = String(data: raw[raw.index(after: raw.startIndex)..<sep], encoding: .utf8), !origin.isEmpty else {
            return nil
        }
        let encIndex = raw.index(after: sep)
        let enc = raw[encIndex]
        let keyBytes = raw[raw.index(after: encIndex)...]
        let key: String?
        switch enc {
        case 0x01: key = String(data: keyBytes, encoding: .utf8) ?? String(data: keyBytes, encoding: .isoLatin1)
        case 0x00: key = String(data: keyBytes, encoding: .utf16LittleEndian)
        default: key = nil
        }
        guard let key, !key.isEmpty else { return nil }
        return (origin, key)
    }

    /// Chromium Local Storage values start with `\x01` (UTF-8 / Latin-1) or `\x00` (UTF-16LE).
    static func decodeLocalStorageValue(_ raw: Data) -> String? {
        guard let first = raw.first else { return "" }
        let payload = raw.dropFirst()
        switch first {
        case 0x01: return String(data: payload, encoding: .utf8) ?? String(data: payload, encoding: .isoLatin1)
        case 0x00: return String(data: payload, encoding: .utf16LittleEndian)
        default: return String(data: raw, encoding: .utf8)
        }
    }

    // MARK: LevelDB SSTable (.ldb)

    private static let tableMagic: [UInt8] = [0x57, 0xFB, 0x80, 0x8B, 0x24, 0x75, 0x47, 0xDB]

    static func parseSSTable(_ data: Data, emit: (_ userKey: Data, _ seq: UInt64, _ value: Data?) -> Void) {
        let bytes = [UInt8](data)
        guard bytes.count >= 48 else { return }
        let footerStart = bytes.count - 48
        guard Array(bytes[(bytes.count - 8)...]) == tableMagic else { return }

        var pos = footerStart
        // Skip metaindex handle, read index handle.
        guard readVarint(bytes, &pos) != nil, readVarint(bytes, &pos) != nil,
              let indexOffset = readVarint(bytes, &pos),
              let indexSize = readVarint(bytes, &pos) else { return }

        guard let indexBlock = readTableBlock(bytes, offset: Int(indexOffset), size: Int(indexSize)) else { return }
        var blockHandles: [(Int, Int)] = []
        iterateBlock(indexBlock) { _, value in
            var p = 0
            if let off = readVarint(value, &p), let sz = readVarint(value, &p) {
                blockHandles.append((Int(off), Int(sz)))
            }
        }

        for (off, sz) in blockHandles {
            guard let block = readTableBlock(bytes, offset: off, size: sz) else { continue }
            iterateBlock(block) { internalKey, value in
                guard internalKey.count >= 8 else { return }
                let userKeyEnd = internalKey.count - 8
                let tag = readUInt64LE(internalKey, at: userKeyEnd)
                let seq = tag >> 8
                let valueType = tag & 0xFF
                let userKey = Data(internalKey[0..<userKeyEnd])
                if valueType == 1 {
                    emit(userKey, seq, Data(value))
                } else if valueType == 0 {
                    emit(userKey, seq, nil)
                }
            }
        }
    }

    private static func readTableBlock(_ file: [UInt8], offset: Int, size: Int) -> [UInt8]? {
        guard offset >= 0, size >= 0, offset + size + 1 <= file.count else { return nil }
        let raw = Array(file[offset..<(offset + size)])
        let compressionType = file[offset + size]
        switch compressionType {
        case 0: return raw
        case 1: return snappyDecompress(raw)
        default: return nil
        }
    }

    private static func iterateBlock(_ block: [UInt8], body: (_ key: [UInt8], _ value: [UInt8]) -> Void) {
        guard block.count >= 4 else { return }
        let numRestarts = Int(readUInt32LE(block, at: block.count - 4))
        let footerBytes = (numRestarts + 1) * 4
        guard footerBytes <= block.count else { return }
        let limit = block.count - footerBytes

        var pos = 0
        var prevKey: [UInt8] = []
        while pos < limit {
            guard let shared = readVarint(block, &pos),
                  let nonShared = readVarint(block, &pos),
                  let valLen = readVarint(block, &pos) else { break }
            let sh = Int(shared), nsh = Int(nonShared), vl = Int(valLen)
            guard sh <= prevKey.count, pos + nsh + vl <= limit else { break }
            var key = Array(prevKey.prefix(sh))
            key.append(contentsOf: block[pos..<(pos + nsh)])
            pos += nsh
            let val = Array(block[pos..<(pos + vl)])
            pos += vl
            prevKey = key
            body(key, val)
        }
    }

    // MARK: LevelDB WAL (.log)

    static func parseWAL(_ data: Data, emit: (_ userKey: Data, _ seq: UInt64, _ value: Data?) -> Void) {
        let bytes = [UInt8](data)
        let blockSize = 32768
        var blockStart = 0
        var fragment: [UInt8] = []
        var inFragment = false

        while blockStart < bytes.count {
            let blockEnd = min(blockStart + blockSize, bytes.count)
            var pos = blockStart
            while pos + 7 <= blockEnd {
                let length = Int(bytes[pos + 4]) | (Int(bytes[pos + 5]) << 8)
                let type = bytes[pos + 6]
                pos += 7
                guard pos + length <= blockEnd else { break }
                let payload = bytes[pos..<(pos + length)]
                pos += length

                switch type {
                case 1: // Full
                    fragment.removeAll(keepingCapacity: true)
                    inFragment = false
                    parseWriteBatch(Array(payload), emit: emit)
                case 2: // First
                    fragment = Array(payload)
                    inFragment = true
                case 3: // Middle
                    if inFragment { fragment.append(contentsOf: payload) }
                case 4: // Last
                    if inFragment {
                        fragment.append(contentsOf: payload)
                        parseWriteBatch(fragment, emit: emit)
                        fragment.removeAll(keepingCapacity: true)
                        inFragment = false
                    }
                default:
                    // Zero-padding at the end of a 32 KiB block.
                    pos = blockEnd
                }
            }
            blockStart += blockSize
        }
    }

    private static func parseWriteBatch(_ batch: [UInt8], emit: (_ userKey: Data, _ seq: UInt64, _ value: Data?) -> Void) {
        guard batch.count >= 12 else { return }
        let baseSeq = readUInt64LE(batch, at: 0)
        let count = Int(readUInt32LE(batch, at: 8))
        var pos = 12
        for index in 0..<count {
            guard pos < batch.count else { break }
            let kind = batch[pos]; pos += 1
            guard let keyLen = readVarint(batch, &pos), pos + Int(keyLen) <= batch.count else { break }
            let key = Data(batch[pos..<(pos + Int(keyLen))])
            pos += Int(keyLen)
            let seq = baseSeq &+ UInt64(index)
            if kind == 1 {
                guard let valLen = readVarint(batch, &pos), pos + Int(valLen) <= batch.count else { break }
                let val = Data(batch[pos..<(pos + Int(valLen))])
                pos += Int(valLen)
                emit(key, seq, val)
            } else if kind == 0 {
                emit(key, seq, nil)
            } else {
                break
            }
        }
    }

    // MARK: Snappy Decompression

    static func snappyDecompress(_ input: [UInt8]) -> [UInt8]? {
        var pos = 0
        guard let uncompressedLen = readVarint(input, &pos), uncompressedLen <= 16 * 1024 * 1024 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(Int(uncompressedLen))

        while pos < input.count {
            let tag = input[pos]; pos += 1
            let tagType = tag & 0x03
            if tagType == 0 {
                var length = Int(tag >> 2) + 1
                if length > 60 {
                    let extra = length - 60
                    guard pos + extra <= input.count else { return nil }
                    var len = 0
                    for i in 0..<extra { len |= Int(input[pos + i]) << (8 * i) }
                    pos += extra
                    length = len + 1
                }
                guard pos + length <= input.count else { return nil }
                out.append(contentsOf: input[pos..<(pos + length)])
                pos += length
            } else {
                let length: Int
                let offset: Int
                switch tagType {
                case 1:
                    guard pos < input.count else { return nil }
                    length = Int((tag >> 2) & 0x07) + 4
                    offset = (Int(tag & 0xE0) << 3) | Int(input[pos])
                    pos += 1
                case 2:
                    guard pos + 2 <= input.count else { return nil }
                    length = Int(tag >> 2) + 1
                    offset = Int(input[pos]) | (Int(input[pos + 1]) << 8)
                    pos += 2
                default:
                    guard pos + 4 <= input.count else { return nil }
                    length = Int(tag >> 2) + 1
                    offset = Int(readUInt32LE(input, at: pos))
                    pos += 4
                }
                guard offset > 0, offset <= out.count else { return nil }
                for _ in 0..<length {
                    out.append(out[out.count - offset])
                }
            }
        }
        return out.count == Int(uncompressedLen) ? out : nil
    }

    private static func readVarint(_ buf: [UInt8], _ pos: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while pos < buf.count && shift < 64 {
            let b = buf[pos]; pos += 1
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return value }
            shift += 7
        }
        return nil
    }

    private static func readUInt32LE(_ buf: [UInt8], at i: Int) -> UInt32 {
        UInt32(buf[i]) | (UInt32(buf[i + 1]) << 8) | (UInt32(buf[i + 2]) << 16) | (UInt32(buf[i + 3]) << 24)
    }

    private static func readUInt64LE(_ buf: [UInt8], at i: Int) -> UInt64 {
        UInt64(readUInt32LE(buf, at: i)) | (UInt64(readUInt32LE(buf, at: i + 4)) << 32)
    }
}

// MARK: T3 Theme Snapshot & Resolution

struct T3ThemeHalves: Equatable, Sendable {
    var light: String?
    var dark: String?

    func themeID(for appearance: ThemeAppearance) -> String? {
        appearance == .dark ? dark : light
    }
}

/// Snapshot of T3 Code's theme preferences and custom themes read from disk.
struct T3ThemeSnapshot: Equatable, Sendable {
    var detected: Bool
    var rawThemeID: String?
    var appearanceMode: AppearanceMode
    var halves: T3ThemeHalves
    var customThemes: [T3ThemeDefinition]

    static let none = T3ThemeSnapshot(detected: false, rawThemeID: nil, appearanceMode: .system,
                                      halves: T3ThemeHalves(), customThemes: [])

    func themeDefinition(for id: String) -> T3ThemeDefinition? {
        let norm = T3BuiltInThemes.normalizeID(id)
        if let custom = customThemes.first(where: { $0.id == id || $0.id == norm }) { return custom }
        return T3BuiltInThemes.find(norm)
    }

    /// Resolves T3's active theme + appearance into a concrete Clawban `ThemePalette`.
    func resolve(systemDark: Bool) -> (definition: T3ThemeDefinition, appearance: ThemeAppearance, palette: ThemePalette)? {
        guard detected else { return nil }
        let preferred = appearanceMode.resolve(systemDark: systemDark)

        // Split light/dark halves take precedence when set for the resolved appearance.
        if let halfID = halves.themeID(for: preferred), let halfDef = themeDefinition(for: halfID), halfDef.supports(preferred) {
            return (halfDef, preferred, halfDef.palette(for: preferred))
        }

        let normID = T3BuiltInThemes.normalizeID(rawThemeID)
        let def = themeDefinition(for: normID) ?? T3BuiltInThemes.t3Default
        let resolvedAppearance = def.resolvedAppearance(preferred: preferred)
        return (def, resolvedAppearance, def.palette(for: resolvedAppearance))
    }
}

/// Reads T3 Code's active theme and custom themes from:
/// 1. T3 Code Desktop Chromium Local Storage (`~/Library/Application Support/t3code-v2/Local Storage/leveldb`)
/// 2. T3 server settings (`~/.t3/userdata/settings.json`: `defaultTheme`, `defaultAppearance`)
/// 3. T3 environment themes (`~/.t3/userdata/themes/*.json`)
enum T3ThemeReader {
    struct Paths: Sendable {
        var levelDBDirectories: [URL]
        var settingsURL: URL
        var environmentThemesDir: URL
        var environmentIDURL: URL

        static var standard: Paths {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let appSupport = home.appendingPathComponent("Library/Application Support")
            let userdata = home.appendingPathComponent(".t3/userdata")
            return Paths(
                levelDBDirectories: [
                    appSupport.appendingPathComponent("t3code-v2/Local Storage/leveldb"),
                    appSupport.appendingPathComponent("t3code/Local Storage/leveldb"),
                ],
                settingsURL: userdata.appendingPathComponent("settings.json"),
                environmentThemesDir: userdata.appendingPathComponent("themes"),
                environmentIDURL: userdata.appendingPathComponent("environment-id")
            )
        }
    }

    static func read(paths: Paths = .standard) -> T3ThemeSnapshot {
        // 1. Read Local Storage from the first existing T3 LevelDB directory.
        var ls: [String: String] = [:]
        var foundLevelDB = false
        for dir in paths.levelDBDirectories {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                let values = ChromiumLevelDB.readLocalStorage(in: dir)
                if !values.isEmpty {
                    ls = values
                    foundLevelDB = true
                    break
                }
            }
        }

        // 2. Load custom themes from ~/.t3/userdata/themes/*.json and localStorage["t3code:themes:v1"].
        var customByID: [String: T3ThemeDefinition] = [:]
        for def in readEnvironmentThemes(in: paths.environmentThemesDir) {
            customByID[def.id] = def
        }
        if let rawCustom = ls["t3code:themes:v1"] {
            for def in parseLocalStorageCustomThemes(rawCustom) {
                customByID[def.id] = def
            }
        }
        let customThemes = customByID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        // 3. Read ~/.t3/userdata/settings.json for server/MCP defaultTheme & defaultAppearance.
        let settings = (try? Data(contentsOf: paths.settingsURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let settingsTheme = (settings["defaultTheme"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let settingsThemeSetAt = (settings["defaultThemeSetAt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let settingsApp = (settings["defaultAppearance"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let settingsAppSetAt = (settings["defaultAppearanceSetAt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let envID = (try? String(contentsOf: paths.environmentIDURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Determine if settings.json has a newer defaultTheme that the desktop app hasn't recorded applying yet.
        let expectedGeneration = settingsThemeSetAt.isEmpty ? settingsTheme : "\(settingsTheme)@\(settingsThemeSetAt)"
        let appliedKey = envID.map { "t3code:default-theme-applied:v2:\($0)" }
        let appliedGeneration = appliedKey.flatMap { ls[$0] }
        let useSettingsTheme = (!settingsTheme.isEmpty || !settingsThemeSetAt.isEmpty)
            && (ls["t3code:theme"] == nil || (appliedKey != nil && appliedGeneration != expectedGeneration))

        let rawTheme = useSettingsTheme ? settingsTheme : ls["t3code:theme"]
        let halves = useSettingsTheme ? T3ThemeHalves() : parseHalves(ls["t3code:theme-halves:v1"])

        let appearanceMode: AppearanceMode
        if useSettingsTheme, let explicit = AppearanceMode(rawValue: settingsApp),
           settingsAppSetAt >= settingsThemeSetAt {
            appearanceMode = explicit
        } else if let modeRaw = ls["t3code:theme-appearance-mode"], let mode = AppearanceMode(rawValue: modeRaw) {
            appearanceMode = mode
        } else if let follow = ls["t3code:theme-follow-system"] {
            if follow == "true" {
                appearanceMode = .system
            } else {
                appearanceMode = implicitAppearance(for: rawTheme) ?? .dark
            }
        } else if let explicit = AppearanceMode(rawValue: settingsApp) {
            appearanceMode = explicit
        } else {
            appearanceMode = implicitAppearance(for: rawTheme) ?? .system
        }

        let detected = foundLevelDB || !settingsTheme.isEmpty || !settingsApp.isEmpty || !customThemes.isEmpty
        return T3ThemeSnapshot(
            detected: detected,
            rawThemeID: rawTheme,
            appearanceMode: appearanceMode,
            halves: halves,
            customThemes: customThemes
        )
    }

    static func readEnvironmentThemes(in dir: URL) -> [T3ThemeDefinition] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [T3ThemeDefinition] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let id = String(name.dropLast(5))
            guard !id.isEmpty else { continue }
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let def = T3ThemeDefinition.parseCustom(id: id, json: obj) else { continue }
            out.append(def)
        }
        return out
    }

    static func parseLocalStorageCustomThemes(_ raw: String) -> [T3ThemeDefinition] {
        guard let data = raw.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.compactMap { obj in
            guard let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }
            return T3ThemeDefinition.parseCustom(id: id, json: obj)
        }
    }

    static func parseHalves(_ raw: String?) -> T3ThemeHalves {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return T3ThemeHalves() }
        return T3ThemeHalves(
            light: (obj["light"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            dark: (obj["dark"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    private static func implicitAppearance(for rawTheme: String?) -> AppearanceMode? {
        switch rawTheme {
        case "light": return .light
        case "dark": return .dark
        case "system": return .system
        default: return nil
        }
    }
}

// MARK: ThemeStore (Live observable state & file/system watchers)

@Observable
@MainActor
final class ThemeStore {
    static let shared = ThemeStore()

    static let selectionDefaultsKey = "clawbanThemeSelection"
    static let appearanceDefaultsKey = "clawbanAppearanceMode"
    static let syncSelection = "sync"

    /// `"sync"` (mirror T3 Code), `"clawban-classic"`, or any built-in / custom T3 theme id (`"iris"`, `"grove"`, …).
    var selection: String {
        didSet {
            guard selection != oldValue else { return }
            defaults.set(selection, forKey: Self.selectionDefaultsKey)
            recomputePalette()
        }
    }

    /// Appearance mode used when a manual theme is selected (ignored for Clawban Classic and when syncing with T3).
    var appearanceMode: AppearanceMode {
        didSet {
            guard appearanceMode != oldValue else { return }
            defaults.set(appearanceMode.rawValue, forKey: Self.appearanceDefaultsKey)
            recomputePalette()
        }
    }

    private(set) var palette: ThemePalette = .classic
    private(set) var t3Snapshot: T3ThemeSnapshot = .none
    /// Incremented whenever `palette` changes, so WebViews and AppKit views know to refresh.
    private(set) var revision: Int = 0
    private(set) var systemDark: Bool

    var colorScheme: ColorScheme { palette.colorScheme }
    var isSyncingWithT3: Bool { selection == Self.syncSelection }

    var customThemes: [T3ThemeDefinition] { t3Snapshot.customThemes }

    /// Short description for Settings, e.g. `"Following T3 Code: Iris (Dark)"`.
    var syncStatusText: String {
        if let resolved = t3Snapshot.resolve(systemDark: systemDark) {
            return "Following T3 Code: \(resolved.definition.name) (\(resolved.appearance.label))"
        }
        return "T3 Code theme not detected — using Clawban Classic"
    }

    /// Whether the currently selected manual theme supports choosing Light vs Dark.
    var selectionSupportsAppearancePicker: Bool {
        guard !isSyncingWithT3, selection != T3BuiltInThemes.classicID else { return false }
        guard let def = definition(for: selection) else { return false }
        return def.supports(.light) && def.supports(.dark)
    }

    private let defaults: UserDefaults
    private let paths: T3ThemeReader.Paths
    private var started = false
    private var fileWatchers: [DispatchSourceFileSystemObject] = []
    private var activeLogPath: String?
    private var activeLogWatcher: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(defaults: UserDefaults = .standard, paths: T3ThemeReader.Paths = .standard, readInitial: Bool = true) {
        self.defaults = defaults
        self.paths = paths
        self.systemDark = Self.readSystemDark()
        self.selection = defaults.string(forKey: Self.selectionDefaultsKey) ?? Self.syncSelection
        self.appearanceMode = defaults.string(forKey: Self.appearanceDefaultsKey)
            .flatMap(AppearanceMode.init(rawValue:)) ?? .system
        if readInitial {
            self.t3Snapshot = T3ThemeReader.read(paths: paths)
        }
        recomputePalette()
    }

    /// Starts live watchers for T3's Local Storage, `~/.t3/userdata`, macOS appearance, and app activation.
    func start() {
        guard !started else { return }
        started = true
        installDirectoryWatchers()
        reattachActiveLogWatcher()

        let dist = DistributedNotificationCenter.default()
        observers.append(dist.addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshSystemAppearance() }
        })
        let local = NotificationCenter.default
        observers.append(local.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshFromT3() }
        })
    }

    func refreshSystemAppearance() {
        let dark = Self.readSystemDark()
        if dark != systemDark {
            systemDark = dark
            recomputePalette()
        }
    }

    func refreshFromT3() {
        let paths = self.paths
        Task.detached(priority: .utility) {
            let snap = T3ThemeReader.read(paths: paths)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.reattachActiveLogWatcher()
                if snap != self.t3Snapshot {
                    self.t3Snapshot = snap
                    self.recomputePalette()
                }
            }
        }
    }

    /// Applies an explicit snapshot (used by tests to drive `ThemeStore` deterministically without disk I/O).
    func applySnapshot(_ snapshot: T3ThemeSnapshot, systemDark: Bool? = nil) {
        if let systemDark { self.systemDark = systemDark }
        t3Snapshot = snapshot
        recomputePalette()
    }

    func definition(for id: String) -> T3ThemeDefinition? {
        t3Snapshot.themeDefinition(for: id) ?? T3BuiltInThemes.find(id)
    }

    func previewPalette(for id: String) -> ThemePalette {
        if id == T3BuiltInThemes.classicID { return .classic }
        if id == Self.syncSelection {
            return t3Snapshot.resolve(systemDark: systemDark)?.palette ?? .classic
        }
        let def = definition(for: id) ?? T3BuiltInThemes.t3Default
        return def.palette(for: appearanceMode.resolve(systemDark: systemDark))
    }

    private func recomputePalette() {
        let next: ThemePalette
        if selection == Self.syncSelection {
            next = t3Snapshot.resolve(systemDark: systemDark)?.palette ?? .classic
        } else if selection == T3BuiltInThemes.classicID {
            next = .classic
        } else if let def = definition(for: selection) {
            next = def.palette(for: appearanceMode.resolve(systemDark: systemDark))
        } else {
            next = .classic
        }
        if next != palette {
            palette = next
            revision += 1
        }
    }

    private static func readSystemDark() -> Bool {
        let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        return style?.caseInsensitiveCompare("dark") == .orderedSame
    }

    // MARK: File Watchers

    private func installDirectoryWatchers() {
        var dirs = paths.levelDBDirectories
        dirs.append(paths.settingsURL.deletingLastPathComponent())
        dirs.append(paths.environmentThemesDir)

        for dir in dirs {
            if let source = makeWatcher(path: dir.path) {
                fileWatchers.append(source)
            }
        }
    }

    /// Watches the active LevelDB `.log` file directly so live writes inside T3 Code trigger an immediate sync
    /// even when the parent directory's mtime doesn't change.
    private func reattachActiveLogWatcher() {
        let logURL = paths.levelDBDirectories.compactMap { dir -> URL? in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
            guard let latest = names.filter({ $0.hasSuffix(".log") }).sorted().last else { return nil }
            return dir.appendingPathComponent(latest)
        }.first

        let nextPath = logURL?.path
        guard nextPath != activeLogPath else { return }
        activeLogWatcher?.cancel()
        activeLogWatcher = nil
        activeLogPath = nextPath
        if let nextPath {
            activeLogWatcher = makeWatcher(path: nextPath)
        }
    }

    private func makeWatcher(path: String) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleDebouncedRefresh() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.refreshFromT3()
        }
    }
}
