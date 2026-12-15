import SwiftUI
import WebKit

/// The board's canvases: pages the master draws in HTML. Shown in the master panel's Canvas tab and inline in its chat.
struct MasterCanvasSurface: View {
    @Environment(AppStore.self) private var store
    @Environment(AgentMonitor.self) private var agents
    var board: Board
    /// The canvas to show; nil picks the board's most recently updated one.
    var preferredID: String? = nil
    var showsPicker = true
    @State private var chosenID: String?

    private var canvases: [MasterCanvas] { board.boardCanvases }
    private var current: MasterCanvas? {
        let id = chosenID ?? preferredID
        return canvases.first { $0.id == id } ?? canvases.max { $0.updatedAt < $1.updatedAt }
    }

    var body: some View {
        if let canvas = current {
            VStack(spacing: 0) {
                if showsPicker && canvases.count > 1 {
                    Picker("", selection: Binding(get: { canvas.id }, set: { chosenID = $0 })) {
                        ForEach(canvases) { Text($0.title).tag($0.id) }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                CanvasWebView(canvas: canvas, html: store.canvasHTML(id: canvas.id) ?? "",
                              boardJSON: CanvasBoardData.jsonString(CanvasBoardData.snapshot(
                                  board: board, cards: store.cards(in: board.id), pr: { agents.prs.details($0) })),
                              palette: Theme.palette,
                              onOpen: { open($0) })
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 28)).foregroundStyle(Theme.textFaint)
                Text("No canvas yet").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text("The master keeps a page here: status, where things are, what's left, diagrams. Ask it to draw one.")
                    .font(.callout).foregroundStyle(Theme.textDim).multilineTextAlignment(.center)
            }
            .padding(30)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func open(_ link: String) {
        guard let url = URL(string: link) else { return }
        if let deep = DeepLink(url: url) { Navigator.open(deep, store: store) } else if url.scheme == "https" || url.scheme == "http" {
            if !ChatLinks.openExternal(url) { NSWorkspace.shared.open(url) }
        }
    }
}

/// One canvas in a sandboxed web view: no network (the page's CSP), no persistent storage, links opened outside.
/// The page reads the live board and runs the Grafana queries it declared through `window.clawban`.
struct CanvasWebView: NSViewRepresentable {
    var canvas: MasterCanvas
    var html: String
    var boardJSON: String
    var palette: ThemePalette
    var onOpen: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(WeakHandler(context.coordinator), name: "clawban")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.setValue(false, forKey: "drawsBackground")
        context.coordinator.web = web
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.canvas = canvas
        c.onOpen = onOpen
        let key = "\(canvas.id)#\(canvas.version)|\(palette.id):\(palette.appearance.rawValue)"
        if c.loadedKey != key {
            c.loadedKey = key
            c.lastBoard = nil
            c.pendingBoard = boardJSON
            web.loadHTMLString(CanvasHTML.document(for: html, palette: palette), baseURL: nil)
        } else if c.lastBoard != boardJSON {
            c.push(boardJSON)
        }
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "clawban")
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?
        init(_ t: Coordinator) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            let body = m.body
            Task { @MainActor in target?.handle(body) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var web: WKWebView?
        var canvas: MasterCanvas?
        var onOpen: (String) -> Void = { _ in }
        var loadedKey: String?
        var lastBoard: String?
        var pendingBoard: String?
        private var cache: [String: (at: Date, json: String)] = [:]

        func push(_ json: String) {
            lastBoard = json
            web?.evaluateJavaScript("window.__clawbanBoard && window.__clawbanBoard(\(json))")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let json = pendingBoard { pendingBoard = nil; push(json) }
        }

        /// Only the page we loaded; any link goes to the browser or the app instead.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .other, action.request.url?.absoluteString == "about:blank" || action.request.url == nil {
                return decisionHandler(.allow)
            }
            if action.navigationType == .linkActivated, let url = action.request.url { onOpen(url.absoluteString) }
            decisionHandler(.cancel)
        }

        func handle(_ body: Any) {
            guard let m = body as? [String: Any], let type = m["type"] as? String else { return }
            switch type {
            case "open":
                if let link = m["link"] as? String { onOpen(link) }
            case "query":
                guard let id = m["id"] as? Int, let name = m["name"] as? String else { return }
                let range = m["range"] as? String ?? "1h"
                Task { await answer(id: id, name: name, range: range) }
            default: break
            }
        }

        private func reply(_ id: Int, ok: Bool, payload: String) {
            web?.evaluateJavaScript("window.__clawbanReply(\(id), \(ok), \(payload))")
        }

