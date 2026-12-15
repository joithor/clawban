import Foundation

/// Clove (https://clove.fast) makes git worktrees as copy-on-write clones of a warmed checkout of the base branch:
/// dependencies installed, build caches warm, `.env` files in place. Clawban never makes worktrees itself (T3 does,
/// see `T3Client.startThread`), so Clove is switched on per repo: a `worktreeLayout` in the repo's t3.json makes T3
/// create each worktree thread's folder with `clove new`. T3 runs those commands only once someone has approved
/// their exact text in T3 (the project's settings, Worktree layout). The commands are the ones Clove's docs give.
enum Clove {
    static let createCommand =
        #"clove new "$T3_WORKTREE_BRANCH" --base "$T3_WORKTREE_BASE" --path "$T3_WORKTREE_PROJECT_PATH" --json"#
    /// `--force`: T3 doesn't warn about uncommitted work, and Clove keeps a removed clone's changes in its trash.
    /// The branch is kept when the thread has none.
    static let removeCommand =
        #"clove rm --force $([ -z "$T3_WORKTREE_BRANCH" ] && echo --keep-branch) "$T3_WORKTREE_PROJECT_PATH""#
    static let projectFileName = "t3.json"
    static let schemaURL = "https://t3.codes/schema/t3.json"
    static let installCommand = "brew install pierre-borckmans/tap/clove"
    static let docsURL = URL(string: "https://clove.fast/docs/")!
    static let layoutKey = "worktreeLayout"

    /// How a repo's t3.json lays out worktree threads.
    enum Layout: Equatable {
        /// No t3.json, or no `worktreeLayout`: T3's own `git worktree add`.
        case none
        /// A `worktreeLayout` whose create command runs `clove`.
        case clove
        /// The repo's own `worktreeLayout`, which Clawban leaves alone.
        case other
        /// t3.json that can't be read or isn't a JSON object.
        case invalid
    }

    struct EditError: LocalizedError, Equatable {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // MARK: Reading

