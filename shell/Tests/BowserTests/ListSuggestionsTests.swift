import XCTest
import WebKit
import SwiftUI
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

    func testAutoLearnCombinesWithoutAcceptanceAndRespectsForget() async throws {
        let library = temporary()
        let sample = list
        let store = ListSuggestions(library: library, read: { recipe, _ in
            var result = sample
            result.filters = ["status": recipe.page.query == "status=open" ? "Open" : "Closed"]
            return result
        })
        try store.set(true, host: "fixture.test", account: "work")
        let closed = URL(string: "https://fixture.test/issues?status=closed")!
        func repeatVisit(_ url: URL) throws {
            for offset in [-10.0, -5] {
                try store.record(from: first, page: url, lists: [sample], account: "work",
                                 store: .default(), now: Date().addingTimeInterval(offset))
            }
        }
        try repeatVisit(page)
        try repeatVisit(closed)
        XCTAssertTrue(store.suggestions("work").isEmpty)
        for _ in 0..<100 where library.lists("work").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let saved = ListLibrary(root: library.root).lists("work")
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.allSatisfy { $0.automatic == true && $0.runs == 0 && $0.filters != nil })
        XCTAssertEqual(ListVariant.resolve("show closed issues", lists: saved).first?.recipe.page, closed)
        XCTAssertTrue(library.lists("personal").isEmpty)
        try store.forget(XCTUnwrap(saved.first { $0.page == page }), account: "work")
        let restored = ListSuggestions(library: library)
        for offset in [-10.0, -5] {
            try restored.record(from: first, page: page, lists: [sample], account: "work", now: Date().addingTimeInterval(offset))
        }
        XCTAssertTrue(restored.suggestions("work").isEmpty)
        XCTAssertEqual(library.lists("work").count, 1)
    }

    func testStopCancelsActiveAndQueuedChecks() async throws {
        let library = temporary()
        let sample = list
        var started = 0
        var finished = 0
        let store = ListSuggestions(library: library, read: { _, _ in
            started += 1
            try? await Task.sleep(for: .seconds(5))
            finished += 1
            return sample
        })
        try store.set(true, host: "fixture.test", account: "work")
        for status in ["open","active","closed"] {
            let url = URL(string: "https://fixture.test/issues?status=" + status)!
            for offset in [-10.0, -5] {
                try store.record(from: first, page: url, lists: [sample], account: "work",
                                 store: .default(), now: Date().addingTimeInterval(offset))
            }
        }
        for _ in 0..<100 where started < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try store.set(false, host: "fixture.test", account: "work")
        try store.set(true, host: "fixture.test", account: "work")
        for _ in 0..<100 where finished < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(started, 2)
        XCTAssertEqual(finished, 2)
        XCTAssertTrue(library.lists("work").isEmpty)
        XCTAssertTrue(store.suggestions("work").isEmpty)
    }

    func testActivityIsScopedAndExplainsFailure() async throws {
        let sample = list
        let store = ListSuggestions(library: temporary(), read: { _, _ in
            .init(kind: sample.kind, heading: sample.heading, rows: Array(sample.rows.prefix(2)))
        })
        try store.set(true, host: "fixture.test", account: "work")
        try store.record(from: first, page: page, lists: [], account: "work")
        for offset in [-10.0,-5] {
            try store.record(from: first, page: page, lists: [sample], account: "work",
                             store: .default(), now: Date().addingTimeInterval(offset))
        }
        for _ in 0..<100 where store.suggestions("work").isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let events = store.events(host: "fixture.test", account: "work")
        XCTAssertEqual(events.map(\.stage), [.retry, .noticed, .skipped])
        XCTAssertTrue(events.allSatisfy { !$0.detail.contains("Sensitive") && !$0.title.contains("Sensitive") })
        XCTAssertTrue(store.events(host: "fixture.test", account: "personal").isEmpty)
        XCTAssertTrue(store.events(host: "other.test", account: "work").isEmpty)
        try store.set(false, host: "fixture.test", account: "work")
        XCTAssertTrue(store.events(host: "fixture.test", account: "work").isEmpty)
    }

    func testPanelReservesSpaceAndCloses() async throws {
        _ = NSApplication.shared
        let owner = BrowserWindowController(profile: .defaultProfile)
        defer { owner.window?.close() }
        let root = owner.container
        root.layoutSubtreeIfNeeded()
        let original = root.pageArea.frame.width
        owner.toggleLearning()
        root.layoutSubtreeIfNeeded()
        let panel = try XCTUnwrap(owner.learningHost)
        XCTAssertGreaterThan(panel.frame.width, 0)
        XCTAssertLessThanOrEqual(root.pageArea.frame.maxX, panel.frame.minX)
        owner.toggleLearning()
        root.layoutSubtreeIfNeeded()
        XCTAssertNil(owner.learningHost)
        XCTAssertEqual(original, root.pageArea.frame.width, accuracy: 1)
    }

    func testPanelPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["BOWSER_ACTIVITY_PREVIEW"] else { throw XCTSkip("Preview") }
        _ = NSApplication.shared
        let profile = Profile.defaultProfile
        let account = profile.siteAccount
        let learner = ListSuggestions(library: temporary())
        try learner.set(true, host: "fixture.test", account: account)
        let web = WKWebView()
        web.loadHTMLString("<title>Example</title>", baseURL: page)
        let panel = LearningPanel(learner: learner, profile: profile, web: web, close: {}, toggle: {}, manage: {}, run: { _ in })
        let host = NSHostingView(rootView: panel)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 336, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for (name, state) in [("Alex","closed"),("Michael","open")] {
            let url = URL(string:"https://fixture.test/issues?status=\(state)&author=\(name)")!
            for offset in [-10.0,-5] {
                try learner.record(from: first, page: url, lists: [list], account: account, now: Date().addingTimeInterval(offset))
            }
            let item = try XCTUnwrap(learner.suggestions(account).first)
            _ = try learner.accept(item, account: account, rows: list.rows, filters: ["author": name, "status": state], automatic: true)
        }
        XCTAssertNotNil(learner.prompt(host: "fixture.test", account: account))
        for recipe in learner.saved(host: "fixture.test", account: account) {
            let before = learner.compare(Array(list.rows.prefix(2)), list: recipe, account: account, started: Date().addingTimeInterval(-3600))
            learner.remember(before, list: recipe, account: account, host: nil, train: false)
            let latest = learner.compare(list.rows, list: recipe, account: account, started: Date().addingTimeInterval(-120))
            learner.remember(latest, list: recipe, account: account, host: nil, train: false)
        }
        let windowID = UUID().uuidString
        for _ in 0..<3 {
            for recipe in learner.saved(host: "fixture.test", account: account) {
                learner.completed(recipe, account: account, window: windowID)
            }
        }
        XCTAssertEqual(learner.routines(account).count, 1)
        learner.completed(learner.saved(host: "fixture.test", account: account).first, account: account, window: panel.windowID)
        try await Task.sleep(for: .milliseconds(350))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func testForegroundGestures() async throws {
        _ = NSApplication.shared
        let owner = BrowserWindowController(profile: .defaultProfile)
        defer { owner.window?.close() }
        let window = try XCTUnwrap(owner.window)
        window.makeKeyAndOrderFront(nil)
        let view = try XCTUnwrap(owner.activeTab?.webView)
        let library = temporary()
        let store = ListSuggestions(library: library, read: { _, _ in
            .init(kind: "ul", heading: "Issues", rows: [
                .init(title: "Bug one", url: URL(string: "https://fixture.test/issues/1")!),
                .init(title: "Bug two", url: URL(string: "https://fixture.test/issues/2")!)
            ])
        }, foreground: { $0 === window })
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
            XCTAssertEqual(library.lists(account).count, i)
            XCTAssertTrue(store.suggestions(account).isEmpty)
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

        let sources = store.briefing(profile.siteAccount, host: host, predicted: nil)
        let report = await ListBriefing.run(sources, account: profile.siteAccount, learner: store,
            authorized: { store.canBrief(sources, account: profile.siteAccount) },
            progress: { _, _ in }, read: { try await ListBriefing.read($0, profile: profile) })
        XCTAssertEqual(report?.checks.count, 1)
        XCTAssertEqual(report?.summaries.first?.action, .source(destination.absoluteString))

        // Exercise the same live page through the hands-free path.
        let automatic = temporary()
        let learner = ListSuggestions(library: automatic)
        try learner.set(true, host: host, account: profile.siteAccount)
        for offset in [-10.0,-5] {
            let snapshot = try await LearnedList.inspect(web)
            try learner.record(from: URL(string: "https://www.swift.org/")!, page: destination,
                               lists: snapshot.lists, account: profile.siteAccount,
                               store: web.configuration.websiteDataStore, now: Date().addingTimeInterval(offset))
        }
        for _ in 0..<160 {
            if !automatic.lists(profile.siteAccount).isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(automatic.lists(profile.siteAccount).first?.automatic, true)
        XCTAssertTrue(learner.suggestions(profile.siteAccount).isEmpty)
    }
}
