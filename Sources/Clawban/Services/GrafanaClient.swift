import Foundation

/// Grafana as a data source for canvases: the URL and a service-account token from Settings (the token is in
/// `Secrets` and never reaches a page or the master). Queries go through Grafana's `/api/ds/query`.
/// Like Studio's canvases, only metrics and ClickHouse datasources are queried: others (logs, SQL databases)
/// can hold sensitive rows.
struct GrafanaClient {
    static let urlKey = "grafanaURL"
    static let keyAccount = "grafana-api-key"
    /// Datasource types a canvas may read.
    static let allowedTypes: Set<String> = ["prometheus", "grafana-clickhouse-datasource", "vertamedia-clickhouse-datasource"]

    struct Datasource: Equatable {
        var uid: String
        var name: String
        var type: String
        var isDefault: Bool
        var allowed: Bool { GrafanaClient.allowedTypes.contains(type) }
    }

    /// A query's answer, shaped for the page: `columns` (first is `time`, in epoch ms, for a time series), `rows`.
    struct Result: Equatable {
        var columns: [String]
        var rows: [[Double?]]
        var isTimeSeries: Bool
        /// Non-numeric tables (ClickHouse text columns) keep their cells as text.
        var textRows: [[String]]?

        var json: [String: Any] {
            var out: [String: Any] = ["columns": columns, "kind": isTimeSeries ? "timeseries" : "table"]
            if let textRows { out["rows"] = textRows } else {
                out["rows"] = rows.map { $0.map { v -> Any in (v.flatMap { $0.isFinite ? $0 : nil }).map { $0 as Any } ?? NSNull() } }
            }
            if isTimeSeries { out["series"] = Array(columns.dropFirst()) }
            return out
        }
    }

