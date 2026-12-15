import Foundation

/// The "copy debug info" report from the mate chat: what Clawban knows about a board's inbox and its mate/minion
/// threads, as plain text to paste into a bug report. Never includes tokens or keys; chat text is cut short.
enum MateDebug {
    struct Context {
        var now: Date
        var t3Reachable: Bool?
        var canMessage: Bool
        var lastDigestCheck: Date?
        var lastDigestAttempt: Date?
        var mateRun: InboxActions.LatestRun?
        var minionRun: InboxActions.LatestRun?
        // Additive Rex runtime diagnostics (nil for T3 boards — zero secrets ever included).
        var rexReachable: Bool? = nil
        var rexRemoteControlWarning: String? = nil
        var rexTelemetryTier: String? = nil
        var rexHookUpdatedAt: Date? = nil
        var codexTrustStatus: RexHookInstaller.CodexTrustStatus? = nil
        var ghPausedUntil: Date? = nil
    }

    static func clip(_ s: String, _ n: Int = 220) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ⏎ ").trimmingCharacters(in: .whitespaces)
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }

    private static func ago(_ d: Date?, _ now: Date) -> String {
        guard let d else { return "never" }
        let s = max(0, Int(now.timeIntervalSince(d)))
        return s < 90 ? "\(s)s ago" : s < 5400 ? "\(s / 60)m ago" : "\(s / 3600)h ago"
    }

    private static func run(_ r: InboxActions.LatestRun?, _ now: Date, isRex: Bool = false) -> String {
        guard let r else { return isRex ? "no hook state" : "unreadable (T3 database)" }
        return r.active ? "running" : "idle, last run ended \(ago(r.endedAt, now))"
    }

    static func report(board: Board, chatItems: [TranscriptItem], context c: Context) -> String {
        let isRex = board.effectiveRuntime == .rex
        var out: [String] = ["Clawban debug · board \"\(board.name)\" · \(c.now.formatted(.iso8601))"]
        out.append("instructions: current v\(MateUpdates.currentVersion); mate v\(board.mate?.instructionsVersion.map(String.init) ?? "nil"), minion v\(board.minion?.instructionsVersion.map(String.init) ?? "nil")")
        out.append("mate thread: \(board.mate?.threadID ?? "none") · \(run(c.mateRun, c.now, isRex: isRex))")
        out.append("minion thread: \(board.minion?.threadID ?? "none") · \(run(c.minionRun, c.now, isRex: isRex))")
        out.append("T3 reachable: \(c.t3Reachable.map { $0 ? "yes" : "NO" } ?? "unknown") · can message threads: \(c.canMessage)")
        if board.effectiveRuntime == .rex || c.rexReachable != nil || c.rexTelemetryTier != nil {
            out.append("Rex reachable: \(c.rexReachable.map { $0 ? "yes" : "NO" } ?? "unknown") · tier: \(c.rexTelemetryTier ?? "tier2") · hook age: \(ago(c.rexHookUpdatedAt, c.now))")
            if let warn = c.rexRemoteControlWarning, !warn.isEmpty {
                out.append("Rex Remote Control: \(clip(warn, 140))")
            }
            if let mateRex = board.mate?.rex {
                out.append("Rex mate: session \(mateRex.sessionID) · block \(mateRex.blockID) · cli \(mateRex.cli.rawValue)")
            }
            if let minionRex = board.minion?.rex {
                out.append("Rex minion: session \(minionRex.sessionID) · block \(minionRex.blockID) · cli \(minionRex.cli.rawValue)")
            }
            if let trust = c.codexTrustStatus {
                let trustLabel: String
                switch trust {
                case .trusted: trustLabel = "trusted"
                case .untrusted(let hint): trustLabel = "untrusted (\(hint))"
                case .notInstalled: trustLabel = "not installed"
                }
                out.append("Codex /hooks trust: \(trustLabel)")
            }
            if let until = c.ghPausedUntil, until > c.now {
                out.append("GitHub gh backoff until: \(until.formatted(.iso8601))")
            }
        }
        let lull = c.mateRun.map { InboxActions.isLull($0, now: c.now) }
        out.append("digests: last check \(ago(c.lastDigestCheck, c.now)), last send attempt \(ago(c.lastDigestAttempt, c.now)); "
                   + "spacing \(Int(InboxActions.digestSpacing / 60))m, needs the mate quiet \(Int(InboxActions.lull))s; mate quiet now: \(lull.map { $0 ? "yes" : "no" } ?? "unknown")")
        let inbox = board.inbox ?? []
        out.append("")
        out.append("inbox (\(inbox.filter(\.isOpen).count) open, \(inbox.filter { !$0.isOpen }.count) resolved):")
        for item in inbox.sorted(by: { $0.createdAt < $1.createdAt }).suffix(15) {
            var state = !item.isOpen ? "RESOLVED" : item.isHeld ? "open/with-mate" : "open"
            if item.isOpen {
                if item.digestedAt == nil { state += " · NOT digested to mate" }
                if InboxActions.shouldNotify(item, now: c.now) { state += " · due to notify user" }
            }
            out.append("- \(item.id) [\(item.kind.rawValue)] \(clip(item.displaySummary, 90)) · \(state)")
            out.append("    created \(ago(item.createdAt, c.now)) · digested \(ago(item.digestedAt, c.now)) · notified \(ago(item.notifiedAt, c.now))"
                       + (item.discussedAt != nil ? " · discussed \(ago(item.discussedAt, c.now))" : "")
                       + (item.resolution.map { " · resolution: \(clip($0, 100))" } ?? ""))
        }
        out.append("")
        out.append("last chat items (this thread):")
        for item in chatItems.suffix(12) {
            switch item.kind {
            case .message(let isUser, let text, _, let fromAgent):
                out.append("- \(isUser ? (fromAgent ? "agent→" : "user") : "assistant"): \(clip(text))")
            case .tool(let t): out.append("- tool: \(clip(t.summary, 120))" + (t.output.map { " → \(clip($0, 100))" } ?? ""))
            case .request(let text, _): out.append("- request: \(clip(text))")
            case .notice(let text, let isError): out.append("- \(isError ? "error" : "notice"): \(clip(text))")
            case .reasoning: out.append("- (reasoning)")
            }
        }
        return out.joined(separator: "\n")
    }
}
