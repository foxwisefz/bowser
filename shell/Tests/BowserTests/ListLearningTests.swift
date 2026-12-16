import XCTest
import WebKit
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListLearningTests: XCTestCase {
    private let page = URL(string: "https://fixture.test/issues?state=open")!
    private var sample: [LearnedList.Row] {
        ["Design", "Research", "Prototype"].enumerated().map { i, title in
            LearnedList.Row(title: title, url: URL(string: "https://fixture.test/issues/\(i)")!)
        }
    }

    private func library() throws -> ListLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ListLibrary(root: root)
    }

    func testLearnPublicSchemaFromExamples() throws {
        let data = Data("""
        {"work":[{"topic":"Research","href":"/issues/1","id":"1"},
                 {"topic":"Design","href":"/issues/0","id":"0"},
                 {"topic":"Prototype","href":"/issues/2","id":"2"}]}
        """.utf8)
        let url = URL(string: "https://fixture.test/feed.json")!
        let recipe = try XCTUnwrap(LearnedFeed.infer(data: data, url: url, page: page, sample: sample))
        XCTAssertEqual(recipe.collection, "work")
        XCTAssertEqual(recipe.titleField, "topic")
        XCTAssertEqual(recipe.linkField, "href")
        let saved = try JSONEncoder().encode(recipe)
        let reopened = try JSONDecoder().decode(LearnedFeed.self, from: saved)
        let update = Data(#"{"work":[{"topic":"New item","href":"/issues/44"},{"topic":"Wrong site","href":"https://other.test/issues/45"}]}"#.utf8)
        XCTAssertEqual(try reopened.decode(update, page: page, route: "/issues/").map(\.title), ["New item"])
        XCTAssertThrowsError(try reopened.decode(Data("{}".utf8), page: page, route: "/issues/"))
        XCTAssertFalse(LearnedList.agrees(sample, sample + [.init(title: "Closed", url: page)]))
        XCTAssertNil(try LearnedFeed.infer(data: data, url: url, page: page, sample: Array(sample.prefix(1))))
        XCTAssertNil(try LearnedFeed.infer(data: data, url: URL(string:"https://other.test/feed")!, page: page, sample: sample))
        XCTAssertFalse(LearnedList.agrees(sample, Array(sample.dropFirst())))
        XCTAssertFalse(LearnedList.agrees(sample, []))
    }

    func testFreshRowsAndProfileIsolation() throws {
        let library = try library()
        let action = LearnedList(id: UUID(), name: "Team issues", page: page, kind: "table",
            heading: "Active", route: LearnedList.route(sample), verified: Date())
        XCTAssertTrue(action.matches("show me TEAM issues"))
        XCTAssertEqual(action.route, "/issues/")
        try library.save(action, account: "work")
        let restored = ListLibrary(root: library.root)
        XCTAssertEqual(restored.lists("work").first?.id, action.id)
        XCTAssertTrue(restored.lists("personal").isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(action), as: UTF8.self).contains("Prototype"))
        let fresh = LearnedList.Row(title: "Later", url: URL(string:"https://fixture.test/issues/900")!)
        XCTAssertEqual(LearnedList.clean([fresh,fresh], page: page, route: action.route), [fresh])
        for blocked in ["http://fixture.test/issues/1", "https://other.test/issues/2",
                        "https://fixture.test/issues/delete/4", "https://fixture.test/issues/3?access_token=abc",
                        "https://fixture.test/issues/1?signature=secret"] {
            XCTAssertFalse(LearnedList.permitted(URL(string: blocked)!, from: page))
        }
        try restored.replace([], for: "work")
        XCTAssertTrue(ListLibrary(root: library.root).lists("work").isEmpty)
    }

    func testGenericRenderedLists() async throws {
        _ = NSApplication.shared
        let web = WKWebView(frame: CGRect(x: 0,y: 0,width: 1100,height: 800))
        web.loadHTMLString("""
          <title>List fixture</title><link rel="alternate" type="application/json" href="/feed.json">
          <nav><ul><li><a href="/home">Home</a></li><li><a href="/profile">Profile</a></li></ul></nav>
          <main><h1>Issues</h1><table><thead><tr><th>Active</th></tr></thead><tbody>
          <tr><td><h3>Category</h3><span>Design</span><time>May 31</time><p>Details about design</p><a href="/issues/0">Read more</a></td></tr>
          <tr><td><a href="/issues/1">Research</a></td></tr>
          <tr><td><a href="/issues/2">Prototype</a></td></tr>
          <tr hidden><td><a href="/issues/3">Closed</a></td></tr>
          <tr><td><a href="https://other.test/4">Other</a></td></tr>
          </tbody></table></main>
          """, baseURL: page)
        for _ in 0..<100 {
            if web.title == "List fixture" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try await web.evaluateJavaScript(LearnedList.begin, in: nil, in: .defaultClient)
        _ = try await web.evaluateJavaScript("document.body.click()")
        let snapshot = try await LearnedList.inspect(web)
        XCTAssertFalse(snapshot.interacted)
        XCTAssertEqual(snapshot.lists.count, 1)
        XCTAssertEqual(snapshot.lists.first?.heading, "Active")
        XCTAssertEqual(snapshot.lists.first?.rows, sample)
        XCTAssertEqual(snapshot.feeds.first?.path, "/feed.json")
    }

    func testLearnVerifyReopenAndRunOnPublicSite() async throws {
        guard ProcessInfo.processInfo.environment["BOWSER_LEARN_LIVE"] == "1" else { throw XCTSkip("Live website") }
        _ = NSApplication.shared
        let library = try library()
        let web = WKWebView(frame: CGRect(x: 0,y: 0,width: 1440,height: 1100))
        web.load(URLRequest(url: URL(string:"https://www.swift.org/blog/")!))
        for _ in 0..<100 {
            if !web.isLoading && web.title != nil { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        let url = try XCTUnwrap(web.url)
        let snapshot = try await LearnedList.inspect(web)
        print("Learning check",url,snapshot.lists.map { ($0.heading,$0.rows.count,$0.rows.first?.url.path ?? "") })
        let list = try XCTUnwrap(snapshot.lists.first(where: { $0.rows.first?.url.path.hasPrefix("/blog/") == true }))
        let action = try await library.verify(list, page: url, name: "Swift news", store: web.configuration.websiteDataStore, feed: nil)
        let profile = Profile.defaultProfile
        try library.save(action, account: profile.siteAccount)
        let restored = ListLibrary(root: library.root)
        let recipe = try XCTUnwrap(restored.lists(profile.siteAccount).first)
        let results = await restored.results(recipe, profile: profile, store: web.configuration.websiteDataStore)
        XCTAssertGreaterThan(results.count, 2)
        XCTAssertGreaterThan(Set(results.dropLast().map(\.title)).count, 1)
        XCTAssertEqual(restored.lists(profile.siteAccount).first?.runs, 1)
        print("Learning check reopened",results.count - 1)
        let state = CommandPaletteState()
        state.query = "Swift news"
        state.liveResults = results
        let view = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        state.resize = { [weak window] height in window?.setContentSize(NSSize(width: 640, height: height)) }
        view.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        XCTAssertEqual(state.results.compactMap(\.live), results)
        var picked: CommandPaletteState.Live.Action?
        state.choose = { picked = $0.live?.action }
        let field = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertEqual(picked, results.first?.action)
        if let path = ProcessInfo.processInfo.environment["BOWSER_LEARN_PREVIEW"] {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