    struct GrafanaError: LocalizedError {
        var message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    var baseURL: URL?
    var token: String?
    /// Sends a request; replaced in tests.
    var transport: (URLRequest) async throws -> (Data, Int) = { req in
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func current() -> GrafanaClient {
        let raw = (UserDefaults.standard.string(forKey: urlKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return GrafanaClient(baseURL: normalizedURL(raw), token: Secrets.get(keyAccount))
    }

    static func normalizedURL(_ raw: String) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t.removeLast() }
        guard !t.isEmpty else { return nil }
        if !t.contains("://") { t = "https://" + t }
        guard let url = URL(string: t), url.host != nil, url.scheme == "https" || url.scheme == "http" else { return nil }
        return url
    }

    var isConfigured: Bool { baseURL != nil && !(token ?? "").isEmpty }

    private func request(_ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        guard let baseURL, let token, !token.isEmpty else {
            throw GrafanaError("Grafana isn't set up. Add its URL and a service-account token in Clawban → Settings → Grafana.")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 30)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> Any {
        let (data, status) = try await transport(req)
        guard (200..<300).contains(status) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            switch status {
            case 401, 403: throw GrafanaError("Grafana refused the token (HTTP \(status)). Check the service-account token in Settings.")
            default: throw GrafanaError("Grafana answered HTTP \(status)" + (detail.map { ": \($0)" } ?? "."))
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) ?? [:]
    }

    func datasources() async throws -> [Datasource] {
        let json = try await send(request("api/datasources"))
        return (json as? [[String: Any]] ?? []).compactMap { d in
            guard let uid = d["uid"] as? String, let name = d["name"] as? String else { return nil }
            return Datasource(uid: uid, name: name, type: d["type"] as? String ?? "", isDefault: d["isDefault"] as? Bool ?? false)
        }
    }

    /// The service account's org, as a connection check.
    func check() async throws -> String {
        let json = try await send(request("api/org")) as? [String: Any]
        return json?["name"] as? String ?? "Grafana"
    }

    /// Resolve a datasource by uid or name, and refuse types a canvas may not read.
    func resolve(_ ref: String) async throws -> Datasource {
        let all = try await datasources()
        guard let ds = all.first(where: { $0.uid == ref }) ?? all.first(where: { $0.name.caseInsensitiveCompare(ref) == .orderedSame }) else {
            throw GrafanaError("No Grafana datasource \"\(ref)\". Available: \(all.filter(\.allowed).map(\.name).joined(separator: ", ")).")
        }
        guard ds.allowed else {
            throw GrafanaError("Datasource \"\(ds.name)\" is a \(ds.type) datasource. Canvases may only read Prometheus and ClickHouse.")
        }
        return ds
    }

    static func rangeSeconds(_ range: String) -> Int {
        let t = range.trimmingCharacters(in: .whitespaces).lowercased()
        guard let unit = t.last, let n = Int(t.dropLast()), n > 0 else { return 3600 }
        let mult = ["m": 60, "h": 3600, "d": 86400, "w": 604800][String(unit)] ?? 3600
        return min(n * mult, 90 * 86400)
    }

    func run(_ q: CanvasQuery, range: String, now: Date = .now) async throws -> Result {
        let ds = try await resolve(q.datasource)
        let secs = Self.rangeSeconds(range)
        let to = Int(now.timeIntervalSince1970 * 1000), from = to - secs * 1000
        var query: [String: Any] = ["refId": "A", "datasource": ["uid": ds.uid, "type": ds.type],
                                    "intervalMs": max(15_000, secs * 1000 / 120), "maxDataPoints": 240]
        if ds.type == "prometheus" {
            guard let expr = q.expr, !expr.isEmpty else { throw GrafanaError("A Prometheus query needs `expr`.") }
            query["expr"] = expr
            query["range"] = true
            query["instant"] = false
        } else {
            guard let sql = q.sql, !sql.isEmpty else { throw GrafanaError("A ClickHouse query needs `sql`.") }
            query["rawSql"] = sql
            query["format"] = 1          // time series; the plugin falls back to a table without a time column
            query["queryType"] = "timeseries"
        }
        let json = try await send(request("api/ds/query", body: ["queries": [query], "from": String(from), "to": String(to)]))
        return try Self.shape(json, legend: q.legend)
    }

    /// Grafana's data frames into one table: time series merged on their timestamps, a column per series.
    static func shape(_ json: Any, legend: String?) throws -> Result {
        guard let results = (json as? [String: Any])?["results"] as? [String: Any],
              let a = results["A"] as? [String: Any] else { throw GrafanaError("Grafana returned no results.") }
        if let err = a["error"] as? String { throw GrafanaError(err) }
        let frames = a["frames"] as? [[String: Any]] ?? []
        var times: [Double] = []
        var columns: [String: [Double: Double]] = [:]
        var order: [String] = []
        var table: Result?
        for frame in frames {
            let fields = (frame["schema"] as? [String: Any])?["fields"] as? [[String: Any]] ?? []
            let values = (frame["data"] as? [String: Any])?["values"] as? [[Any]] ?? []
            guard fields.count == values.count, !fields.isEmpty else { continue }
            if let ti = fields.firstIndex(where: { $0["type"] as? String == "time" }) {
                let ts = values[ti].map { ($0 as? NSNumber)?.doubleValue ?? 0 }
                for (i, f) in fields.enumerated() where i != ti && f["type"] as? String == "number" {
                    let labels = f["labels"] as? [String: String] ?? [:]
                    let name = seriesName(legend: legend, labels: labels, field: f["name"] as? String ?? "value",
                                          taken: order)
                    order.append(name)
                    for (j, v) in values[i].enumerated() where j < ts.count {
                        guard let n = v as? NSNumber else { continue }
                        columns[name, default: [:]][ts[j]] = n.doubleValue
                        times.append(ts[j])
                    }
                }
            } else {
                // A plain table: keep every cell as text.
                let names = fields.map { $0["name"] as? String ?? "" }
                let count = values.map(\.count).max() ?? 0
                let rows = (0..<count).map { r in values.map { col in r < col.count ? Self.cell(col[r]) : "" } }
                table = Result(columns: names, rows: [], isTimeSeries: false, textRows: rows)
                break
            }
        }
        if let table { return table }
        let uniq = Array(Set(times)).sorted()
        let rows = Array(uniq.prefix(5000)).map { t -> [Double?] in [t] + order.map { columns[$0]?[t] } }
        return Result(columns: ["time"] + order, rows: rows, isTimeSeries: true, textRows: nil)
    }

    private static func cell(_ v: Any) -> String {
        if let n = v as? NSNumber { return n.stringValue }
        if let s = v as? String { return s }
        return v is NSNull ? "" : "\(v)"
    }

    static func seriesName(legend: String?, labels: [String: String], field: String, taken: [String]) -> String {
        var name: String
        if let legend, !legend.isEmpty {
            name = legend
            for (k, v) in labels { name = name.replacingOccurrences(of: "{{\(k)}}", with: v) }
        } else if labels.isEmpty {
            name = field
        } else {
            name = labels.sorted { $0.key < $1.key }.map(\.value).joined(separator: " ")
        }
        return taken.contains(name) ? name + " (\(taken.filter { $0.hasPrefix(name) }.count + 1))" : name
    }
}
