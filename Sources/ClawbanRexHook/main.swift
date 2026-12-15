// clawban-rex-hook: compiled, signed Swift hook helper bundled in Clawban.app/Contents/MacOS/clawban-rex-hook.
//
// Design goals:
// - < 5 ms no-op exit when CLAWBAN_AGENT_ID is unset (checked via getenv before reading stdin).
// - Validates CLAWBAN_AGENT_ID (^cb_[0-9a-f]{32}$) and REX_BLOCK (^block:[0-9a-f-]+$).
// - Parses Claude, Codex, and Antigravity hook JSON payloads on stdin (snake_case and camelCase).
// - Outputs empty stdout for claude/codex and protojson `{}` for agy.
// - Writes atomically (openat(O_DIRECTORY|O_NOFOLLOW) + 0600 temp + renameat) to
//   rex-state/<agentID>.<sanitizedBlockID>.json so sibling split panes never clobber the primary pane.

import Darwin
import Foundation

// MARK: - Fast CLI parse

var provider = ""
var stateDirOverride: String?
do {
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        let a = args[i]
        if a == "--provider", i + 1 < args.count {
            provider = args[i + 1].lowercased()
            i += 2
        } else if a.hasPrefix("--provider=") {
            provider = String(a.dropFirst("--provider=".count)).lowercased()
            i += 1
        } else if a == "--state-dir", i + 1 < args.count {
            stateDirOverride = args[i + 1]
            i += 2
        } else if a.hasPrefix("--state-dir=") {
            stateDirOverride = String(a.dropFirst("--state-dir=".count))
            i += 1
        } else {
            i += 1
        }
    }
}

func finish(_ code: Int32 = 0) -> Never {
    if provider == "agy" {
        let out = "{}\n"
        _ = out.withCString { Darwin.write(STDOUT_FILENO, $0, 3) }
    }
    Darwin._exit(code)
}

// Fast-path exit (< 5 ms) when invoked outside a Clawban-managed Rex pane.
guard let rawAgentCStr = getenv("CLAWBAN_AGENT_ID") else {
    finish(0)
}
let agentID = String(cString: rawAgentCStr)
if agentID.isEmpty {
    finish(0)
}

guard provider == "claude" || provider == "codex" || provider == "agy" else {
    finish(0)
}

// MARK: - Strict ID validation

func isValidAgentID(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    guard bytes.count == 35, bytes[0] == 0x63, bytes[1] == 0x62, bytes[2] == 0x5F else { return false }
    for b in bytes.dropFirst(3) {
        let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        if !ok { return false }
    }
    return true
}

func isValidBlockID(_ id: String) -> Bool {
    guard id.hasPrefix("block:") else { return false }
    let suffix = id.dropFirst("block:".count)
    guard !suffix.isEmpty, suffix.count <= 64 else { return false }
    return suffix.utf8.allSatisfy { b in
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || b == 0x2D
    }
}

func sanitizedBlockFileComponent(_ blockID: String) -> String {
    String(blockID.map { ch -> Character in
        if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") { return ch }
        return "_"
    })
}

guard isValidAgentID(agentID),
      let rawBlockCStr = getenv("REX_BLOCK") else {
    finish(0)
}
let blockID = String(cString: rawBlockCStr)
guard isValidBlockID(blockID) else {
    finish(0)
}

// MARK: - Bounded stdin read (256 KB cap)

func readBoundedStdin(maxBytes: Int = 256 * 1024) -> Data {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    while out.count < maxBytes {
        let want = min(buf.count, maxBytes - out.count)
        let n = Darwin.read(STDIN_FILENO, &buf, want)
        if n > 0 {
            out.append(buf, count: n)
        } else if n == 0 {
            break
        } else {
            if errno == EINTR { continue }
            break
        }
    }
    return out
}

let stdinData = readBoundedStdin()
let payload = (try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any]) ?? [:]

func stringField(_ keys: [String]) -> String? {
    for k in keys {
        if let s = payload[k] as? String, !s.isEmpty { return s }
    }
    return nil
}

func intField(_ keys: [String]) -> Int? {
    for k in keys {
        if let n = payload[k] as? Int { return n }
        if let n = payload[k] as? NSNumber { return n.intValue }
    }
    return nil
}

