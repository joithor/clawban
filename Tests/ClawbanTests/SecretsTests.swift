import XCTest
@testable import Clawban

/// The test host is a real Clawban.app: it must never read, write or delete the user's real Linear key.
@MainActor
final class SecretsTests: XCTestCase {
    func testSecretsAreOffInTests() {
        XCTAssertFalse(Secrets.isEnabled)
        XCTAssertNil(Secrets.get("linear-api-key"))
        XCTAssertFalse(Secrets.set("lin_api_fake", for: "linear-api-key"))
        Secrets.remove("linear-api-key")   // a no-op here
    }

    func testLinearSyncStartsWithoutAKeyInTests() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claw-kc-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let sync = LinearSync(store: AppStore(fileURL: url))
        XCTAssertFalse(sync.isConfigured)
        sync.saveKey("lin_api_fake")
        XCTAssertTrue(sync.isConfigured)
        sync.removeKey()
        XCTAssertFalse(sync.isConfigured)
    }
}

/// The file behind `Secrets`, in a temporary folder.
final class SecretFileTests: XCTestCase {
    private var dir: URL!
    private var file: SecretFile!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-secrets-\(UUID())/Clawban")
        file = SecretFile(url: dir.appendingPathComponent("secrets.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    func testSetGetRemove() {
        XCTAssertNil(file.get("linear-api-key"))
        XCTAssertTrue(file.set("lin_api_1", for: "linear-api-key"))
        XCTAssertTrue(file.set("glsa_2", for: "grafana-token"))
        XCTAssertEqual(file.get("linear-api-key"), "lin_api_1")
        XCTAssertTrue(file.set("lin_api_3", for: "linear-api-key"))
        XCTAssertEqual(file.get("linear-api-key"), "lin_api_3")
        XCTAssertTrue(file.remove("linear-api-key"))
        XCTAssertNil(file.get("linear-api-key"))
        XCTAssertEqual(file.get("grafana-token"), "glsa_2")
        XCTAssertTrue(file.remove("not-there"))
    }

    func testOnlyTheUserCanRead() throws {
        file.set("lin_api_1", for: "linear-api-key")
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(fileMode, 0o600)
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(leftovers, ["secrets.json"])
    }

    func testAnUnreadableFileReadsAsEmptyAndIsReplacedOnSave() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file.url)
        XCTAssertNil(file.get("linear-api-key"))
        XCTAssertTrue(file.set("lin_api_1", for: "linear-api-key"))
        XCTAssertEqual(file.get("linear-api-key"), "lin_api_1")
    }
}
