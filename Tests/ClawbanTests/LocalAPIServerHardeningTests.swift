import Darwin
import Foundation
import XCTest
@testable import Clawban

/// Verifies `LocalAPIServer` hardening (`TP-3`): tri-state HTTP framing parser, 400/403/413/503 responses,
/// 64-connection cap, Host/Origin validation, constant-time bearer compare, and `0700`/`0600` atomic file permissions.
@MainActor
final class LocalAPIServerHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("claw-api-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: Tri-state HTTPRequest parser unit tests

    func testParserRejectsMalformedFramingImmediately() {
        // Negative Content-Length
        if case .invalid(let status, _) = HTTPRequest.parse(Data("POST /call HTTP/1.1\r\nHost: 127.0.0.1:47821\r\nContent-Length: -1\r\n\r\n".utf8)) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected immediate 400 for negative Content-Length")
        }

        // Duplicate Content-Length
        if case .invalid(let status, _) = HTTPRequest.parse(Data("POST /call HTTP/1.1\r\nHost: 127.0.0.1:47821\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}".utf8)) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected immediate 400 for duplicate Content-Length")
        }

        // Transfer-Encoding
        if case .invalid(let status, _) = HTTPRequest.parse(Data("POST /call HTTP/1.1\r\nHost: 127.0.0.1:47821\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected immediate 400 for Transfer-Encoding")
        }

        // Body > 8 MiB -> 413
        if case .invalid(let status, _) = HTTPRequest.parse(Data("POST /call HTTP/1.1\r\nHost: 127.0.0.1:47821\r\nContent-Length: 9000000\r\n\r\n".utf8)) {
            XCTAssertEqual(status, 413)
        } else {
            XCTFail("Expected immediate 413 for body > 8 MiB")
        }

        // Headers > 64 KB -> 400
        let bigHeader = "GET /health HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 70_000) + "\r\n\r\n"
        if case .invalid(let status, _) = HTTPRequest.parse(Data(bigHeader.utf8)) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected immediate 400 for headers > 64 KB")
        }
    }

    func testReasonPhrasesAndConstantTimeCompareAndAtomicPrivateWrite() throws {
        XCTAssertEqual(LocalAPIServer.reasonPhrase(for: 403), "Forbidden")
        XCTAssertEqual(LocalAPIServer.reasonPhrase(for: 503), "Service Unavailable")
        XCTAssertTrue(SecureFileIO.constantTimeEquals("Bearer abc123", "Bearer abc123"))
        XCTAssertFalse(SecureFileIO.constantTimeEquals("Bearer abc123", "Bearer abc124"))
        XCTAssertFalse(SecureFileIO.constantTimeEquals("Bearer abc123", "Bearer abc12"))

        let privateDir = tempDir.appendingPathComponent("priv", isDirectory: true)
        let file = privateDir.appendingPathComponent("mcp.json")
        try SecureFileIO.writeAtomicPrivate(Data("{\"ok\":true}".utf8), to: file)

        var dirStat = stat()
        XCTAssertEqual(lstat(privateDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)

        var fileStat = stat()
        XCTAssertEqual(lstat(file.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)

        // Refuses overwriting a symlink target.
        let link = privateDir.appendingPathComponent("symlink.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.path)
        XCTAssertThrowsError(try SecureFileIO.writeAtomicPrivate(Data("x".utf8), to: link))
    }

    // MARK: Live loopback socket tests

    private nonisolated static func sendRawHTTP(port: UInt16, payload: String) throws -> String {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }

        let bytes = Array(payload.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func startTestServer(maxConnections: Int = 64) async throws -> (LocalAPIServer, UInt16, String) {
        let store = AppStore(fileURL: tempDir.appendingPathComponent("store.json"))
        let linear = LinearSync(store: store)
        let agents = AgentMonitor(store: store)
        let router = ToolRouter(store: store, linear: linear, agents: agents)
        let configURL = tempDir.appendingPathComponent("Clawban/mcp.json")
        let server = LocalAPIServer(router: router, configURL: configURL, preferredPort: 0,
                                    maxConcurrentConnections: maxConnections, idleReadTimeout: 5)
        server.start()
        for _ in 0..<50 {
            if server.isRunning, let port = server.port {
                return (server, port, server.bearerTokenForTesting)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("LocalAPIServer did not start in time")
        throw POSIXError(.ETIMEDOUT)
    }

    func testLiveServerEnforcesFramingHostOriginAndAuth() async throws {
        let (server, port, token) = try await startTestServer()
        defer { server.stop() }

        // Valid /health
        let ok = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        }.value
        XCTAssertTrue(ok.hasPrefix("HTTP/1.1 200 OK\r\n"), ok)

        // Negative Content-Length -> immediate 400
        let neg = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "POST /call HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: -1\r\n\r\n")
        }.value
        XCTAssertTrue(neg.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), neg)

        // Duplicate Content-Length -> immediate 400
        let dup = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "POST /call HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}")
        }.value
        XCTAssertTrue(dup.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), dup)

        // Transfer-Encoding -> immediate 400
        let te = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "POST /call HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        }.value
        XCTAssertTrue(te.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), te)

        // Body > 8 MiB -> immediate 413
        let big = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "POST /call HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 9000000\r\n\r\n")
        }.value
        XCTAssertTrue(big.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"), big)

        // Origin header -> 403 Forbidden (including duplicate/empty Origin bypass attempt)
        let origin = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.example\r\nOrigin:\r\nAuthorization: Bearer \(token)\r\n\r\n")
        }.value
        XCTAssertTrue(origin.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), origin)

        // Duplicate Host header -> 400 Bad Request
        let dupHost = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: evil.example:\(port)\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        }.value
        XCTAssertTrue(dupHost.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), dupHost)

        // Bad Host header -> 403 Forbidden
        let badHost = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: evil.example:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        }.value
        XCTAssertTrue(badHost.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), badHost)

        // Wrong token -> 401 Unauthorized
        let unauth = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer wrong\r\n\r\n")
        }.value
        XCTAssertTrue(unauth.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), unauth)
    }

    func testLiveServerConnectionCapReturns503() async throws {
        let (server, port, token) = try await startTestServer(maxConnections: 2)
        defer { server.stop() }

        // Open 2 idle sockets that hold slots without sending a full request.
        func openIdle() -> Int32 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            let partial = Array("GET /health HTTP/1.1\r\n".utf8)
            _ = partial.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            return fd
        }

        let fd1 = openIdle()
        let fd2 = openIdle()
        defer {
            Darwin.close(fd1)
            Darwin.close(fd2)
        }
        try await Task.sleep(for: .milliseconds(80))

        // 3rd connection must get 503 Service Unavailable immediately.
        let overflow = try await Task.detached {
            try Self.sendRawHTTP(port: port, payload: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        }.value
        XCTAssertTrue(overflow.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"), overflow)
    }
}