        private func answer(id: Int, name: String, range: String) async {
            guard let canvas, let q = canvas.queries?[name] else {
                let names = (self.canvas?.queries ?? [:]).keys.sorted().joined(separator: ", ")
                return reply(id, ok: false, payload: CanvasBoardData.jsonString(
                    "No query \"\(name)\" was declared when this canvas was published." + (names.isEmpty ? "" : " Declared: \(names).")))
            }
            // 20 s cache per canvas version, query and range, so a refreshing page stays cheap.
            let key = "\(canvas.id)#\(canvas.version)|\(name)|\(range)"
            if let hit = cache[key], Date().timeIntervalSince(hit.at) < 20 { return reply(id, ok: true, payload: hit.json) }
            do {
                let result = try await GrafanaClient.current().run(q, range: range)
                let json = CanvasBoardData.jsonString(result.json)
                cache[key] = (.now, json)
                reply(id, ok: true, payload: json)
            } catch {
                reply(id, ok: false, payload: CanvasBoardData.jsonString(error.localizedDescription))
            }
        }
    }
}

/// A page an agent drew in the chat with T3's `html_render`. Same sandbox as a canvas (no network, links open
/// outside), but the page keeps its own styling and gets no board data.
struct InlineHTMLCard: View {
    var page: TranscriptHTMLPage
    @State private var tall = false
    /// The page's real height once loaded (T3's `height` is for its own width).
    @State private var measured: CGFloat?

    var body: some View {
        let natural = Int(min(max(measured ?? CGFloat(page.height), 120), 6000))
        let height = tall ? natural : min(natural, 420)
        VStack(spacing: 0) {
            if !page.title.isEmpty || natural > 420 {
                HStack(spacing: 6) {
                    Image(systemName: "doc.richtext").font(.system(size: 10)).foregroundStyle(Theme.indigo)
                    Text(page.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer()
                    if natural > 420 {
                        Button { withAnimation(Theme.snappy) { tall.toggle() } } label: {
                            Image(systemName: tall ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        }
                        .buttonStyle(.plain).foregroundStyle(Theme.textDim).help(tall ? "Shrink" : "Show all")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            if let url = page.url, let html = try? String(contentsOf: url, encoding: .utf8) {
                PlainHTMLView(html: html, key: page.attachmentID, onHeight: { measured = $0 }).frame(height: CGFloat(height))
            } else {
                Text("This page is no longer available.").font(.caption).foregroundStyle(Theme.textDim).padding(12)
            }
        }
        .background(Theme.column, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairlineStrong, lineWidth: 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// An Inbox item's page, shown inline in the tray.
struct InboxHTMLCard: View {
    var html: String
    var key: String
    @State private var tall = false
    @State private var measured: CGFloat?
    private static let cap: CGFloat = 340

    var body: some View {
        let natural = min(max(measured ?? 120, 60), 6000)
        VStack(spacing: 0) {
            PlainHTMLView(html: html, key: key, themed: true, palette: Theme.palette, onHeight: { measured = $0 })
                .frame(height: tall ? natural : min(natural, Self.cap))
            if natural > Self.cap {
                Button { withAnimation(Theme.snappy) { tall.toggle() } } label: {
                    Text(tall ? "Show less" : "Show all").font(.system(size: 10)).foregroundStyle(Theme.textDim)
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Theme.column, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct PlainHTMLView: NSViewRepresentable {
    var html: String
    var key: String
    /// Wrap with the app's theme (Inbox pages) instead of leaving the page's own styling.
    var themed = false
    var palette: ThemePalette = .classic
    /// The page's content height after it loads.
    var onHeight: (CGFloat) -> Void = { _ in }

    /// Sized by the card, never scrolled inside: the scroll wheel goes on to the chat around it.
    final class PassthroughWebView: WKWebView {
        override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = PassthroughWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        context.coordinator.onHeight = onHeight
        let effectiveKey = themed ? "\(key)|\(palette.id):\(palette.appearance.rawValue)" : key
        guard context.coordinator.loaded != effectiveKey else { return }
        context.coordinator.loaded = effectiveKey
        web.loadHTMLString(themed ? CanvasHTML.inboxDocument(for: html, palette: palette) : CanvasHTML.plainDocument(for: html), baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: String?
        var onHeight: (CGFloat) -> Void = { _ in }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let js = "Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)"
            webView.evaluateJavaScript(js) { [weak self] value, _ in
                guard let h = (value as? NSNumber).map({ CGFloat($0.doubleValue) }), h > 0 else { return }
                DispatchQueue.main.async { self?.onHeight(ceil(h)) }
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url,
               url.scheme == "https" || url.scheme == "http" {
                DispatchQueue.main.async { if !ChatLinks.openExternal(url) { NSWorkspace.shared.open(url) } }
            }
            decisionHandler(action.navigationType == .other ? .allow : .cancel)
        }
    }
}