let eventName = stringField(["hook_event_name", "hookEventName", "event", "hook_event"]) ?? ""
let transcriptPath = stringField(["transcript_path", "transcriptPath"])
let notificationType = stringField(["notification_type", "notificationType"])
let message = stringField(["message", "last_assistant_message", "lastAssistantMessage", "reason", "title"])
let toolName = stringField(["tool_name", "toolName"])
let cwd = stringField(["cwd", "working_directory", "workingDirectory"])

// MARK: - Event -> State mapping

let mappedState: String?
switch provider {
case "claude":
    switch eventName {
    case "UserPromptSubmit":
        mappedState = "running"
    case "PermissionRequest":
        mappedState = "waiting"
    case "Notification":
        // Treat permission/elicitation/idle prompts as waiting; ignore unrelated informational notices.
        if let nt = notificationType?.lowercased(),
           nt == "permission_prompt" || nt == "elicitation_dialog" || nt == "idle_prompt" {
            mappedState = "waiting"
        } else if notificationType == nil {
            mappedState = "waiting"
        } else {
            mappedState = nil
        }
    case "Stop", "SubagentStop":
        mappedState = eventName == "Stop" ? "completed" : nil
    default:
        mappedState = nil
    }

case "codex":
    switch eventName {
    case "UserPromptSubmit", "user_prompt_submit":
        mappedState = "running"
    case "PermissionRequest", "permission_request":
        mappedState = "waiting"
    case "Stop", "stop":
        mappedState = "completed"
    default:
        mappedState = nil
    }

case "agy":
    switch eventName {
    case "PreInvocation", "pre_invocation":
        // Antigravity invokes PreInvocation on every turn step; only write running when invocationNum == 0.
        let num = intField(["invocationNum", "invocation_num"]) ?? 0
        if num != 0 {
            finish(0)
        }
        mappedState = "running"
    case "Stop", "stop":
        mappedState = "completed"
    default:
        mappedState = nil
    }

default:
    mappedState = nil
}

guard let mappedState else {
    finish(0)
}

// MARK: - Atomic 0600 write via openat(O_DIRECTORY|O_NOFOLLOW) + renameat

let stateDir: URL
if let override = stateDirOverride, !override.isEmpty {
    stateDir = URL(fileURLWithPath: override, isDirectory: true)
} else {
    stateDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Clawban", isDirectory: true)
        .appendingPathComponent("rex-state", isDirectory: true)
}

func ensurePrivateDir(_ dir: URL) -> Bool {
    let fm = FileManager.default
    if !fm.fileExists(atPath: dir.path) {
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
    }
    let fd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    return fchmod(fd, 0o700) == 0
}

func writeAtomicPrivate(_ data: Data, fileName: String, in dir: URL) {
    guard ensurePrivateDir(dir) else { return }
    let dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard dirFD >= 0 else { return }
    defer { Darwin.close(dirFD) }

    var dstStat = stat()
    if fstatat(dirFD, fileName, &dstStat, AT_SYMLINK_NOFOLLOW) == 0 {
        guard (dstStat.st_mode & S_IFMT) == S_IFREG else { return }
    }

    let tmpName = ".\(fileName).\(getpid()).\(arc4random()).tmp"
    let tmpFD = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard tmpFD >= 0 else { return }

    var ok = false
    defer {
        Darwin.close(tmpFD)
        if !ok { _ = unlinkat(dirFD, tmpName, 0) }
    }

    let wrote: Bool = data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var remaining = raw.count
        var offset = 0
        while remaining > 0 {
            let n = Darwin.write(tmpFD, base.advanced(by: offset), remaining)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
            remaining -= n
        }
        return true
    }
    guard wrote else { return }
    _ = fchmod(tmpFD, 0o600)
    if renameat(dirFD, tmpName, dirFD, fileName) == 0 {
        ok = true
    }
}

var record: [String: Any] = [
    "agent_id": agentID,
    "block_id": blockID,
    "provider": provider,
    "event": eventName,
    "state": mappedState,
    "updated_at": ISO8601DateFormatter().string(from: Date()),
    "updated_at_epoch": Date().timeIntervalSince1970,
]
if let transcriptPath { record["transcript_path"] = transcriptPath }
if let message { record["message"] = String(message.prefix(400)) }
if let toolName { record["tool_name"] = String(toolName.prefix(120)) }
if let cwd { record["cwd"] = cwd }

if let jsonData = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]) {
    let fileName = "\(agentID).\(sanitizedBlockFileComponent(blockID)).json"
    writeAtomicPrivate(jsonData, fileName: fileName, in: stateDir)
}

finish(0)
