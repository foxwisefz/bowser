import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class PageFindTests: XCTestCase {
    func testNativeMatchingNoResultsAndTabDismissal() async throws {
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        host.window?.makeKeyAndOrderFront(nil)
        let page = try XCTUnwrap(host.activeTab?.webView)
        page.loadHTMLString("<html><body><h1>Find your way</h1><p>Orchard apple</p><p>Another APPLE</p></body></html>", baseURL: nil)
        try await wait { !page.isLoading }
        host.showFindInPage()
        let bar = try XCTUnwrap(host.pageFindBar)
        XCTAssertFalse(bar.isHidden)
        bar.field.stringValue = "apple"
        bar.search()
        try await wait { bar.matchFound }
        func sample() async throws -> [Int]? {
            return try await withCheckedThrowingContinuation { continuation in
                page.callAsyncJavaScript("""
                const c = globalThis.spotlight?.canvas;
                if (!c) return [];
                const ctx = c.getContext("2d"), scale = c.width / innerWidth;
                const alpha = (x,y) => ctx.getImageData(x*scale,y*scale,1,1).data[3];
                return [alpha(1,1), ...Array.from(document.querySelectorAll('p'), p => {
                    const r = new Range();
                    r.setStart(p.firstChild, p.firstChild.length-5);
                    r.setEnd(p.firstChild, p.firstChild.length);
                    const rect = r.getBoundingClientRect();
                    return alpha(rect.x+5,rect.y+5);
                })];
                """, arguments: [:], in: nil, in: FindSpotlight.world) { continuation.resume(with: $0.map { $0 as? [Int] }) }
            }
        }
        let pixels = try await sample()
        XCTAssertEqual(pixels?.count, 3)
        XCTAssertGreaterThan(pixels?.first ?? 0, 120)
        XCTAssertLessThan(pixels?.dropFirst().max() ?? 255, 120)
        XCTAssertLessThan(pixels?.dropFirst().min() ?? 255, 60)
        bar.search(backwards: true)
        try await wait { bar.matchFound }
        bar.field.stringValue = "not present anywhere"
        bar.search()
        try await wait { bar.status.stringValue == "No matches" }
        XCTAssertFalse(bar.matchFound)
        let cleared = try await sample()
        XCTAssertEqual(cleared, [])
        // A stale reply must not replace the current query's result.
        bar.field.stringValue = "apple"
        bar.search()
        bar.field.stringValue = "missing phrase"
        bar.search()
        try await wait { bar.status.stringValue == "No matches" }
        bar.field.stringValue = ""
        bar.search()
        try await wait { bar.status.stringValue.isEmpty }
        XCTAssertFalse(bar.matchFound)
        _ = host.openTab()
        XCTAssertTrue(bar.isHidden)
        host.showFindInPage()
        XCTAssertFalse(bar.isHidden)
        bar.dismiss()
        XCTAssertTrue(bar.isHidden)
    }

    func testCommandFAndEscapeUseReceivingWindow() throws {
        let first = BrowserWindowController(profile: .defaultProfile)
        let second = BrowserWindowController(profile: .defaultProfile)
        defer { first.window?.close(); second.window?.close() }
        let app = AppDelegate()
        func event(_ key: String, code: UInt16, flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: first.window!.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        }
        XCTAssertNil(app.handleShortcut(try event("f", code: 3, flags: .command)))
        XCTAssertFalse(try XCTUnwrap(first.pageFindBar).isHidden)
        XCTAssertNil(second.pageFindBar)
        XCTAssertNil(app.handleShortcut(try event("\u{1b}", code: 53, flags: [])))
        XCTAssertTrue(try XCTUnwrap(first.pageFindBar).isHidden)
    }

    func testAskSelectionLayoutAndReversibleStyles() async throws {
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        host.window?.makeKeyAndOrderFront(nil)
        let tab = try XCTUnwrap(host.activeTab)
        let page = tab.webView
        page.loadHTMLString("<style id='bowser-ask-request'>aside { display:none }</style><p>The refund window is 30 days.</p><aside>Extra</aside>", baseURL: URL(string:"https://example.org/"))
        try await wait { !page.isLoading }
        _ = try await page.evaluateJavaScript("window.getSelection().selectAllChildren(document.querySelector('p'))")
        let app = AppDelegate()
        func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: host.window!.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        XCTAssertNil(app.handleShortcut(try key("j", 38, .command)))
        let session = try XCTUnwrap(tab.ask)
        try await wait { session.selection.contains("30 days") }
        let excerpt = await AskSession.excerpt(page)
        XCTAssertTrue(excerpt.contains("30 days"))
        let initial = host.container.pageArea.frame.width
        session.pinned = true
        host.layoutAsk()
        host.container.layoutSubtreeIfNeeded()
        XCTAssertLessThan(host.container.pageArea.frame.width, initial)
        let fixture: [String:Any] = ["id":"result","kind":"task","name":"Hide aside","url":"https://example.org/",
            "scope":"site","files":[],"enabled":false,"can_undo":false,"status":"active","summary":"Hidden",
            "turns":[["id":"request","role":"user","text":"Hide the aside"]]]
        let project = try JSONDecoder().decode(ModSmithProject.self, from: JSONSerialization.data(withJSONObject: fixture))
        session.open(project)
        try await wait { session.undoID == "request" }
        session.undo()
        let visible = try await page.evaluateJavaScript("getComputedStyle(document.querySelector('aside')).display !== 'none'")
        XCTAssertEqual(visible as? Bool, true)
        XCTAssertNil(app.handleShortcut(try key("\u{1b}", 53, [])))
        XCTAssertNil(host.askHost)
        host.container.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.container.pageArea.frame.width, initial)
    }

    func testAskOnMacUsesPageWithoutProvider() async throws {
        guard ProcessInfo.processInfo.environment["BOWSER_TEST_LOCAL_ASK"] == "1", AskSession.localAvailable else {
            throw XCTSkip("Requires an available Apple Intelligence model")
        }
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let tab = try XCTUnwrap(host.activeTab)
        let page = tab.webView
        page.loadHTMLString("<p>The refund window is 30 days.</p>", baseURL: URL(string: "https://example.org/"))
        try await wait { !page.isLoading }
        let session = AskSession(tab: tab)
        session.local = true
        session.draft = "How many days is the refund window? Use a number."
        session.submit()
        let deadline = Date().addingTimeInterval(45)
        while session.generating && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(session.error)
        XCTAssertTrue(session.answers.last?.answer.contains("30") == true, session.answers.last?.answer ?? "No result")
    }

    func testFindInHistoryFocusesItsSearchField() async throws {
        let host = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(host.window)
        defer { window.close() }
        let tab = try XCTUnwrap(host.activeTab)
        tab.load(urlString: EngineView.historyURL)
        window.makeKeyAndOrderFront(nil)
        try await wait { window.firstResponder is NSTextView }
        window.makeFirstResponder(nil)
        try await wait { !(window.firstResponder is NSTextView) }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "f",
            charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertNil(AppDelegate().handleShortcut(event))
        try await wait { window.firstResponder is NSTextView }
        XCTAssertNil(host.pageFindBar)
        XCTAssertTrue(tab.webView.isHidden)
    }

    func testRenderFindBar() throws {
        guard let path = ProcessInfo.processInfo.environment["BOWSER_FIND_RENDER"] else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let bar = PageFindBar(frame: NSRect(x: 30, y: 26, width: 420, height: 48))
        bar.field.stringValue = "design"
        window.contentView?.addSubview(bar)
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let view = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            if Date() > deadline { XCTFail("Find operation timed out"); return }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