    static func layout(of text: String?) -> Layout {
        guard let text else { return .none }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return .invalid
        }
        guard let layout = object[layoutKey] else { return .none }
        let create = ((layout as? [String: Any])?["create"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return create == "clove" || create.hasPrefix("clove ") ? .clove : .other
    }

    static func projectFile(root: String) -> URL {
        URL(fileURLWithPath: root).appendingPathComponent(projectFileName)
    }

    /// The repo's t3.json, or nil when it has none. Throws when there is one that can't be read, so it's never
    /// mistaken for a missing file and overwritten.
    static func read(root: String) throws -> String? {
        let url = projectFile(root: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func layout(root: String) -> Layout {
        do { return layout(of: try read(root: root)) } catch { return .invalid }
    }

    // MARK: Editing

    /// `text` with Clove's `worktreeLayout` added. Other members keep their order and formatting. A missing file
    /// becomes a new one. Throws when the repo has its own layout or the file isn't a JSON object.
    static func enabling(_ text: String?) throws -> String {
        let block = { (indent: String) in
            """
            "\(layoutKey)": {
            \(indent)\(indent)"create": \(quoted(createCommand)),
            \(indent)\(indent)"remove": \(quoted(removeCommand))
            \(indent)}
            """
        }
        guard let text else {
            return "{\n  \"$schema\": \(quoted(schemaURL)),\n  \(block("  "))\n}\n"
        }
        switch layout(of: text) {
        case .clove: return text
        case .other: throw EditError("This repo's t3.json already lays out worktrees with its own command.")
        case .invalid: throw EditError("This repo's t3.json isn't a valid JSON object, so Clawban can't change it.")
        case .none: break
        }
        guard let object = TopLevel(text) else {
            throw EditError("This repo's t3.json isn't a valid JSON object, so Clawban can't change it.")
        }
        let bytes = Array(text.utf8)
        var out: [UInt8]
        if let last = object.members.last {
            let indent = object.indent
            out = Array(bytes[..<last.end]) + Array(",\n\(indent)\(block(indent))".utf8) + Array(bytes[last.end...])
        } else {
            out = Array(bytes[...object.open]) + Array("\n  \(block("  "))\n".utf8) + Array(bytes[object.close...])
        }
        let result = String(decoding: out, as: UTF8.self)
        guard layout(of: result) == .clove else { throw EditError("Couldn't add Clove to this repo's t3.json.") }
        return result
    }

    /// `text` without Clove's `worktreeLayout`; nil when nothing else (beyond `$schema`) is left, so the file can
    /// go. Leaves a layout that isn't Clove's alone.
    static func disabling(_ text: String) throws -> String? {
        guard layout(of: text) == .clove, let object = TopLevel(text),
              let i = object.members.firstIndex(where: { $0.key == layoutKey }) else { return text }
        let rest = object.members.enumerated().filter { $0.offset != i }.map(\.element)
        if rest.allSatisfy({ $0.key == "$schema" }) { return nil }
        let bytes = Array(text.utf8)
        let m = object.members[i]
        // Take the comma before the member, or else the one after it.
        let range = i > 0 ? object.members[i - 1].end..<m.end : m.start..<object.members[i + 1].start
        let result = String(decoding: Array(bytes[..<range.lowerBound]) + Array(bytes[range.upperBound...]), as: UTF8.self)
        guard layout(of: result) == Layout.none else { throw EditError("Couldn't remove Clove from this repo's t3.json.") }
        return result
    }

    /// Turns Clove on or off for the repo at `root` by editing (or creating, or deleting) its t3.json.
    static func setEnabled(_ on: Bool, root: String) throws {
        let url = projectFile(root: root)
        let text = try read(root: root)
        if on {
            let new = try enabling(text)
            if new != text { try new.write(to: url, atomically: true, encoding: .utf8) }
        } else if let text {
            switch try disabling(text) {
            case nil: try FileManager.default.removeItem(at: url)
            case let new? where new != text: try new.write(to: url, atomically: true, encoding: .utf8)
            default: break
            }
        }
    }

    private static func quoted(_ s: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: (try? encoder.encode(s)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    // MARK: The CLI

    /// Where `clove` is installed, else nil. A GUI app doesn't get the login shell's PATH, so the usual install
    /// folders (Homebrew, cargo, npm, ~/.local/bin) are checked as well as PATH.
    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: String = NSHomeDirectory(),
                           isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        let fromPath = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let usual = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.cargo/bin", "\(home)/.local/bin",
                     "\(home)/.npm-global/bin", "\(home)/.volta/bin", "\(home)/.bun/bin"]
        var seen = Set<String>()
        for dir in fromPath + usual where !dir.isEmpty && seen.insert(dir).inserted {
            let path = (dir as NSString).appendingPathComponent("clove")
            if isExecutable(path) { return path }
        }
        return nil
    }
}

/// The members of a JSON text's top-level object, as UTF-8 byte offsets, so one member can be added or removed
/// without reformatting the rest.
private struct TopLevel {
    struct Member { var key: String; var start: Int; var end: Int }
    var open = 0
    var close = 0
    var members: [Member] = []
    /// The first member's indentation, else two spaces.
    var indent = "  "

    init?(_ text: String) {
        let b = Array(text.utf8)
        var i = 0
        func skipSpace() { while i < b.count, [0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 } }
        /// At a `"`: moves past the closing quote.
        func skipString() -> Bool {
            i += 1
            while i < b.count {
                if b[i] == 0x5C { i += 2; continue }
                if b[i] == 0x22 { i += 1; return true }
                i += 1
            }
            return false
        }
        func skipValue() -> Bool {
            guard i < b.count else { return false }
            if b[i] == 0x22 { return skipString() }
            if b[i] == 0x7B || b[i] == 0x5B {
                var depth = 0
                while i < b.count {
                    switch b[i] {
                    case 0x22: if !skipString() { return false }; continue
                    case 0x7B, 0x5B: depth += 1
                    case 0x7D, 0x5D:
                        depth -= 1
                        if depth == 0 { i += 1; return true }
                    default: break
                    }
                    i += 1
                }
                return false
            }
            let start = i
            while i < b.count, ![0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 }
            return i > start
        }

        skipSpace()
        guard i < b.count, b[i] == 0x7B else { return nil }
        open = i
        i += 1
        skipSpace()
        if i < b.count, b[i] == 0x7D {
            close = i
        } else {
            while true {
                skipSpace()
                guard i < b.count, b[i] == 0x22 else { return nil }
                let start = i
                guard skipString() else { return nil }
                let keyBytes = Array(b[start..<i])
                guard let key = try? JSONDecoder().decode(String.self, from: Data(keyBytes)) else { return nil }
                skipSpace()
                guard i < b.count, b[i] == 0x3A else { return nil }
                i += 1
                skipSpace()
                guard skipValue() else { return nil }
                members.append(Member(key: key, start: start, end: i))
                skipSpace()
                guard i < b.count else { return nil }
                if b[i] == 0x2C { i += 1; continue }
                guard b[i] == 0x7D else { return nil }
                close = i
                break
            }
        }
        if let first = members.first {
            var j = first.start
            while j > open, b[j - 1] == 0x20 || b[j - 1] == 0x09 { j -= 1 }
            if j > open, b[j - 1] == 0x0A, j < first.start {
                indent = String(decoding: b[j..<first.start], as: UTF8.self)
            }
        }
    }
}
