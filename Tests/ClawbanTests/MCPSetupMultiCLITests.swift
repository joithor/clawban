import Darwin
import XCTest
@testable import Clawban

final class MCPSetupMultiCLITests: XCTestCase {
    private func fileMode(_ url: URL) throws -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        return st.st_mode & 0o777
    }

    func testCodexTOMLIdempotentEscapingAndPreservation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let configURL = tmp.appendingPathComponent("config.toml")

        let original = """
        # Top comment with API settings
        model = "gpt-5.4"
        openai_api_key = "sk-test-keep-me"

        [hooks.state."/Users/joi/.codex/hooks.json:stop:0:0"]
        trusted_hash = "sha256:abcdef"

        [mcp_servers.other]
        command = "/usr/local/bin/other-mcp" # keep comment
        """
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try Data(original.utf8).write(to: configURL)

        let bridge = #"/Applications/Clawban "Dev"\Contents/MacOS/clawban-mcp"#
        try MCPSetup.writeCodexConfig(bridge: bridge, configURL: configURL)

        let firstWrite = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(firstWrite.contains(#"openai_api_key = "sk-test-keep-me""#))
        XCTAssertTrue(firstWrite.contains(#"trusted_hash = "sha256:abcdef""#))
        XCTAssertTrue(firstWrite.contains(#"command = "/usr/local/bin/other-mcp" # keep comment"#))
        XCTAssertTrue(firstWrite.contains("[mcp_servers.clawban]"))
        XCTAssertTrue(firstWrite.contains(#"command = "/Applications/Clawban \"Dev\"\\Contents/MacOS/clawban-mcp""#))
        XCTAssertEqual(try fileMode(configURL), 0o600)

        let backupURL = configURL.appendingPathExtension("clawban.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(try fileMode(backupURL), 0o600)
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), original)
        XCTAssertTrue(MCPSetup.isCodexConfigured(bridge: bridge, configURL: configURL))

        // Idempotent second run produces byte-identical output and keeps original backup intact.
        try MCPSetup.writeCodexConfig(bridge: bridge, configURL: configURL)
        let secondWrite = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertEqual(secondWrite, firstWrite)
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), original)

        // Updating to a new bridge path updates in-place without duplicating table header.
        let newBridge = "/Applications/Clawban.app/Contents/MacOS/clawban-mcp"
        try MCPSetup.writeCodexConfig(bridge: newBridge, configURL: configURL)
        let thirdWrite = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertEqual(thirdWrite.components(separatedBy: "[mcp_servers.clawban]").count - 1, 1)
        XCTAssertTrue(MCPSetup.isCodexConfigured(bridge: newBridge, configURL: configURL))
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), original)
    }

    func testCodexTOMLUpdatesQuotedTableInPlaceAndPreservesExtraKeys() throws {
        let existing = """
        [mcp_servers."clawban"]
        startup_timeout_sec = 30
        command = "/old/clawban-mcp"
        """
        let updated = try MCPSetup.upsertCodexTOML(existing, bridge: "/new/clawban-mcp")
        XCTAssertTrue(updated.contains("startup_timeout_sec = 30"))
        XCTAssertTrue(updated.contains(#"command = "/new/clawban-mcp""#))
        XCTAssertFalse(updated.contains("/old/clawban-mcp"))
        XCTAssertEqual(updated.components(separatedBy: "clawban").count - 1, 2) // header + command path
    }

    func testAntigravityJSONIdempotentPreservationAndPermissions() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let configURL = tmp.appendingPathComponent("mcp_config.json")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let original = """
        {
          "mcpServers": {
            "linear": { "command": "/usr/local/bin/linear-mcp", "env": { "TOKEN": "keep-secret" } }
          },
          "theme": "dark"
        }
        """
        try Data(original.utf8).write(to: configURL)

        let bridge = "/Applications/Clawban.app/Contents/MacOS/clawban-mcp"
        try MCPSetup.writeAntigravityConfig(bridge: bridge, configURL: configURL)

        let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        XCTAssertEqual(parsed?["theme"] as? String, "dark")
        let servers = parsed?["mcpServers"] as? [String: Any]
        let linear = servers?["linear"] as? [String: Any]
        XCTAssertEqual((linear?["env"] as? [String: String])?["TOKEN"], "keep-secret")
        let clawban = servers?["clawban"] as? [String: Any]
        XCTAssertEqual(clawban?["command"] as? String, bridge)
        XCTAssertEqual(try fileMode(configURL), 0o600)
        XCTAssertTrue(MCPSetup.isAntigravityConfigured(bridge: bridge, configURL: configURL))

        let backupURL = configURL.appendingPathExtension("clawban.bak")
        XCTAssertEqual(try fileMode(backupURL), 0o600)
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), original)

        // Second write is idempotent.
        let before = try Data(contentsOf: configURL)
        try MCPSetup.writeAntigravityConfig(bridge: bridge, configURL: configURL)
        XCTAssertEqual(try Data(contentsOf: configURL), before)
    }

    func testRefusesSymlinksForBothCodexAndAntigravity() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-sym-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let realFile = tmp.appendingPathComponent("real.txt")
        try Data("secret".utf8).write(to: realFile)

        let codexLink = tmp.appendingPathComponent("config.toml")
        try FileManager.default.createSymbolicLink(at: codexLink, withDestinationURL: realFile)
        XCTAssertThrowsError(try MCPSetup.writeCodexConfig(bridge: "/bin/clawban-mcp", configURL: codexLink)) { err in
            XCTAssertEqual(err as? MCPSetup.SetupError, .unsafeFile(codexLink.path))
        }

        let danglingLink = tmp.appendingPathComponent("mcp_config.json")
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: tmp.appendingPathComponent("nonexistent").path)
        XCTAssertThrowsError(try MCPSetup.writeAntigravityConfig(bridge: "/bin/clawban-mcp", configURL: danglingLink)) { err in
            XCTAssertEqual(err as? MCPSetup.SetupError, .unsafeFile(danglingLink.path))
        }

        // Verify realFile was never modified.
        XCTAssertEqual(try String(contentsOf: realFile, encoding: .utf8), "secret")
    }

    func testRefusesSymlinkedAncestorDirectoryForAntigravityAndCodex() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-anc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let outside = tmp.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let fakeGemini = tmp.appendingPathComponent(".gemini")
        try FileManager.default.createSymbolicLink(at: fakeGemini, withDestinationURL: outside)
        let nestedConfig = fakeGemini.appendingPathComponent("config/mcp_config.json")

        XCTAssertThrowsError(try MCPSetup.writeAntigravityConfig(bridge: "/bin/clawban-mcp", configURL: nestedConfig)) { err in
            XCTAssertEqual(err as? MCPSetup.SetupError, .unsafeFile(fakeGemini.path))
        }
        // Must NOT have created outside/config or written anything outside!
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("config").path))
    }

    func testCodexTOMLMultilineStringsArraysCRLFAndDottedKeys() throws {
        let multilineDoc = """
        description = \"\"\"
        [mcp_servers.clawban]
        command = "/fake/inside/multiline"
        \"\"\"

        [mcp_servers.clawban]
        args = [
          "[not_a_table]"
        ]
        command = \"\"\"
        /old/multiline/path
        \"\"\"
        """
        let updated = try MCPSetup.upsertCodexTOML(multilineDoc, bridge: "/new/clawban-mcp")
        XCTAssertTrue(updated.contains(#"command = "/fake/inside/multiline""#))
        XCTAssertTrue(updated.contains(#"command = "/new/clawban-mcp""#))
        XCTAssertFalse(updated.contains("/old/multiline/path"))

        // CRLF trailing newline must not add a spurious blank line.
        let crlf = "model = \"gpt-5\"\r\n"
        let crlfUpdated = try MCPSetup.upsertCodexTOML(crlf, bridge: "/bin/clawban-mcp")
        XCTAssertEqual(crlfUpdated, "model = \"gpt-5\"\n\n[mcp_servers.clawban]\ncommand = \"/bin/clawban-mcp\"\n")

        // Dotted key under [mcp_servers] updates in place instead of creating duplicate table.
        let dotted = "[mcp_servers]\nclawban.command = '/old/path'\n"
        let dottedUpdated = try MCPSetup.upsertCodexTOML(dotted, bridge: "/new/path")
        XCTAssertEqual(dottedUpdated, "[mcp_servers]\nclawban.command = \"/new/path\"\n")

        // Inline table refuses corrupting with duplicate table.
        let inline = "[mcp_servers]\nclawban = { command = \"/old\" }\n"
        XCTAssertThrowsError(try MCPSetup.upsertCodexTOML(inline, bridge: "/new"))

        // isCodexConfigured matches varied spacing & literal strings.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-cfg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let cfg = tmp.appendingPathComponent("config.toml")
        try Data("[mcp_servers.clawban]\n\"command\"  =  '/opt/clawban-mcp'\n".utf8).write(to: cfg)
        XCTAssertTrue(MCPSetup.isCodexConfigured(bridge: "/opt/clawban-mcp", configURL: cfg))

        // Non-object mcpServers in JSON refuses clobbering.
        let badJSON = tmp.appendingPathComponent("mcp_config.json")
        try Data(#"{"mcpServers": []}"#.utf8).write(to: badJSON)
        XCTAssertThrowsError(try MCPSetup.writeAntigravityConfig(bridge: "/bin/clawban-mcp", configURL: badJSON))
    }
}
