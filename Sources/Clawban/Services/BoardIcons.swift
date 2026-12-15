import AppKit
import Darwin
import Foundation
import Network
import Security

/// An icon image that has been read or downloaded and checked, but not written to disk yet.
struct IconImage: Equatable {
    var data: Data
    /// png, jpg, gif or webp, from the file's magic bytes.
    var ext: String
}

/// Board icon images: validation, downloads, and the files in `AppStore.iconsDirectory`.
enum BoardIcons {
    static let maxBytes = 5 * 1024 * 1024
    static let downloadTimeout: TimeInterval = 15

    struct Failure: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    // MARK: Emoji

    /// The first grapheme of `text` if it is an emoji, else nil. Plain ASCII (letters, digits, `#`) isn't.
    static func emoji(from text: String) -> String? {
        guard let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first else { return nil }
        let isEmoji = first.unicodeScalars.contains { $0.value > 0x7F && $0.properties.isEmoji }
        return isEmoji ? String(first) : nil
    }

    // MARK: Validation

    /// The image type from the first bytes: png, jpg, gif or webp.
    static func sniffType(_ data: Data) -> String? {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if b.starts(with: Array("GIF8".utf8)) { return "gif" }
        if b.count >= 12, b.starts(with: Array("RIFF".utf8)), Array(b[8..<12]) == Array("WEBP".utf8) { return "webp" }
        return nil
    }

    static func validate(_ data: Data) throws -> IconImage {
        guard !data.isEmpty else { throw Failure("The image is empty.") }
        guard data.count <= maxBytes else { throw Failure("The image is over 5 MB.") }
        guard let ext = sniffType(data) else { throw Failure("That isn't a PNG, JPEG, GIF or WebP image.") }
        guard NSImage(data: data) != nil else { throw Failure("The \(ext.uppercased()) image couldn't be decoded.") }
        return IconImage(data: data, ext: ext)
    }

