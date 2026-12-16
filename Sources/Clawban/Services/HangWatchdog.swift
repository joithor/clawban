import Darwin
import Foundation
import MetricKit
import os

/// Notices when the main thread stops answering and says where it is stuck, so a freeze on someone else's Mac can be
/// diagnosed from their logs.
///
/// A background thread pings the main queue every `interval`. When a ping goes unanswered for `threshold` seconds it
/// logs (under subsystem "Clawban", category "hang") how long main has been blocked, the last activity the app marked
/// with `HangWatchdog.mark(_:)`, and the main thread's call stack. It logs again at 10 s and 30 s (a moving stack is a
/// loop, a fixed one a wait), and once main answers, how long the hang lasted. The same lines go to
/// `~/Library/Logs/Clawban/hangs.log` (kept under ~1 MB) so the user can send the file.
///
/// Nothing here reads app data: a line holds durations, marked activity names (fixed strings) and code addresses.
final class HangWatchdog: @unchecked Sendable {
    /// `-demo` runs write next to their store in the temporary folder, not into the user's logs.
    static let shared = HangWatchdog(logFileURL: CommandLine.arguments.contains("-demo")
        ? FileManager.default.temporaryDirectory.appendingPathComponent("clawban-demo-hangs.log")
        : HangWatchdog.defaultLogFileURL)
    nonisolated static let log = Logger(subsystem: "Clawban", category: "hang")

    /// How often main is pinged, and how long it may stay silent before it counts as hung.
    let interval: TimeInterval
    let threshold: TimeInterval
    /// After the first report, the main stack is logged again at these hang lengths.
    let followUps: [TimeInterval]
    /// Every report, as written (tests).
    var onReport: (@Sendable (String) -> Void)?
    static let maxLogBytes = 1_000_000

