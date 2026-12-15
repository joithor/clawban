import Foundation

/// Turns a small structured spec into a napkin-sketch HTML page: hand-wobbled boxes and arrows, the system font,
/// sticky notes. The mate and the minion describe *what* to draw (nodes, edges, columns, steps) and never write
/// markup, so a drawing is a few lines of JSON, not a page of HTML. Pure functions; no network, no script.
///
/// Spec: `{title?, subtitle?, blocks: [Block]}` where a block is one of
/// - `{type:"flow", caption?, nodes:[{id, label, note?, tone?}], edges:[{from, to, label?, dashed?}]}`
/// - `{type:"compare", columns:[{title, points:[String], verdict?, tone?}]}`
/// - `{type:"steps", items:[{label, status?: todo|doing|done|blocked, note?}]}`
/// - `{type:"note", text, tone?}`
/// Tones: good, warn, bad, ask (default is plain).
enum SketchRenderer {
    struct SpecError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
        init(_ m: String) { message = m }
    }

    static let maxBlocks = 8
    static let maxNodes = 24

    /// The HTML for a spec (body markup with its own <style>; Clawban's theme wraps it).
    static func html(_ spec: [String: Any]) throws -> String {
        guard let blocks = spec["blocks"] as? [[String: Any]], !blocks.isEmpty else {
            throw SpecError("The sketch needs `blocks`: a list of {type: flow|compare|steps|note, …}.")
        }
        var out = "<style>\(css)</style><div class=\"nk\">"
        if let t = clean(spec["title"]) { out += "<h1 class=\"nk-title\">\(esc(t))</h1>" }
        if let s = clean(spec["subtitle"]) { out += "<p class=\"nk-sub\">\(esc(s))</p>" }
        for b in blocks.prefix(maxBlocks) {
            switch (b["type"] as? String)?.lowercased() {
            case "flow": out += try flow(b)
            case "compare": out += try compare(b)
            case "steps": out += try steps(b)
            case "note": out += note(b)
            default: throw SpecError("Unknown block type \"\((b["type"] as? String) ?? "")\". Use flow, compare, steps or note.")
            }
        }
        return out + "</div>"
    }

    // MARK: Flow

    private struct Node { var id: String; var label: [String]; var note: [String]; var tone: String?
        var level = 0; var x = 0.0; var y = 0.0
        var h: Double { 22 + 18 * Double(label.count) + (note.isEmpty ? 0 : 15 * Double(note.count) + 4) } }

    private static let nodeW = 190.0, gapX = 96.0, gapY = 28.0, pad = 18.0

    private static func flow(_ b: [String: Any]) throws -> String {
        guard let raw = b["nodes"] as? [[String: Any]], !raw.isEmpty else { throw SpecError("A flow needs `nodes`: [{id, label}].") }
        var nodes: [Node] = []
        for n in raw.prefix(maxNodes) {
            guard let id = clean(n["id"]) ?? clean(n["label"]) else { continue }
            guard !nodes.contains(where: { $0.id == id }) else { continue }
            nodes.append(Node(id: id, label: wrap(clean(n["label"]) ?? id, 21, 3), note: wrap(clean(n["note"]) ?? "", 27, 2),
                              tone: tone(n["tone"])))
        }
        let index = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        var edges: [(Int, Int, String?, Bool)] = []
        for e in (b["edges"] as? [[String: Any]]) ?? [] {
            guard let f = clean(e["from"]).flatMap({ index[$0] }), let t = clean(e["to"]).flatMap({ index[$0] }), f != t else { continue }
            edges.append((f, t, clean(e["label"]), (e["dashed"] as? Bool) ?? false))
        }
        // Levels: longest path from the sources; the pass cap keeps a cycle from looping.
        for _ in 0..<nodes.count {
            var moved = false
            for (f, t, _, _) in edges where nodes[t].level <= nodes[f].level && nodes[f].level < nodes.count {
                nodes[t].level = nodes[f].level + 1; moved = true
            }
            if !moved { break }
        }
        let levels = (nodes.map(\.level).max() ?? 0) + 1
        var colHeights = [Double](repeating: 0, count: levels)
        for n in nodes { colHeights[n.level] += n.h + gapY }
        let tallest = (colHeights.max() ?? 0) - gapY
        var cursor = [Double](repeating: 0, count: levels)
        for i in nodes.indices {
            let l = nodes[i].level
            let colH = colHeights[l] - gapY
            if cursor[l] == 0 { cursor[l] = pad + (tallest - colH) / 2 + 6 }
            nodes[i].x = pad + Double(l) * (nodeW + gapX)
            nodes[i].y = cursor[l]
            cursor[l] += nodes[i].h + gapY
        }
        let width = pad * 2 + Double(levels) * nodeW + Double(levels - 1) * gapX
        let height = tallest + pad * 2 + 12

        var shapes = "", labels = "", arrows = "", arrowLabels = ""
        for n in nodes {
            let c = toneColor(n.tone)
            shapes += "<path d=\"\(box(n.x, n.y, nodeW, n.h))\" fill=\"\(c.fill)\" stroke=\"\(c.stroke)\" stroke-width=\"2\" stroke-linejoin=\"round\"/>"
            var ty = n.y + 26
            for l in n.label { labels += "<text x=\"\(f(n.x + nodeW / 2))\" y=\"\(f(ty))\" class=\"lbl\">\(esc(l))</text>"; ty += 18 }
            ty += 1
            for l in n.note { labels += "<text x=\"\(f(n.x + nodeW / 2))\" y=\"\(f(ty))\" class=\"nt\">\(esc(l))</text>"; ty += 15 }
        }
        for (fi, ti, label, dashed) in edges {
            let a = nodes[fi], t = nodes[ti]
            let p0: (Double, Double), p3: (Double, Double), c1: (Double, Double), c2: (Double, Double)
            if t.level > a.level {
                p0 = (a.x + nodeW, a.y + a.h / 2); p3 = (t.x - 4, t.y + t.h / 2)
                c1 = (p0.0 + gapX / 2, p0.1); c2 = (p3.0 - gapX / 2, p3.1)
            } else if t.level == a.level {
                let down = t.y > a.y
                p0 = (a.x + nodeW / 2, down ? a.y + a.h : a.y); p3 = (t.x + nodeW / 2, down ? t.y - 4 : t.y + t.h + 4)
                c1 = (p0.0, p0.1 + (down ? 14 : -14)); c2 = (p3.0, p3.1 + (down ? -14 : 14))
            } else {   // back edge: loop over the top
                p0 = (a.x + nodeW / 2, a.y); p3 = (t.x + nodeW / 2, t.y - 4)
                c1 = (p0.0, min(p0.1, p3.1) - 46); c2 = (p3.0, min(p0.1, p3.1) - 46)
            }
            arrows += "<path d=\"M\(f(p0.0)) \(f(p0.1)) C\(f(c1.0)) \(f(c1.1)) \(f(c2.0)) \(f(c2.1)) \(f(p3.0)) \(f(p3.1))\" "
                + "fill=\"none\" stroke=\"var(--dim, #cfcabb)\" stroke-width=\"2\" stroke-linecap=\"round\"\(dashed ? " stroke-dasharray=\"7 6\"" : "") marker-end=\"url(#nk-arrow)\"/>"
            if let label {
                let mx = 0.125 * p0.0 + 0.375 * c1.0 + 0.375 * c2.0 + 0.125 * p3.0
                let my = 0.125 * p0.1 + 0.375 * c1.1 + 0.375 * c2.1 + 0.125 * p3.1
                arrowLabels += "<text x=\"\(f(mx))\" y=\"\(f(my - 6))\" class=\"el\">\(esc(label))</text>"
            }
        }
        var out = "<figure class=\"nk-fig\">"
        out += "<svg viewBox=\"0 0 \(f(width)) \(f(height))\" width=\"\(f(width))\" style=\"max-width:100%;height:auto\" xmlns=\"http://www.w3.org/2000/svg\">"
        out += "<defs><filter id=\"nk-rough\" x=\"-5%\" y=\"-5%\" width=\"110%\" height=\"110%\"><feTurbulence type=\"fractalNoise\" baseFrequency=\"0.03\" numOctaves=\"2\" seed=\"4\" result=\"n\"/>"
        out += "<feDisplacementMap in=\"SourceGraphic\" in2=\"n\" scale=\"3.2\"/></filter>"
        out += "<marker id=\"nk-arrow\" viewBox=\"0 0 10 10\" refX=\"8\" refY=\"5\" markerWidth=\"8\" markerHeight=\"8\" orient=\"auto-start-reverse\">"
        out += "<path d=\"M1 1 L9 5 L1 9\" fill=\"none\" stroke=\"var(--dim, #cfcabb)\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></marker></defs>"
        out += "<g filter=\"url(#nk-rough)\">\(shapes)\(arrows)</g>\(labels)\(arrowLabels)</svg>"
        if let cap = clean(b["caption"]) { out += "<figcaption>\(esc(cap))</figcaption>" }
        return out + "</figure>"
    }

    /// A slightly off-true rectangle outline, so it reads as drawn by hand (the filter wobbles it further).
    private static func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> String {
        let r = 9.0
        return "M\(f(x + r)) \(f(y + 1)) L\(f(x + w - r)) \(f(y)) Q\(f(x + w)) \(f(y)) \(f(x + w)) \(f(y + r)) "
            + "L\(f(x + w - 1)) \(f(y + h - r)) Q\(f(x + w)) \(f(y + h)) \(f(x + w - r)) \(f(y + h)) "
            + "L\(f(x + r)) \(f(y + h - 1)) Q\(f(x)) \(f(y + h)) \(f(x)) \(f(y + h - r)) "
            + "L\(f(x + 1)) \(f(y + r)) Q\(f(x)) \(f(y)) \(f(x + r)) \(f(y + 1)) Z"
    }

    // MARK: Other blocks

    private static func compare(_ b: [String: Any]) throws -> String {
        guard let cols = b["columns"] as? [[String: Any]], !cols.isEmpty else { throw SpecError("A compare needs `columns`: [{title, points}].") }
        var out = "<div class=\"nk-cols\">"
        for c in cols.prefix(4) {
            out += "<div class=\"nk-card \(toneClass(c["tone"]))\">"
            if let t = clean(c["title"]) { out += "<h2>\(esc(t))</h2>" }
            let pts = ((c["points"] as? [Any]) ?? []).compactMap(clean).prefix(6)
            if !pts.isEmpty { out += "<ul>" + pts.map { "<li>\(esc($0))</li>" }.joined() + "</ul>" }
            if let v = clean(c["verdict"]) { out += "<p class=\"nk-verdict\">\(esc(v))</p>" }
            out += "</div>"
        }
        return out + "</div>"
    }

    private static func steps(_ b: [String: Any]) throws -> String {
        guard let items = b["items"] as? [[String: Any]], !items.isEmpty else { throw SpecError("Steps needs `items`: [{label, status?}].") }
        var out = "<ol class=\"nk-steps\">"
        for it in items.prefix(14) {
            guard let label = clean(it["label"]) else { continue }
            let status = (clean(it["status"]) ?? "todo").lowercased()
            let mark = ["done": "✓", "doing": "…", "blocked": "✗"][status] ?? " "
            out += "<li class=\"st-\(["done", "doing", "blocked"].contains(status) ? status : "todo")\"><span class=\"nk-box\">\(mark)</span>"
                + "<span>\(esc(label))\(clean(it["note"]).map { "<small>\(esc($0))</small>" } ?? "")</span></li>"
        }
        return out + "</ol>"
    }

    private static func note(_ b: [String: Any]) -> String {
        guard let t = clean(b["text"]) else { return "" }
        return "<p class=\"nk-sticky \(toneClass(b["tone"]))\">\(esc(t))</p>"
    }

    // MARK: Helpers

    private static func clean(_ v: Any?) -> String? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return String(s.prefix(240))
    }

    private static func tone(_ v: Any?) -> String? {
        guard let s = clean(v)?.lowercased(), ["good", "warn", "bad", "ask"].contains(s) else { return nil }
        return s
    }

    private static func toneClass(_ v: Any?) -> String { tone(v).map { "t-\($0)" } ?? "" }

    private static func toneColor(_ t: String?) -> (stroke: String, fill: String) {
        switch t {
        case "good": return ("#4DCC85", "rgba(77,204,133,.12)")
        case "warn": return ("#FAB838", "rgba(250,184,56,.12)")
        case "bad": return ("#F56161", "rgba(245,97,97,.12)")
        case "ask": return ("#B37AFA", "rgba(179,122,250,.14)")
        default: return ("var(--text, #e8e4d6)", "var(--subtle, rgba(255,255,255,.04))")
        }
    }

    /// Word-wraps to at most `lines` lines of `width` characters; the last line is cut with an ellipsis.
    static func wrap(_ s: String, _ width: Int, _ lines: Int) -> [String] {
        var out: [String] = [], cur = ""
        for w in s.split(whereSeparator: \.isWhitespace).map(String.init) {
            if cur.isEmpty { cur = w } else if cur.count + 1 + w.count <= width { cur += " " + w } else { out.append(cur); cur = w }
        }
        if !cur.isEmpty { out.append(cur) }
        if out.count > lines {
            out = Array(out.prefix(lines))
            out[lines - 1] = String(out[lines - 1].prefix(max(1, width - 1))) + "…"
        }
        return out.map { $0.count > width + 4 ? String($0.prefix(width + 3)) + "…" : $0 }
    }

    private static func f(_ d: Double) -> String { String(format: "%.1f", d) }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The shapes keep the hand-drawn wobble; the text is the system font, so it reads easily.
    private static let css = #"""
    .nk{--sk:var(--font,-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif);font:14.5px/1.5 var(--sk);color:var(--text,#e8e4d6);max-width:900px;margin:0 auto}
    .nk .nk-title{font:600 22px/1.25 var(--sk);margin:0 0 2px}
    .nk .nk-sub{font:14.5px/1.4 var(--sk);color:var(--dim,rgba(232,228,214,.62));margin:0 0 14px}
    .nk-fig{margin:10px 0 18px;overflow-x:auto}.nk-fig figcaption{font:13px/1.4 var(--sk);color:var(--dim,rgba(232,228,214,.62));margin-top:2px}
    .nk-fig text{font-family:var(--sk);text-anchor:middle;fill:var(--text,#f1eee2)}.nk-fig .lbl{font-size:14.5px;font-weight:600}
    .nk-fig .nt{font-size:12.5px;fill:var(--dim,rgba(241,238,226,.62))}.nk-fig .el{font-size:12.5px;font-weight:500;fill:var(--amber,#e6c46a);paint-order:stroke;stroke:var(--bg,#0F0F12);stroke-width:4px}
    .nk-cols{display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));margin:10px 0 18px}
    .nk-card{border:2px solid var(--text,#e8e4d6);border-radius:255px 18px 225px 18px/18px 225px 18px 255px;padding:12px 16px 14px;background:var(--subtle,rgba(255,255,255,.035))}
    .nk-card h2{font:600 16px/1.3 var(--sk);margin:0 0 6px}.nk-card ul{margin:0;padding-left:18px;font-size:14px;line-height:1.5}
    .nk-card .nk-verdict{margin:10px 0 0;font:600 14px/1.4 var(--sk);color:var(--amber,#e6c46a)}
    .nk-steps{list-style:none;margin:10px 0 18px;padding:0;font-size:14.5px}.nk-steps li{display:flex;gap:10px;align-items:flex-start;padding:3px 0}
    .nk-steps small{display:block;font-size:12.5px;color:var(--dim,rgba(232,228,214,.55))}
    .nk-box{flex:none;width:18px;height:18px;margin-top:1px;border:2px solid var(--text,#e8e4d6);border-radius:5px 3px 6px 3px;text-align:center;font-size:12px;line-height:18px;font-weight:700}
    .st-done .nk-box{border-color:#4DCC85;color:#4DCC85}.st-done>span:last-child{text-decoration:line-through;opacity:.6}
    .st-doing .nk-box{border-color:#FAB838;color:#FAB838}.st-blocked .nk-box{border-color:#F56161;color:#F56161}
    .nk-sticky{display:inline-block;max-width:520px;margin:6px 0 16px;padding:10px 14px;font:13px/1.45 var(--sk);color:#2a2415;background:#f3e29b;
      border-radius:3px 6px 4px 8px;box-shadow:2px 3px 0 rgba(0,0,0,.22)}
    .nk-sticky.t-good{background:#aee8c4}.nk-sticky.t-bad{background:#f5b3b3}.nk-sticky.t-ask{background:#d9c2fa}
    .nk-card.t-good{border-color:#4DCC85}.nk-card.t-warn{border-color:#FAB838}.nk-card.t-bad{border-color:#F56161}.nk-card.t-ask{border-color:#B37AFA}
    """#
}
