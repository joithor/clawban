import SQLite3
import XCTest
@testable import Clawban

final class LinearOpenerTests: XCTestCase {
    func testIdentifierFromIssueURL() {
        XCTAssertEqual(LinearOpener.identifier(fromURL: "https://linear.app/vitalize/issue/PLA-1868/some-title"), "PLA-1868")
        XCTAssertEqual(LinearOpener.identifier(fromURL: "https://linear.app/vitalize/issue/PLA-1868"), "PLA-1868")
        XCTAssertNil(LinearOpener.identifier(fromURL: "https://linear.app/vitalize/team/PLA/all"))
        XCTAssertNil(LinearOpener.identifier(fromURL: "https://linear.app.evil.tld/x/issue/PLA-1"))
        XCTAssertNil(LinearOpener.identifier(fromURL: "https://github.com/a/b/issue/PLA-1"))
    }

    func testDonzoTargetOpensTheTask() {
        let d = LinearOpener.destination(identifier: "PLA-1868", url: "https://linear.app/v/issue/PLA-1868", target: .donzo,
                                         taskID: { $0 == "PLA-1868" ? "tsk:abc 1" : nil }, hasHandler: { _ in true })
        XCTAssertEqual(d?.absoluteString, "donzo://task/tsk:abc%201")
    }

    func testFallsBackToLinear() {
        let url = "https://linear.app/v/issue/PLA-1"
        func dest(_ t: LinearOpener.Target, task: String?, handler: Bool) -> String? {
            LinearOpener.destination(identifier: "PLA-1", url: url, target: t, taskID: { _ in task }, hasHandler: { _ in handler })?.absoluteString
        }
        XCTAssertEqual(dest(.browser, task: "t", handler: true), url)   // chose the browser
        XCTAssertEqual(dest(.donzo, task: nil, handler: true), url)     // Donzo doesn't track it
        XCTAssertEqual(dest(.donzo, task: "t", handler: false), url)    // Donzo not installed
    }

    func testLooksUpTheTaskInDonzosDatabase() throws {
        let path = NSTemporaryDirectory() + "donzo-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        for sql in ["CREATE TABLE linear_issue_links (task_id TEXT, identifier TEXT, deleted_at INTEGER)",
                    "INSERT INTO linear_issue_links VALUES ('tsk-1', 'PLA-7', NULL)",
                    "INSERT INTO linear_issue_links VALUES ('tsk-2', 'PLA-8', 123)"] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        sqlite3_close(db)
        XCTAssertEqual(LinearOpener.donzoTaskID(forIdentifier: "pla-7", dbPath: path), "tsk-1")
        XCTAssertNil(LinearOpener.donzoTaskID(forIdentifier: "PLA-8", dbPath: path), "deleted links don't count")
        XCTAssertNil(LinearOpener.donzoTaskID(forIdentifier: "PLA-9", dbPath: path))
        XCTAssertNil(LinearOpener.donzoTaskID(forIdentifier: "PLA-7", dbPath: path + ".missing"))
    }
}
