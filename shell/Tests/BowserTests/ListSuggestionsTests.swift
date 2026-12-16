import XCTest
import WebKit
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListSuggestionsTests: XCTestCase {
    let first = URL(string: "https://fixture.test/issues")!
    let page = URL(string: "https://fixture.test/issues?status=open")!
    var list: LearnedList.Candidate {
        .init(kind: "table", heading: "Issues", rows: (1...3).map { i in
            .init(title: "Sensitive \(i)", url: URL(string: "https://fixture.test/issues/\(i)")!)
        })
    }

    func temporary() -> ListLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ListLibrary(root: root)
    }

    func testConsentRepeatAndVerification() async throws {
        let library = temporary()
        var store = ListSuggestions(library: library)
        let now = Date()
        func visit(_ source: URL, _ offset: Double) throws {
            try store.record(from: source, page: page, lists: [list], account: "work", now: now.addingTimeInterval(offset))
        }
        try visit(first, -30)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.root.path))
        try store.set(true, host: "fixture.test", account: "work")
        try visit(page, -24)
        try visit(URL(string: "https://other.test/")!, -18)
        try visit(first, -12)
        try visit(first, -11)
        XCTAssertTrue(store.suggestions("work").isEmpty)
        store = ListSuggestions(library: library)
        try visit(first, -5)
        let item = try XCTUnwrap(store.suggestions("work").first)
        XCTAssertEqual(item.recipe.name, "Open Issues")
        XCTAssertTrue(store.suggestions("personal").isEmpty)
        XCTAssertTrue(library.lists("work").isEmpty)
        for url in try FileManager.default.contentsOfDirectory(at: library.root, includingPropertiesForKeys: nil) {
            let data = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(data.contains("Sensitive"))
            XCTAssertFalse(data.contains("issues"))
        }
        XCTAssertThrowsError(try store.accept(item, account: "personal", rows: list.rows))
        XCTAssertThrowsError(try store.accept(item, account: "work", rows: Array(list.rows.prefix(2))))
        XCTAssertTrue(library.lists("work").isEmpty)
        let saved = try store.accept(item, account: "work", rows: list.rows.reversed())
        XCTAssertTrue(saved.matches("show open issues"))
        try visit(first, 0)
        XCTAssertTrue(store.suggestions("work").isEmpty)
        XCTAssertEqual(ListLibrary(root: library.root).lists("work").count, 1)
    }

    func testDismissRevokeAndExpire() async throws {
        let library = temporary()
        let store = ListSuggestions(library: library)
        let now = Date()
        try store.set(true, host: "fixture.test", account: "work")
        for i in [-16,-12] {
            try store.record(from: first, page: page, lists: [list], account: "work", now: now.addingTimeInterval(Double(i)))
        }
        let item = try XCTUnwrap(store.suggestions("work").first)
        try store.dismiss(item)
        let restored = ListSuggestions(library: library)
        for i in [-8,-4] {
            try restored.record(from: first, page: page, lists: [list], account: "work", now: now.addingTimeInterval(Double(i)))
        }
        XCTAssertTrue(restored.suggestions("work").isEmpty)
        try restored.set(false, host: "fixture.test", account: "work")
        XCTAssertFalse(ListSuggestions(library: library).enabled("fixture.test", account: "work"))
        XCTAssertThrowsError(try restored.accept(item, account: "work", rows: list.rows))
        try restored.set(true, host: "fixture.test", account: "work")
        for i in [-20 * 86400, -12] {
            try restored.record(from: first, page: page, lists: [list], account: "work", now: now.addingTimeInterval(Double(i)))
        }
        XCTAssertTrue(restored.suggestions("work").isEmpty)
        for suffix in ["?q=private", "?token=secret", "#secret", "?page=4", "/logout"] {
            XCTAssertFalse(ListSuggestions.eligible(URL(string: first.absoluteString + suffix)!))
        }
    }

    func testNoStaleAcceptanceAfterRevocationOrTimeout() async throws {
        let library = temporary()
        let store = ListSuggestions(library: library)
        let now = Date()
        try store.set(true, host: "fixture.test", account: "work")
        for seconds in [-10,-5] {
            try store.record(from: first, page: page, lists: [list], account: "work", now: now.addingTimeInterval(Double(seconds)))
        }
        let item = try XCTUnwrap(store.suggestions("work").first)
        XCTAssertTrue(store.suggestions("work", now: now.addingTimeInterval(1801)).isEmpty)
        XCTAssertThrowsError(try store.accept(item, account: "work", rows: list.rows))
        try store.record(from: first, page: page, lists: [list], account: "work", now: now)
        let again = try XCTUnwrap(store.suggestions("work").first)
        try store.set(false, host: "fixture.test", account: "work")
        XCTAssertThrowsError(try store.accept(again, account: "work", rows: list.rows))
        XCTAssertTrue(library.lists("work").isEmpty)
    }

    func testForegroundGestures() async throws {
        _ = NSApplication.shared
        let owner = BrowserWindowController(profile: .defaultProfile)
        defer { owner.window?.close() }
        let window = try XCTUnwrap(owner.window)
        window.makeKeyAndOrderFront(nil)
        let view = try XCTUnwrap(owner.activeTab?.webView)
        let store = ListSuggestions(library: temporary(), foreground: { $0 === window })
        let background = ListSuggestions(library: temporary(), foreground: { _ in false })
        let account = owner.profile.siteAccount
        try store.set(true, host: "fixture.test", account: account)
        try background.set(true, host: "fixture.test", account: account)
        func load(_ url: URL) async throws {
            view.loadHTMLString("""
            <title>Example</title><main><h1>Issues</h1><ul><li><a href="/issues/1">Bug one</a></li>
            <li><a href="/issues/2">Bug two</a></li></ul></main>
            """, baseURL: url)
            for _ in 0..<100 {
                if !view.isLoading && view.url == url && view.title == "Example" { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(view.url, url)
        }
        for i in 0...1 {
            try await load(first)
            let point = view.convert(CGPoint(x: 80, y: 100), to: nil)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            store.gesture(click)
            background.gesture(click)
            try await load(page)
            try await Task.sleep(for: .milliseconds(i == 0 ? 3300 : 1500))
            XCTAssertEqual(store.suggestions(account).count, i)
            XCTAssertTrue(background.suggestions(account).isEmpty)
        }
    }

    func testLiveSuggestionToSavedCommand() async throws {
        guard ProcessInfo.processInfo.environment["BOWSER_LEARN_LIVE"] == "1" else { throw XCTSkip("Live website") }
        _ = NSApplication.shared
        let profile = Profile.defaultProfile
        let web = WKWebView(frame: CGRect(x:0,y:0,width:1440,height:1100))
        web.load(URLRequest(url: URL(string: "https://www.swift.org/blog/")!))
        for _ in 0..<100 {
            if web.title != nil && !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        let library = temporary()
        let store = ListSuggestions(library: library)
        let destination = try XCTUnwrap(web.url)
        let host = try XCTUnwrap(destination.host)
        try store.set(true, host: host, account: profile.siteAccount)
        for i in [-10,-5] {
            let snapshot = try await LearnedList.inspect(web)
            try store.record(from: URL(string: "https://www.swift.org/")!, page: destination, lists: snapshot.lists,
                             account: profile.siteAccount, now: Date().addingTimeInterval(Double(i)))
        }
        let item = try XCTUnwrap(store.suggestions(profile.siteAccount).first)
        let state = CommandPaletteState()
        state.suggestedCommand = item.command
        state.commands = { [item.command: item.recipe.name + " — " + host + " · Verify and save"] }
        let renderer = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: CGRect(x:0,y:0,width:640,height:340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = renderer
        defer { window.close() }
        state.resize = { [weak window] height in window?.setContentSize(NSSize(width: 640, height: height)) }
        renderer.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        XCTAssertTrue(library.lists(profile.siteAccount).isEmpty)
        XCTAssertTrue(state.results.contains { $0.query == ":" + item.command })
        state.query = item.recipe.name
        state.refresh()
        if let path = ProcessInfo.processInfo.environment["BOWSER_SUGGEST_PREVIEW"] {
            renderer.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(renderer.bitmapImageRepForCachingDisplay(in: renderer.bounds))
            renderer.cacheDisplay(in: renderer.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        var choice = ""
        state.command = { choice = $0 }
        let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertEqual(choice, item.command)
        let results = await store.use(item, profile: profile, store: web.configuration.websiteDataStore)
        XCTAssertGreaterThan(results.count, 2)
        XCTAssertEqual(ListLibrary(root: library.root).lists(profile.siteAccount).first?.runs, 1)
        XCTAssertTrue(store.suggestions(profile.siteAccount).isEmpty)
    }
}
