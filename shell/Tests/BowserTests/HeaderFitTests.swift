import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class HeaderFitTests: XCTestCase {
    private let html = """
    <style>
    body{margin:0;background:#f6f6f8;height:200vh;font:15px system-ui}
    header{display:flex;position:sticky;top:0;align-items:center;gap:20px;padding:0 16px;height:58px;background:#242831;color:white}
    button{font:inherit;color:inherit;border:0;background:transparent;padding:4px}
    strong{font-size:18px} .spacer{flex:1}main{padding:24px}
    </style>
    <header><strong>Studio</strong><button>Projects</button><button>Library</button><div class="spacer"></div>
    <button>Search</button><button id="account">Account</button></header><main>Recent projects</main>
    """

    func testLateNestedBrandKeepsItsColumn() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 420))
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString("""
        <style>body{margin:0}header,nav{display:flex;align-items:center;height:64px}
        nav{width:240px;flex:none}strong{width:160px;flex:none}button{margin-left:auto}</style>
        <body></body>
        """, baseURL: URL(string: "https://workspace.example/"))
        for _ in 0..<80 where !browser.headerFit.active { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(browser.headerFit.sharingHeader)
        _ = try await web.evaluateJavaScript("""
        document.body.innerHTML='<header><nav><strong>Workspace</strong></nav><input><button>Account</button></header>'; true
        """)
        for _ in 0..<60 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let x = try await web.evaluateJavaScript("document.querySelector('input').getBoundingClientRect().left")
        XCTAssertEqual(x as? Int, 240)
    }

    func testSplitAppKeepsInboxAtTopWithoutCoveringBrand() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1200, height: 420))
        browser.restoreDidComplete(id: .max)
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString("""
        <style>
        body{margin:0;display:grid;grid-template-columns:246px 1fr;font:15px system-ui;color:#202034}
        aside{background:#1c1842;color:white;height:100vh}
        .row{display:flex;align-items:center;justify-content:space-between;height:60px;padding:0 14px}
        strong{width:145px;flex:none;font-size:20px}
        button,input{font:inherit;border:0;border-radius:8px;background:#f6f6f8;padding:8px 12px}
        input{width:44%}aside button{color:white;background:#7051ec;width:90%;margin:14px 5%}
        section{padding:16px;border-top:1px solid #ddd;font-weight:600}
        </style>
        <aside><div class="row"><strong>✉ Studio Mail</strong><span>Apps</span></div>
        <button>New message</button></aside>
        <main><header class="row"><input placeholder="Search messages"><button>Account</button></header>
        <section>Inbox</section></main>
        """, baseURL: URL(string: "https://mail.studio.example/"))
        for _ in 0..<80 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let root = try XCTUnwrap(window.contentView)
        XCTAssertEqual(root.bounds.height, web.convert(web.bounds, to: root).maxY, accuracy: 1)
        let metrics = try await web.evaluateJavaScript("""
        (() => {
          const rect = s => document.querySelector(s).getBoundingClientRect();
          return [rect('section').top, rect('strong').top, innerWidth-rect('main button').right,
                  rect('input').left, rect('aside').width];
        })()
        """) as? [Double]
        let values = try XCTUnwrap(metrics)
        XCTAssertEqual(values[0], 60)
        XCTAssertGreaterThanOrEqual(values[1], 32)
        XCTAssertGreaterThan(values[2], 140)
        XCTAssertEqual(values[3], 260)
        XCTAssertEqual(values[4], 246)
        if let dir = ProcessInfo.processInfo.environment["BOWSER_FIT_PREVIEW"] {
            try await writeWindowPreview(window, to: URL(fileURLWithPath: dir + "/split.png"))
        }
        _ = try await web.evaluateJavaScript("document.querySelector('aside .row').remove()")
        for _ in 0..<40 where browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.headerFit.sharingHeader)
        let padding = try await web.evaluateJavaScript("getComputedStyle(document.querySelector('header')).paddingRight")
        XCTAssertEqual(padding as? String, "14px")
    }

    func testCrowdedHeaderKeepsOriginalLayout() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1030, height: 420))
        browser.restoreDidComplete(id: .max)
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString(html + "<style>#account{position:fixed;top:0;right:0}</style>",
                           baseURL: URL(string: "https://studio.example/"))
        for _ in 0..<80 where web.isLoading || web.url == nil { try await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<80 where !browser.headerFit.active { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(browser.headerFit.active)
        XCTAssertFalse(browser.headerFit.sharingHeader)
        XCTAssertNil(window.toolbar)
        let root = try XCTUnwrap(window.contentView)
        XCTAssertGreaterThanOrEqual(root.bounds.height - web.convert(web.bounds, to: root).maxY, 34)
        if let dir = ProcessInfo.processInfo.environment["BOWSER_FIT_PREVIEW"] {
            try await writeWindowPreview(window, to: URL(fileURLWithPath: dir + "/crowded.png"))
        }
        let padding = try await web.evaluateJavaScript("getComputedStyle(document.querySelector('header')).paddingRight")
        XCTAssertEqual(padding as? String, "16px")
    }

    func testAbsoluteHeaderGroupsRespectControlsAndUndoOnCollision() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1200, height: 420))
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString("""
        <style>
        body{margin:0;height:200vh}
        header{position:fixed;top:0;width:100%;height:64px;display:flex;align-items:center}
        .center{position:absolute;left:60%;transform:translateX(-50%);width:780px}
        .actions{position:absolute;right:14px;display:flex}
        button,input{height:32px;box-sizing:border-box;width:110px}
        input{width:380px}
        </style>
        <header><button>Menu</button><div class="center"><input type="search"></div>
        <div class="actions"><button>Account</button></div></header>
        """, baseURL: URL(string: "https://media.example/"))
        for _ in 0..<60 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let aligned = try await web.evaluateJavaScript("""
        (() => {
            const search = document.querySelector('input').getBoundingClientRect();
            const account = document.querySelector('.actions').getBoundingClientRect();
            return search.width === 380 && search.right < account.left && account.right <= innerWidth - 140 &&
                [...document.querySelectorAll('button,input')].every(e => {
                    const r = e.getBoundingClientRect();
                    return document.elementFromPoint(r.x + r.width/2, r.y + r.height/2) === e;
                });
        })()
        """)
        XCTAssertEqual(aligned as? Bool, true)
        _ = try await web.evaluateJavaScript("document.querySelector('input').style.width='780px'")
        for _ in 0..<40 where browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.headerFit.sharingHeader)
        let restored = try await web.evaluateJavaScript("""
        ['.actions','.center'].every(s => getComputedStyle(document.querySelector(s)).translate === 'none')
            && getComputedStyle(document.querySelector('.center')).transform !== 'none'
        """)
        XCTAssertEqual(restored as? Bool, true)
    }

    func testExistingOverflowAndProportionalLogoAreSafeButNewClippingIsNot() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1200, height: 420))
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString("""
        <style>
        body{margin:0;display:flex}
        nav,header{height:60px;display:flex;align-items:center;box-sizing:border-box;padding:0 16px}
        nav{width:250px;gap:2px}header{flex:1;justify-content:end}
        a{display:flex;min-width:0;flex:1}svg{width:100%;max-width:134px;height:auto}
        button{width:36px;height:36px;padding:0;border:0;flex:none;overflow:hidden}
        span{display:block;width:42px}
        </style>
        <nav><a href="#"><svg viewBox="0 0 134 36"><rect width="134" height="36"/></svg></a><button>App</button></nav>
        <header><button><span>Me</span></button></header>
        """, baseURL: URL(string: "https://inbox.example/"))
        for _ in 0..<60 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let width = try await web.evaluateJavaScript("document.querySelector('svg').getBoundingClientRect().width")
        XCTAssertEqual(width as? Int, 104)
        _ = try await web.evaluateJavaScript("document.querySelector('span').style.width='90px'; document.querySelector('nav').style.width='170px'")
        for _ in 0..<40 where browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.headerFit.sharingHeader)
    }

    func testBoardHeaderSurvivesReplacementAndTemporaryCollision() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1030, height: 420))
        browser.restoreDidComplete(id: .max)
        window.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(browser.activeTab?.webView)
        web.loadHTMLString(html, baseURL: URL(string: "https://board.example/"))
        for _ in 0..<60 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.headerFit.sharingHeader)
        _ = try await web.evaluateJavaScript("""
        const initialHeight = innerHeight;
        let shifted = false;
        addEventListener('resize', () => { if (innerHeight !== initialHeight) shifted = true });
        document.querySelector('header').outerHTML =
          '<header><strong>Boards</strong><button>New</button><div class="spacer"></div><button id="account">Account</button></header>';
        queueMicrotask(() => { if (document.querySelector('strong').getBoundingClientRect().left < 90) shifted = true });
        true
        """)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let stable = try await web.evaluateJavaScript("!shifted && document.querySelector('strong').getBoundingClientRect().left >= 90")
        XCTAssertEqual(stable as? Bool, true)
        _ = try await web.evaluateJavaScript("document.querySelector('#account').style.cssText='position:fixed;right:0;top:0'")
        for _ in 0..<30 where browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.headerFit.sharingHeader)
        _ = try await web.evaluateJavaScript("document.querySelector('#account').removeAttribute('style'); true")
        for _ in 0..<50 where !browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.headerFit.sharingHeader)
        let sheets = try await web.evaluateJavaScript("document.adoptedStyleSheets.length")
        XCTAssertEqual(sheets as? Int, 1)
    }

    func testStationaryControlsAndReversibleLayout() async throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1030, height: 420))
        browser.restoreDidComplete(id: .max)
        window.makeKeyAndOrderFront(nil)
        let original = window.frame
        let tab = try XCTUnwrap(browser.activeTab)
        let web = tab.webView
        web.loadHTMLString(html, baseURL: URL(string: "https://studio.example/"))
        for _ in 0..<80 where !browser.headerFit.active { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(browser.headerFit.active)
        XCTAssertEqual(original, window.frame)
        let root = try XCTUnwrap(window.contentView?.superview)
        let header = try await web.evaluateJavaScript("document.querySelector('header').getBoundingClientRect().height") as? Int
        XCTAssertEqual(header, 58)
        let edges = try await web.evaluateJavaScript("[document.querySelector('strong').getBoundingClientRect().left,innerWidth-document.querySelector('#account').getBoundingClientRect().right]") as? [Double]
        XCTAssertGreaterThanOrEqual(edges?.first ?? 0, 90)
        XCTAssertGreaterThanOrEqual(edges?.last ?? 0, 115)
        let strip = try XCTUnwrap(window.contentView?.subviews.first { $0.identifier?.rawValue == "bowser.header.address" })
        let buttonPoint = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: root)
        XCTAssertTrue(root.hitTest(buttonPoint) === strip)
        XCTAssertNotNil((strip as? NSButton)?.image)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let light = try XCTUnwrap(window.standardWindowButton(kind))
            let center = light.convert(NSPoint(x: light.bounds.midX, y: light.bounds.midY), to: root)
            XCTAssertTrue(root.hitTest(center) === light)
        }
        _ = try await web.evaluateJavaScript("window.scrollTo(0, 100)")
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(browser.headerFit.active)
        XCTAssertEqual(strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: root), buttonPoint)
        _ = try await web.evaluateJavaScript("window.scrollTo(0, 0)")
        for y: CGFloat in [12, 28] {
            let point = root.convert(NSPoint(x: 200, y: window.frame.height - y), from: nil)
            XCTAssertTrue(root.hitTest(point)?.isDescendant(of: tab) == true, "\(String(describing: root.hitTest(point)))")
        }
        if let dir = ProcessInfo.processInfo.environment["BOWSER_FIT_PREVIEW"] {
            try await writeWindowPreview(window, to: URL(fileURLWithPath: dir + "/fit.png"))
        }
        _ = try await web.evaluateJavaScript("document.querySelector('#account').style.cssText='position:fixed;right:0;top:0'")
        for _ in 0..<40 where browser.headerFit.sharingHeader { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.headerFit.active)
        XCTAssertFalse(browser.headerFit.sharingHeader)
        XCTAssertNil(window.toolbar)
        XCTAssertEqual((window.contentView as? ToolbarContainerView)?.compactTopInset, 34)
        browser.headerFit.stop()
        XCTAssertNotNil(window.toolbar)
        XCTAssertEqual((window.contentView as? ToolbarContainerView)?.compactTopInset, 0)
        XCTAssertEqual(original, window.frame)
        let padding = try await web.evaluateJavaScript("getComputedStyle(document.querySelector('header')).paddingLeft") as? String
        XCTAssertEqual(padding, "16px")
    }
}
