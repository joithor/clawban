import XCTest
import WebKit
@testable import Clawban

@MainActor
final class CanvasReadabilityTests: XCTestCase, WKNavigationDelegate {
    private var loaded: XCTestExpectation?
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { loaded?.fulfill() }

    private func color(of selector: String, in html: String, palette: ThemePalette) async throws -> String {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        web.navigationDelegate = self
        loaded = expectation(description: "load")
        web.loadHTMLString(CanvasHTML.document(for: html, palette: palette), baseURL: nil)
        await fulfillment(of: [loaded!], timeout: 10)
        let js = "getComputedStyle(document.querySelector('\(selector)')).color"
        return try await web.evaluateJavaScript(js) as? String ?? ""
    }

    private var light: ThemePalette { T3BuiltInThemes.t3Default.palette(for: .light) }
    private var dark: ThemePalette { T3BuiltInThemes.t3Default.palette(for: .dark) }

    func testWhiteTextOnTheLightThemeBecomesReadable() async throws {
        let html = #"<h1 id="t" style="color:rgba(255,255,255,.92)">Status</h1>"#
        let c = try await color(of: "#t", in: html, palette: light)
        XCTAssertFalse(c.contains("255, 255, 255"), "got \(c)")
    }

    func testReadableColorsAreLeftAlone() async throws {
        let html = #"<p id="a" style="color:#FAB838">warn</p><div style="background:#1D1D22"><span id="b" style="color:#fff">on a dark panel</span></div>"#
        let a = try await color(of: "#a", in: html, palette: dark)
        XCTAssertEqual(a, "rgb(250, 184, 56)")
        let b = try await color(of: "#b", in: html, palette: light)
        XCTAssertEqual(b, "rgb(255, 255, 255)", "White on its own dark panel is readable, even on the light theme")
    }

    func testTextAddedLaterIsFixedToo() async throws {
        let html = #"<div id="root"></div><script>setTimeout(function(){document.getElementById('root').innerHTML='<b id="x" style="color:#eee">late</b>'},10)</script>"#
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        web.navigationDelegate = self
        loaded = expectation(description: "load")
        web.loadHTMLString(CanvasHTML.document(for: html, palette: light), baseURL: nil)
        await fulfillment(of: [loaded!], timeout: 10)
        try await Task.sleep(for: .milliseconds(300))
        let c = try await web.evaluateJavaScript("getComputedStyle(document.getElementById('x')).color") as? String ?? ""
        XCTAssertNotEqual(c, "rgb(238, 238, 238)")
    }

    func testHelpersUseThemeColors() {
        XCTAssertFalse(CanvasHTML.runtime.contains("rgba(255,255,255"), "Charts and diagrams draw with the theme's variables")
        XCTAssertFalse(CanvasHTML.runtime.contains("#1D1D22"))
        XCTAssertTrue(CanvasHTML.document(for: "<p>x</p>", palette: light).contains("clawban-readable"))
        XCTAssertTrue(CanvasHTML.inboxDocument(for: "<p>x</p>", palette: light).contains("clawban-readable"))
        XCTAssertFalse(CanvasGuide.publishDescription.contains("The page is dark"))
    }
}
