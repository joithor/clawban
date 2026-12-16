import XCTest
@testable import Clawban

@MainActor
final class HangWatchdogTests: XCTestCase {
    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testReportsABlockedMainThreadWithItsStackThenTheRecovery() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("hangs-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let watchdog = HangWatchdog(interval: 0.1, threshold: 0.5, followUps: [], logFileURL: log)
        let reports = Reports()
        watchdog.onReport = { reports.add($0) }
        watchdog.start()
        defer { watchdog.stop() }
        spin(0.4)
        XCTAssertTrue(reports.all.isEmpty, "An idle main thread isn't a hang: \(reports.all)")

        Thread.sleep(forTimeInterval: 1.2)  // the hang
        spin(0.5)

        let all = reports.all
        let hang = try XCTUnwrap(all.first { $0.hasPrefix("Main thread blocked for") }, "No hang report in \(all)")
        let frames = hang.split(separator: "\n").dropFirst()
        XCTAssertGreaterThan(frames.count, 3, "The report carries the main thread's stack:\n\(hang)")
        XCTAssertTrue(frames.contains { $0.localizedCaseInsensitiveContains("sleep") },
                      "The stack shows where main was stuck (sleeping):\n\(hang)")
        XCTAssertTrue(frames.contains { $0.contains("HangWatchdogTests") },
                      "The stack reaches this test:\n\(hang)")
        XCTAssertTrue(all.contains { $0.hasPrefix("Main thread answered again after") }, "No recovery line in \(all)")
        let file = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(file.contains("Main thread blocked for"), "The report is in the log file too")
    }

    func testShortStallsAreNotReported() {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("hangs-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let watchdog = HangWatchdog(interval: 0.1, threshold: 1, followUps: [], logFileURL: log)
        let reports = Reports()
        watchdog.onReport = { reports.add($0) }
        watchdog.start()
        defer { watchdog.stop() }
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 0.3)
            spin(0.2)
        }
        XCTAssertTrue(reports.all.isEmpty, "Stalls under the threshold aren't hangs: \(reports.all)")
    }
}