    private let lock = NSLock()
    private var lastPong = DispatchTime.now()
    private var pingOutstanding = false
    private var hangStart: DispatchTime?
    private var reported: Int = 0
    private var activity: StaticString = "idle"
    private var activityAt = DispatchTime.now()
    private var thread: Thread?
    private var stopped = false
    private var mainPort: mach_port_t = 0
    private var mainStackTop: UInt = 0
    private var mainStackBottom: UInt = 0
    /// Where `captureMainStack` writes return addresses; allocated once, so nothing allocates while main is suspended.
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: 128)
    let logFileURL: URL
    static let defaultLogFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Clawban", isDirectory: true).appendingPathComponent("hangs.log")

    init(interval: TimeInterval = 0.5, threshold: TimeInterval = 2, followUps: [TimeInterval] = [10, 30],
         logFileURL: URL = HangWatchdog.defaultLogFileURL) {
        self.interval = interval
        self.threshold = threshold
        self.followUps = followUps
        self.logFileURL = logFileURL
    }

    /// Starts watching. Call once, on the main thread, at launch.
    @MainActor
    func start() {
        guard thread == nil else { return }
        mainPort = mach_thread_self()
        let me = pthread_self()
        mainStackTop = UInt(bitPattern: pthread_get_stackaddr_np(me))
        mainStackBottom = mainStackTop &- UInt(pthread_get_stacksize_np(me))
        let t = Thread { [unowned self] in self.run() }
        t.name = "Clawban hang watchdog"
        t.qualityOfService = .utility
        thread = t
        t.start()
    }

    /// Records what the main thread is about to do (a fixed label, e.g. "AgentMonitor.pollOnce"), so a hang report
    /// can name it even without symbols. Cheap: a lock and two stores.
    /// Stops watching (tests). A stopped watchdog isn't started again.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    nonisolated static func mark(_ label: StaticString) {
        shared.lock.lock()
        shared.activity = label
        shared.activityAt = .now()
        shared.lock.unlock()
    }

    private func run() {
        var lastTick = DispatchTime.now()
        while !lock.withLock({ stopped }) {
            Thread.sleep(forTimeInterval: interval)
            let tick = DispatchTime.now()
            // This thread woke far later than asked (App Nap, a debugger pause, a starved machine): the time main
            // looks silent isn't main's doing. Start over instead of reporting it.
            let late = Double(tick.uptimeNanoseconds &- lastTick.uptimeNanoseconds) / 1e9 - interval
            lastTick = tick
            if late > 1 {
                lock.lock()
                if hangStart == nil { lastPong = tick }
                lock.unlock()
                continue
            }
            lock.lock()
            let now = DispatchTime.now()
            let silent = Double(now.uptimeNanoseconds &- lastPong.uptimeNanoseconds) / 1e9
            let needPing = !pingOutstanding
            if needPing { pingOutstanding = true }
            lock.unlock()
            if needPing {
                DispatchQueue.main.async { [self] in pong() }
            }
            check(silent: silent)
        }
    }

    private func pong() {
        lock.lock()
        let now = DispatchTime.now()
        let start = hangStart
        lastPong = now
        pingOutstanding = false
        hangStart = nil
        reported = 0
        lock.unlock()
        if let start {
            let secs = Double(now.uptimeNanoseconds &- start.uptimeNanoseconds) / 1e9
            write(String(format: "Main thread answered again after a %.1f s hang", secs))
        }
    }

    private func check(silent: TimeInterval) {
        // Only time spent waiting on a ping counts: `silent` restarts at every pong.
        lock.lock()
        let blocked = silent - interval
        let due = blocked >= threshold && (reported == 0 || (reported <= followUps.count && blocked >= followUps[reported - 1]))
        if due {
            if hangStart == nil { hangStart = lastPong }
            reported += 1
        }
        let label = activity
        let labelAge = Double(DispatchTime.now().uptimeNanoseconds &- activityAt.uptimeNanoseconds) / 1e9
        lock.unlock()
        guard due else { return }
        let n = captureMainStack()
        var lines = [String(format: "Main thread blocked for %.1f s. Last marked activity: %@ (%.1f s ago)", blocked,
                            "\(label)", labelAge)]
        lines += Self.describe(Array(UnsafeBufferPointer(start: frames, count: n)))
        write(lines.joined(separator: "\n"))
    }

    // MARK: Main thread stack

    /// Suspends the main thread just long enough to walk its frame pointers into `frames`. Returns the count.
    /// Between suspend and resume nothing allocates or takes a lock (main may hold the malloc lock).
    private func captureMainStack() -> Int {
        guard mainPort != 0, thread_suspend(mainPort) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(mainPort) }
        var pc: UInt = 0, fp: UInt = 0, lr: UInt = 0
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(mainPort, ARM_THREAD_STATE64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        pc = UInt(state.__pc); fp = UInt(state.__fp); lr = UInt(state.__lr)
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(mainPort, x86_THREAD_STATE64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        pc = UInt(state.__rip); fp = UInt(state.__rbp)
        #endif
        var n = 0
        frames[n] = Self.strip(pc); n += 1
        if lr != 0 { frames[n] = Self.strip(lr); n += 1 }
        // Each frame: [fp] = caller's fp, [fp + 8] = return address. Stay inside main's stack, moving up.
        while n < 128, fp >= mainStackBottom, fp &+ 16 <= mainStackTop, fp & 7 == 0 {
            guard let p = UnsafePointer<UInt>(bitPattern: fp) else { break }
            // Swift async frames tag their saved frame pointer (bit 60); untag it to keep walking.
            let next = p[0] & ~(UInt(1) << 60), ret = Self.strip(p[1])
            if ret == 0 { break }
            frames[n] = ret; n += 1
            if next <= fp { break }
            fp = next
        }
        return n
    }

    /// Drops pointer-authentication bits from a code address.
    private static func strip(_ address: UInt) -> UInt {
        #if arch(arm64)
        return address & 0x0000_000F_FFFF_FFFF
        #else
        return address
        #endif
    }

    /// One line per frame: image, offset in it, and the nearest symbol when the image has one. With the image's
    /// offset, `atos -o Clawban.app.dSYM/... -l <load address>` can name a frame in a stripped build.
    static func describe(_ addresses: [UInt]) -> [String] {
        addresses.enumerated().map { i, address in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else {
                return String(format: "  %2d  ??? 0x%lx", i, address)
            }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "???"
            let base = UInt(bitPattern: info.dli_fbase)
            var line = String(format: "  %2d  %@ +0x%lx", i, image, address &- base)
            if let sym = info.dli_sname {
                let name = String(cString: sym)
                line += "  " + demangle(name) + String(format: " +%lu", address &- UInt(bitPattern: info.dli_saddr))
            }
            return line
        }
    }

    /// Swift symbols demangled when the runtime can, else as they are.
    private static func demangle(_ name: String) -> String {
        typealias Fn = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
        guard name.hasPrefix("$s") || name.hasPrefix("_$s"),
              let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return name }
        let fn = unsafeBitCast(sym, to: Fn.self)
        let mangled = name.hasPrefix("_") ? String(name.dropFirst()) : name
        guard let out = mangled.withCString({ fn($0, strlen($0), nil, nil, 0) }) else { return name }
        defer { free(out) }
        return String(cString: out)
    }

    // MARK: Output

    /// Which build is talking: a report is only useful with the matching symbols.
    static let buildLabel: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let id = Bundle.main.bundleIdentifier ?? "?"
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(id) \(version) (\(build))"
    }()

    private func write(_ text: String) {
        Self.log.error("\(text, privacy: .public)")
        onReport?(text)
        let stamp = ISO8601DateFormatter().string(from: .now)
        let entry = "\(stamp) [\(Self.buildLabel)] \(text)\n"
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: logFileURL.path))?[.size] as? Int, size > Self.maxLogBytes {
            let old = dir.appendingPathComponent("hangs.1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logFileURL, to: old)
        }
        if let h = try? FileHandle(forWritingTo: logFileURL) {
            h.seekToEndOfFile()
            h.write(Data(entry.utf8))
            try? h.close()
        } else {
            try? Data(entry.utf8).write(to: logFileURL)
        }
    }
}

/// Saves the hang and crash reports macOS hands the app through MetricKit (delivered up to a day later, with call
/// stacks) to `~/Library/Logs/Clawban/`, next to `hangs.log`, so the user can send them.
final class HangDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = HangDiagnostics()

    func start() { MXMetricManager.shared.add(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let dir = HangWatchdog.shared.logFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        for (i, payload) in payloads.enumerated() {
            let hangs = payload.hangDiagnostics?.count ?? 0
            HangWatchdog.log.notice("MetricKit diagnostics: \(hangs) hang(s), \(payload.crashDiagnostics?.count ?? 0) crash(es)")
            try? payload.jsonRepresentation().write(to: dir.appendingPathComponent("diagnostics-\(stamp)-\(i).json"))
        }
    }
}
