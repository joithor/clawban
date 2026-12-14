import AppKit
import Foundation
import SQLite3

/// Where "Open in Linear" goes. With Donzo as the target, a ticket Donzo already tracks opens as that task in the
/// Donzo app (`donzo://task/<id>`); anything Donzo doesn't have, or no Donzo, opens on linear.app as before.
enum LinearOpener {
    enum Target: String, CaseIterable {
        case donzo, browser
    }

    static let targetKey = "linearOpenTarget"
    static let donzoScheme = "donzo"
    /// Donzo ids look like `tsk:…`; its own links leave the colon bare.
    private static let idAllowed: CharacterSet = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: ":")).subtracting(CharacterSet(charactersIn: "/"))

    /// Donzo's local database (the main app, which owns the `donzo://` scheme). Read-only; never written.
    static var donzoDBPath: String = NSHomeDirectory() + "/Library/Application Support/app.donzo.sidpremkumar/donzo.db"

    /// `KEY-123` from a `linear.app/<workspace>/issue/KEY-123/…` URL.
    static func identifier(fromURL url: String) -> String? {
        guard let u = URL(string: url), let host = u.host?.lowercased(),
              host == "linear.app" || host == "www.linear.app" else { return nil }
        let c = u.pathComponents.filter { $0 != "/" }
        guard c.count >= 3, c[1] == "issue" else { return nil }
        let id = c[2]
        guard id.range(of: #"^[A-Za-z][A-Za-z0-9]*-[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    /// Donzo's task id for a Linear identifier, from its link table; nil when Donzo isn't there or doesn't track it.
    static func donzoTaskID(forIdentifier identifier: String, dbPath: String = donzoDBPath) -> String? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var stmt: OpaquePointer?
        let sql = "SELECT task_id FROM linear_issue_links WHERE identifier = ?1 COLLATE NOCASE AND deleted_at IS NULL LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        let id = String(cString: c)
        return id.isEmpty ? nil : id
    }

    /// The URL to open for an issue. `taskID` looks the issue up in Donzo; `hasHandler` reports whether the
    /// `donzo://` scheme has an app.
    static func destination(identifier: String?, url: String, target: Target,
                            taskID: (String) -> String?, hasHandler: (URL) -> Bool) -> URL? {
        let original = URL(string: url)
        guard target == .donzo, let identifier,
              let id = taskID(identifier),
              let encoded = id.addingPercentEncoding(withAllowedCharacters: Self.idAllowed),
              let mapped = URL(string: "\(donzoScheme)://task/\(encoded)"),
              hasHandler(mapped) else { return original }
        return mapped
    }

    static var handlerExists: (URL) -> Bool = { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }

    static var donzoInstalled: Bool {
        guard let u = URL(string: "\(donzoScheme)://task/x") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: u) != nil
    }

    /// Donzo unless the user chose the browser; a Mac without Donzo falls back to the browser per link.
    static var currentTarget: Target {
        Target(rawValue: UserDefaults.standard.string(forKey: targetKey) ?? "") ?? .donzo
    }

    /// Opens an issue per the user's setting. `identifier` defaults to the one in `url`.
    static func open(url: String, identifier: String? = nil) {
        let key = identifier ?? Self.identifier(fromURL: url)
        let dest = destination(identifier: key, url: url, target: currentTarget,
                               taskID: { donzoTaskID(forIdentifier: $0) }, hasHandler: handlerExists)
        if let dest { NSWorkspace.shared.open(dest) }
    }

    /// Always the Linear page.
    static func openInLinear(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
}
