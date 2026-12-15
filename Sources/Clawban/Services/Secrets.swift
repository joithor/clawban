import Foundation
import Security
import os

/// The app's secrets (the Linear key, the Grafana token) in `~/Library/Application Support/Clawban/secrets.json`,
/// a file only this user can read (0600), like `t3-token` and `mcp.json` beside it.
///
/// Not the Keychain: a login-keychain item trusts the exact code signature that saved it, so after an update signed
/// differently (an ad-hoc build, a new certificate) macOS asks for the login password or refuses, and the key looks
/// lost. A file reads the same after every update. Keys saved by older versions are still in the Keychain: the first
/// read copies one into the file (macOS may ask once to allow it), and later reads never touch the Keychain.
///
/// Never touched in test runs: the test host is a real Clawban.app, so it would read and write the user's real key.
enum Secrets {
    private static let log = Logger(subsystem: "Clawban", category: "Secrets")

    /// Off in test runs (see the type's doc).
    static var isEnabled: Bool { !ClawbanApp.isTesting }

    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clawban/secrets.json")
    }

    private static var file: SecretFile { SecretFile(url: fileURL) }

    static func get(_ account: String) -> String? {
        guard isEnabled else { return nil }
        if let value = file.get(account) { return value }
        guard let saved = LegacyKeychain.read(account) else { return nil }
        if file.set(saved, for: account) {
            note("Moved \(account) from the Keychain to secrets.json")
        } else {
            note("Couldn't copy \(account) from the Keychain to secrets.json")
        }
        return saved
    }

    /// Saves `value`, replacing the file in one step so a failed write never loses the saved one. An empty value does
    /// nothing: removing a secret is `remove`, only ever on the user's say-so.
    @discardableResult
    static func set(_ value: String?, for account: String) -> Bool {
        guard isEnabled, let value, !value.isEmpty else { return false }
        let ok = file.set(value, for: account)
        if !ok { note("Couldn't save \(account) to secrets.json") }
        return ok
    }

    /// Deletes the secret ("Remove Key" in Settings), and any Keychain copy so it doesn't come back on the next read.
    static func remove(_ account: String) {
        guard isEnabled else { return }
        let ok = file.remove(account)
        LegacyKeychain.remove(account)
        note(ok ? "Removed \(account) (Remove Key)" : "Couldn't remove \(account) from secrets.json")
    }

    /// To the system log and ~/Library/Logs/Clawban/keychain.log, so a lost key can be traced. Never the value.
    static func note(_ line: String) {
        log.notice("\(line, privacy: .public)")
        LinearSync.log(line, file: "keychain.log")
    }
}

/// A JSON object of account → secret in one file, written with mode 0600 (a new folder is made 0700). Pure file work, so tests
/// can point it at a temporary folder.
struct SecretFile {
    let url: URL

    func all() -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    func get(_ account: String) -> String? {
        guard let value = all()[account], !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    func set(_ value: String, for account: String) -> Bool {
        var dict = all()
        dict[account] = value
        return write(dict)
    }

    @discardableResult
    func remove(_ account: String) -> Bool {
        var dict = all()
        guard dict.removeValue(forKey: account) != nil else { return true }
        return write(dict)
    }

    /// Writes a temporary file created 0600 and renames it over the old one, so the file is never half-written or
    /// briefly readable by others.
    private func write(_ dict: [String: String]) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
            let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                return false
            }
            guard rename(tmp.path, url.path) == 0 else {
                try? fm.removeItem(at: tmp)
                return false
            }
            return true
        } catch {
            return false
        }
    }
}

/// Where versions before secrets.json kept the secrets: the login keychain, under the current service and under
/// the app's old name, Clawverview. Only read (once per secret, to move it) and deleted.
private enum LegacyKeychain {
    static let services = ["com.sidpremkumar.clawban", "com.sidpremkumar.clawverview"]

    static func read(_ account: String) -> String? {
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8),
               !value.isEmpty {
                return value
            }
            if status != errSecSuccess && status != errSecItemNotFound {
                Secrets.note("Couldn't read \(account) from the Keychain (\(service)): \(message(status))")
            }
        }
        return nil
    }

    static func remove(_ account: String) {
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                Secrets.note("Couldn't remove \(account) from the Keychain (\(service)): \(message(status))")
            }
        }
    }

    private static func message(_ status: OSStatus) -> String {
        "\(status) \(SecCopyErrorMessageString(status, nil) as String? ?? "")"
    }
}