    /// Read and check a local image file.
    static func load(fileURL: URL) throws -> IconImage {
        let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true else { throw Failure("No image file at \(fileURL.path).") }
        if let size = values?.fileSize, size > maxBytes { throw Failure("The image is over 5 MB.") }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            throw Failure("Couldn't read \(fileURL.path): \(error.localizedDescription)")
        }
        return try validate(data)
    }

    /// An https URL from user or agent input, else an error.
    /// Rejects non-https schemes, embedded credentials (`user:pass@`), non-443 ports, and empty hosts.
    static func httpsURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            throw Failure("The image URL must start with https://.")
        }
        if url.user != nil || url.password != nil {
            throw Failure("Image URLs with credentials are not allowed.")
        }
        if let port = url.port, port != 443 {
            throw Failure("Image URLs must use port 443.")
        }
        return url
    }

    // MARK: SSRF / IP validation (eliminates DNS rebinding via single resolve + direct IP NWConnection)

    /// Returns `true` ONLY for globally routable public IPv4 or IPv6 addresses.
    /// Blocks all reserved IPv4 (`0/8`, `10/8`, `100.64/10`, `127/8`, `169.254/16`, `172.16/12`, `192.0.0/24`,
    /// `192.0.2/24`, `192.168/16`, `198.18/15`, `198.51.100/24`, `203.0.113/24`, `224/4`, `240/4`) and reserved
    /// IPv6 (`::/128`, `::1`, `::ffff:0:0/96`, `64:ff9b::/96`, `64:ff9b:1::/48`, `100::/64`, `2001:db8::/32`,
    /// `fc00::/7`, `fe80::/10`, `fec0::/10`, `ff00::/8`).
    static func isPublicIP(_ rawAddress: String) -> Bool {
        let stripped = rawAddress.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\r\n"))
        // Reject scoped IPv6 zone indices (e.g. fe80::1%en0).
        guard !stripped.isEmpty, !stripped.contains("%") else { return false }

        var v4 = in_addr()
        if inet_pton(AF_INET, stripped, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            return isPublicIPv4(ip)
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, stripped, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            return isPublicIPv6(bytes)
        }
        return false
    }

    private static func isPublicIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF
        if a == 0 { return false }                             // 0.0.0.0/8
        if a == 10 { return false }                            // 10.0.0.0/8
        if a == 100 && (b & 0xC0) == 64 { return false }       // 100.64.0.0/10 (CGNAT)
        if a == 127 { return false }                           // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return false }               // 169.254.0.0/16 (link-local / IMDS)
        if a == 172 && (b >= 16 && b <= 31) { return false }   // 172.16.0.0/12
        if a == 192 && b == 0 && c == 0 { return false }       // 192.0.0.0/24
        if a == 192 && b == 0 && c == 2 { return false }       // 192.0.2.0/24
        if a == 192 && b == 168 { return false }               // 192.168.0.0/16
        if a == 198 && (b == 18 || b == 19) { return false }   // 198.18.0.0/15
        if a == 198 && b == 51 && c == 100 { return false }    // 198.51.100.0/24
        if a == 203 && b == 0 && c == 113 { return false }     // 203.0.113.0/24
        if a >= 224 { return false }                           // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return true
    }

    private static func isPublicIPv6(_ b: [UInt8]) -> Bool {
        // ::/128 (unspecified) and ::1/128 (loopback)
        let first15Zero = b[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (b[15] == 0 || b[15] == 1) { return false }
        // ::ffff:0:0/96 (IPv4-mapped) and ::ffff:0:0:0/96 (IPv4-translated) — blocked unconditionally
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF { return false }
        if b[0..<8].allSatisfy({ $0 == 0 }) && b[8] == 0xFF && b[9] == 0xFF && b[10] == 0 && b[11] == 0 { return false }
        // ::/96 (deprecated IPv4-compatible)
        if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
        // 64:ff9b::/96 and 64:ff9b:1::/48 (NAT64)
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B {
            if b[4..<12].allSatisfy({ $0 == 0 }) { return false }
            if b[4] == 0x00 && b[5] == 0x01 { return false }
        }
        // 100::/64 (discard)
        if b[0] == 0x01 && b[1] == 0x00 && b[2..<8].allSatisfy({ $0 == 0 }) { return false }
        // 2001::/32 (Teredo) and 2001:db8::/32 (documentation)
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00 { return false }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8 { return false }
        // 2002::/16 (6to4 embedding IPv4)
        if b[0] == 0x20 && b[1] == 0x02 { return false }
        // fc00::/7 (unique local)
        if (b[0] & 0xFE) == 0xFC { return false }
        // fe80::/10 (link-local) and fec0::/10 (site-local)
        if b[0] == 0xFE && ((b[1] & 0xC0) == 0x80 || (b[1] & 0xC0) == 0xC0) { return false }
        // ff00::/8 (multicast)
        if b[0] == 0xFF { return false }
        return true
    }

    /// Resolves `host` once via `getaddrinfo` and returns numeric IP strings.
    static func resolveAddresses(for host: String) throws -> [String] {
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(stripped, "443", &hints, &res)
        guard status == 0, let first = res else {
            throw Failure("Couldn't resolve host \(host).")
        }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let node = cur {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(node.pointee.ai_addr, node.pointee.ai_addrlen, &buf, socklen_t(buf.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let addr = String(cString: buf)
                if !out.contains(addr) { out.append(addr) }
            }
            cur = node.pointee.ai_next
        }
        return out
    }

    /// Validates URL, resolves DNS once, checks EVERY resolved IP against reserved ranges, and returns `(host, ip)`.
    static func resolveValidatedEndpoint(
        _ url: URL,
        resolver: (_ host: String) throws -> [String] = resolveAddresses(for:)
    ) throws -> (host: String, ip: String) {
        let checked = try httpsURL(url.absoluteString)
        guard let host = checked.host, !host.isEmpty else {
            throw Failure("The image URL is missing a host.")
        }
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Direct IP literals skip DNS and are validated immediately.
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, stripped, &v4) == 1 || inet_pton(AF_INET6, stripped, &v6) == 1 {
            guard isPublicIP(stripped) else {
                throw Failure("Refused image URL pointing to private or reserved IP address (\(stripped)).")
            }
            return (host: stripped, ip: stripped)
        }
        let addresses = try resolver(stripped)
        guard !addresses.isEmpty else {
            throw Failure("Couldn't resolve any IP address for \(stripped).")
        }
        for addr in addresses {
            guard isPublicIP(addr) else {
                throw Failure("Refused image URL resolving to private or reserved IP address (\(addr)).")
            }
        }
        return (host: stripped, ip: addresses[0])
    }

    /// Parses an HTTP/1.1 response returned over the direct TLS connection. Rejects redirects (3xx), non-2xx, and > maxBytes.
    static func parseHTTPResponse(_ raw: Data, maxBytes: Int = BoardIcons.maxBytes) throws -> Data {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = raw.range(of: sep) else {
            throw Failure("Incomplete HTTP response while downloading the image.")
        }
        let head = String(decoding: raw[raw.startIndex..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw Failure("Malformed HTTP response.")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else {
            throw Failure("Malformed HTTP status line.")
        }
        if (300..<400).contains(code) {
            throw Failure("Image URL redirects are not allowed (HTTP \(code)).")
        }
        guard (200..<300).contains(code) else {
            throw Failure("Downloading the image failed (HTTP \(code)).")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        var expectedLength: Int?
        if let clRaw = headers["content-length"] {
            guard !clRaw.isEmpty, clRaw.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let cl = Int(clRaw), cl >= 0 else {
                throw Failure("Malformed Content-Length header while downloading the image.")
            }
            guard cl <= maxBytes else {
                throw Failure("The image is over 5 MB.")
            }
            expectedLength = cl
        }

        let rawBody = Data(raw[range.upperBound...])
        if isChunked {
            return try decodeChunked(rawBody, maxBytes: maxBytes)
        }
        if let cl = expectedLength {
            guard rawBody.count >= cl else {
                throw Failure("Truncated HTTP body while downloading the image.")
            }
            return Data(rawBody.prefix(cl))
        }
        guard rawBody.count <= maxBytes else {
            throw Failure("The image is over 5 MB.")
        }
        return rawBody
    }

    private static func decodeChunked(_ data: Data, maxBytes: Int) throws -> Data {
        var out = Data()
        var idx = data.startIndex
        let crlf = Data("\r\n".utf8)
        var sawTerminator = false
        while idx < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else {
                throw Failure("Malformed chunked HTTP body.")
            }
            let sizeStr = String(decoding: data[idx..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !sizeStr.isEmpty, sizeStr.count <= 8,
                  let chunkLen = Int(sizeStr, radix: 16), chunkLen >= 0 else {
                throw Failure("Malformed chunk size in HTTP body.")
            }
            idx = lineEnd.upperBound
            if chunkLen == 0 {
                sawTerminator = true
                break
            }
            // Overflow-safe bounds checks against remaining output budget and input bytes.
            guard chunkLen <= maxBytes - out.count else {
                throw Failure("The image is over 5 MB.")
            }
            guard chunkLen <= data.endIndex - idx else {
                throw Failure("Truncated chunked HTTP body.")
            }
            out.append(data[idx..<(idx + chunkLen)])
            idx += chunkLen
            guard data.endIndex - idx >= 2, data[idx..<(idx + 2)] == crlf else {
                throw Failure("Malformed chunk delimiter in HTTP body.")
            }
            idx += 2
        }
        guard sawTerminator else {
            throw Failure("Truncated chunked HTTP body (missing 0 terminator).")
        }
        return out
    }

    /// Download an https image directly from its once-resolved validated public IP over TLS+SNI (port 443 only,
    /// no redirects, no proxies, stopping past 5 MB).
    static func download(
        _ url: URL,
        resolver: @escaping @Sendable (_ host: String) throws -> [String] = resolveAddresses(for:)
    ) async throws -> IconImage {
        let checked = try httpsURL(url.absoluteString)
        let endpoint = try await Task.detached {
            try resolveValidatedEndpoint(checked, resolver: resolver)
        }.value

        let requestTarget: String = {
            var comps = URLComponents(url: checked, resolvingAgainstBaseURL: false)
            comps?.scheme = nil
            comps?.user = nil
            comps?.password = nil
            comps?.host = nil
            comps?.port = nil
            comps?.fragment = nil
            let path = comps?.percentEncodedPath ?? ""
            let query = comps?.percentEncodedQuery.map { "?\($0)" } ?? ""
            return (path.isEmpty ? "/" : path) + query
        }()

        let rawResponse = try await fetchDirectHTTPS(host: endpoint.host, ip: endpoint.ip, target: requestTarget)
        let body = try parseHTTPResponse(rawResponse, maxBytes: maxBytes)
        return try validate(body)
    }

    private static func fetchDirectHTTPS(host: String, ip: String, target: String) async throws -> Data {
        let tlsOptions = NWProtocolTLS.Options()
        // Per RFC 6066, skip TLS SNI for literal IP addresses; set SNI for DNS hostnames.
        var v4 = in_addr()
        var v6 = in6_addr()
        let isIPLiteral = inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
        if !isIPLiteral {
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)
        }
        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.preferNoProxies = true
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: 443)!, using: params)

        let hostHeader = host.contains(":") ? "[\(host)]" : host
        let requestString = "GET \(target) HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "Accept: image/png,image/jpeg,image/gif,image/webp,image/*;q=0.8\r\n"
            + "User-Agent: Clawban\r\n"
            + "Connection: close\r\n\r\n"
        let requestData = Data(requestString.utf8)
        let wireCap = maxBytes + 64 * 1024

        return try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "clawban.icon.download")
            final class State: @unchecked Sendable {
                var finished = false
                var buffer = Data()
                var timeoutItem: DispatchWorkItem?
            }
            let state = State()

            func finish(_ result: Result<Data, Error>) {
                guard !state.finished else { return }
                state.finished = true
                state.timeoutItem?.cancel()
                state.timeoutItem = nil
                conn.cancel()
                continuation.resume(with: result)
            }

            let timeout = DispatchWorkItem {
                finish(.failure(Failure("Downloading the image timed out after \(Int(downloadTimeout))s.")))
            }
            state.timeoutItem = timeout
            queue.asyncAfter(deadline: .now() + downloadTimeout, execute: timeout)

            func receiveNext() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        state.buffer.append(data)
                        if state.buffer.count > wireCap {
                            finish(.failure(Failure("The image is over 5 MB.")))
                            return
                        }
                    }
                    if isComplete {
                        finish(.success(state.buffer))
                    } else if let error {
                        finish(.failure(Failure("Downloading the image failed: \(error.localizedDescription)")))
                    } else {
                        receiveNext()
                    }
                }
            }

            conn.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    conn.send(content: requestData, completion: .contentProcessed { error in
                        if let error {
                            finish(.failure(Failure("Downloading the image failed: \(error.localizedDescription)")))
                            return
                        }
                        receiveNext()
                    })
                case .failed(let error):
                    finish(.failure(Failure("Downloading the image failed: \(error.localizedDescription)")))
                case .waiting(let error):
                    finish(.failure(Failure("Couldn't connect to \(host): \(error.localizedDescription)")))
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    // MARK: Files

    /// Write the image as `<boardID>-<random6>.<ext>` and return the file name.
    static func write(_ image: IconImage, boardID: UUID, to directory: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let random = String((0..<6).map { _ in alphabet.randomElement()! })
        let name = "\(boardID.uuidString)-\(random).\(image.ext)"
        try image.data.write(to: directory.appendingPathComponent(name), options: .atomic)
        return name
    }

    /// The file for a stored name. Only the last path component is used, so names can't leave the folder.
    static func fileURL(_ fileName: String, in directory: URL) -> URL {
        directory.appendingPathComponent((fileName as NSString).lastPathComponent)
    }

    static func remove(fileName: String, in directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(fileName, in: directory))
        Task { @MainActor in BoardIconCache.shared.forget(fileName) }
    }
}

/// Decoded icon images, keyed by file name (names are unique per write, so entries never go stale).
@MainActor
final class BoardIconCache {
    static let shared = BoardIconCache()
    private let images = NSCache<NSString, NSImage>()
    private let thumbnails = NSCache<NSString, NSImage>()

    func image(_ fileName: String, in directory: URL) -> NSImage? {
        if let hit = images.object(forKey: fileName as NSString) { return hit }
        guard let img = NSImage(contentsOf: BoardIcons.fileURL(fileName, in: directory)) else { return nil }
        images.setObject(img, forKey: fileName as NSString)
        return img
    }

    /// A static, resized copy (first frame for GIFs), for menus that can't host an NSImageView.
    func thumbnail(_ fileName: String, in directory: URL, size: CGFloat) -> NSImage? {
        let key = "\(fileName)@\(size)" as NSString
        if let hit = thumbnails.object(forKey: key) { return hit }
        guard let src = image(fileName, in: directory) else { return nil }
        let thumb = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let s = src.size
            let scale = min(rect.width / max(s.width, 1), rect.height / max(s.height, 1))
            let w = s.width * scale, h = s.height * scale
            src.draw(in: NSRect(x: (rect.width - w) / 2, y: (rect.height - h) / 2, width: w, height: h))
            return true
        }
        thumbnails.setObject(thumb, forKey: key)
        return thumb
    }

    func forget(_ fileName: String) {
        images.removeObject(forKey: fileName as NSString)
    }
}
