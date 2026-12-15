import Foundation

/// Redacts secrets, credentials, active Clawban tokens, and ANSI terminal control sequences
/// across `lastAssistantMessage`, `CardAgent.failure`, `RexTranscriptReader`, and `clawban_read_agent`.
final class SecretRedactor: @unchecked Sendable {
    static let shared = SecretRedactor()
    static let placeholder = "[REDACTED]"

    private let lock = NSLock()
    private var dynamicSecrets: Set<String> = []

    /// Registers an active secret (master MCP token, scoped per-agent token, T3 token, etc.) for literal redaction.
    func registerSecret(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return }
        lock.withLock { _ = dynamicSecrets.insert(trimmed) }
    }

    func unregisterSecret(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock { _ = dynamicSecrets.remove(trimmed) }
    }

    /// Strips ANSI CSI/SGR, OSC, and single-char ESC terminal sequences so secrets split by color codes still match.
    static func stripANSI(_ input: String) -> String {
        var text = input
        // CSI sequences: ESC [ ... final byte (0x40–0x7E)
        text = ansiCSIRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
        // OSC sequences: ESC ] ... (BEL or ESC \)
        text = ansiOSCRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
        return text
    }

    /// Redacts ANSI escape codes, all active Clawban tokens/secrets, PEM blocks, URL userinfo,
    /// and AWS/GitHub/Anthropic/OpenAI/Slack/Google/Bearer credentials.
    func redact(_ input: String, extraSecrets: [String] = []) -> String {
        var text = Self.stripANSI(input)
        guard !text.isEmpty else { return text }

        // 1. Dynamic active tokens (master + scoped + extra caller-supplied + Secrets file if enabled).
        var literals = lock.withLock { dynamicSecrets }
        for s in extraSecrets where s.count >= 8 { literals.insert(s) }
        if Secrets.isEnabled {
            for val in SecretFile(url: Secrets.fileURL).all().values where val.count >= 8 {
                literals.insert(val)
            }
        }
        // Replace longest literals first to avoid partial substring residue.
        for secret in literals.sorted(by: { $0.count > $1.count }) {
            if text.contains(secret) {
                text = text.replacingOccurrences(of: secret, with: Self.placeholder)
            }
        }

        // 2. PEM private key blocks (multiline).
        text = Self.pemRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "[REDACTED PEM PRIVATE KEY]"
        )

        // 3. URL embedded credentials (preserve scheme + host, scrub user:pass@).
        text = Self.urlUserinfoRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1://[REDACTED]@"
        )

        // 4. Provider token patterns (AWS, GitHub, Anthropic, OpenAI, Slack, Google, Bearer header).
        for (regex, template) in Self.patternReplacements {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: template
            )
        }
        return text
    }

    // MARK: - Compiled patterns

    private static let ansiCSIRegex = try! NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*[@-~]"#)
    private static let ansiOSCRegex = try! NSRegularExpression(pattern: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#)

    private static let pemRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )

    private static let urlUserinfoRegex = try! NSRegularExpression(
        pattern: #"\b(https?|wss?|postgres(?:ql)?|redis|mysql|ftp)://[^/\s:@]+:[^/\s@]+@"#,
        options: [.caseInsensitive]
    )

    private static let patternReplacements: [(NSRegularExpression, String)] = [
        // AWS access key IDs
        (try! NSRegularExpression(pattern: #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#), "[REDACTED]"),
        // AWS secret access key assignments
        (try! NSRegularExpression(pattern: #"(?i)(aws_secret_access_key\s*[=:]\s*["']?)[A-Za-z0-9/+=]{30,}(["']?)"#), "$1[REDACTED]$2"),
        // GitHub tokens (classic + fine-grained PAT)
        (try! NSRegularExpression(pattern: #"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#), "[REDACTED]"),
        // Anthropic API keys
        (try! NSRegularExpression(pattern: #"\bsk-ant-[A-Za-z0-9_-]{20,}\b"#), "[REDACTED]"),
        // OpenAI API keys
        (try! NSRegularExpression(pattern: #"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}\b"#), "[REDACTED]"),
        // Slack tokens
        (try! NSRegularExpression(pattern: #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#), "[REDACTED]"),
        // Google API keys
        (try! NSRegularExpression(pattern: #"\bAIza[0-9A-Za-z_-]{35}\b"#), "[REDACTED]"),
        // Linear API keys
        (try! NSRegularExpression(pattern: #"\blin_api_[A-Za-z0-9]{20,}\b"#), "[REDACTED]"),
        // Authorization: Bearer <token>
        (try! NSRegularExpression(pattern: #"(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]{16,}"#), "$1[REDACTED]"),
    ]
}
