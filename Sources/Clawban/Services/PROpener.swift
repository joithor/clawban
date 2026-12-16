import AppKit
import Foundation

/// Where "Review" / "Open" on a pull request goes. Pure mapping plus a thin NSWorkspace wrapper.
enum PROpener {
    enum Target: String, CaseIterable {
        case browser, donzoCode, custom
    }

    static let targetKey = "prOpenTarget"
    static let templateKey = "prOpenCustomTemplate"
    static let donzoScheme = "donzo-code"

    struct Parts: Equatable { var owner: String; var repo: String; var number: String }

    /// Parses `https://github.com/<owner>/<repo>/pull/<n>` (trailing path, query and fragment tolerated).
    static func parse(_ url: String) -> Parts? {
        guard let u = URL(string: url), let host = u.host?.lowercased(),
              host == "github.com" || host == "www.github.com" else { return nil }
        let c = u.pathComponents.filter { $0 != "/" }
        guard c.count >= 4, c[2] == "pull", !c[3].isEmpty, c[3].allSatisfy(\.isNumber) else { return nil }
        return Parts(owner: c[0], repo: c[1], number: c[3])
    }

    /// The URL to open for a PR. `hasHandler` reports whether the target URL's scheme has an app.
    static func destination(for url: String, target: Target, template: String = "",
                            hasHandler: (URL) -> Bool) -> URL? {
        let original = URL(string: url)
        guard target != .browser, let p = parse(url) else { return original }
        let mapped: URL?
        switch target {
        case .browser:
            mapped = original
        case .donzoCode:
            mapped = URL(string: "\(donzoScheme)://pr/\(p.owner)/\(p.repo)/\(p.number)")
        case .custom:
            let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return original }
            let encoded = url.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? url
            mapped = URL(string: t
                .replacingOccurrences(of: "{owner}", with: p.owner)
                .replacingOccurrences(of: "{repo}", with: p.repo)
                .replacingOccurrences(of: "{number}", with: p.number)
                .replacingOccurrences(of: "{url}", with: encoded))
        }
        guard let mapped else { return original }
        return hasHandler(mapped) ? mapped : original
    }

    static var handlerExists: (URL) -> Bool = { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }

    static var donzoInstalled: Bool {
        guard let u = URL(string: "\(donzoScheme)://pr/o/r/1") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: u) != nil
    }

    static var currentTarget: Target {
        Target(rawValue: UserDefaults.standard.string(forKey: targetKey) ?? "") ?? .browser
    }

    /// Opens a PR per the user's setting.
    static func open(_ url: String) {
        let d = UserDefaults.standard
        let dest = destination(for: url, target: currentTarget, template: d.string(forKey: templateKey) ?? "",
                               hasHandler: handlerExists)
        if let dest { NSWorkspace.shared.open(dest) }
    }

    /// The PR's review page in Linear (`linear.review` redirects to it); nil when `url` isn't a GitHub PR.
    static func linearURL(for url: String) -> URL? {
        parse(url).flatMap { URL(string: "https://linear.review/\($0.owner)/\($0.repo)/pull/\($0.number)") }
    }

    /// Opens a PR in Linear, or its own page when it isn't a GitHub PR.
    static func openInLinear(_ url: String) {
        if let u = linearURL(for: url) ?? URL(string: url) { NSWorkspace.shared.open(u) }
    }

    /// Always the GitHub page.
    static func openOnGitHub(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
}
