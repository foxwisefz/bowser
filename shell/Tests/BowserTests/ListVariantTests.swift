import XCTest
import WebKit
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListVariantTests: XCTestCase {
    private func list(_ id: String, _ state: String, repo: String = "atlas", extra: String = "") -> LearnedList {
        let route = "/team/\(repo)/pull-requests"
        let url = URL(string: "https://fixture.test\(route)?user_filter=\(id)&state=\(state)&sort=recent\(extra)")!
        return LearnedList(id: UUID(), name: "Saved \(id) \(state)", page: url, kind: "table",
                           heading: "Title", route: route + "/", verified: Date())
    }

    private func read(_ recipe: LearnedList, mixed: Bool = false, ignored: Bool = false) async throws -> LearnedList.Candidate {
        let params = URLComponents(url: recipe.page, resolvingAgainstBaseURL: false)!.queryItems!
        let author = params.contains(.init(name: "user_filter", value: "42")) ? "Michael Bennett" : "Alex Jones"
        let status = !ignored && params.contains(.init(name: "state", value: "MERGED")) ? "Merged" : "Open"
        let newResults = author == "Michael Bennett" && status == "Merged"
        let titles = newResults ? ["Make offline edits sync on reconnect", "Restore scroll position after reload"] : ["Earlier work", "Other work"]
        let rows = titles.enumerated().map { index, title in
            "<tr><td><a href='\(recipe.route)\((newResults ? 51 : 11)+index)'>\(title)</a></td><td>\(mixed && index == 1 ? "Alex Jones" : author)</td><td>\(status)</td></tr>"
        }.joined()
        let web = WKWebView(frame: CGRect(x: 0,y: 0,width: 1440,height: 900))
        web.loadHTMLString("<title>Fixture</title><table><thead><tr><th>Title</th><th>Author</th><th>Status</th></tr></thead><tbody>\(rows)</tbody></table>", baseURL: recipe.page)
        for _ in 0..<100 {
            if !web.isLoading && web.title == "Fixture" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let value = try await web.evaluateJavaScript(recipe.readScript())
        let json = try XCTUnwrap(value as? String)
        return try recipe.region(JSONDecoder().decode([LearnedList.Candidate].self, from: Data(json.utf8)))
    }

    func testUnseenCombinationAfterReopen() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ListLibrary(root: root)
        let learner = ListSuggestions(library: library, read: { recipe, _ in try await self.read(recipe) })
        try learner.set(true, host: "fixture.test", account: "work")
        for example in [list("77","MERGED"),list("42","OPEN")] {
            var visible = try await read(example)
            visible.filters = nil
            for offset in [-10.0, -5] {
                try learner.record(from: URL(string: "https://fixture.test/team/atlas/")!,
                                   page: example.page, lists: [visible], account: "work",
                                   store: .default(), now: Date().addingTimeInterval(offset))
            }
            for _ in 0..<100 {
                if library.lists("work").contains(where: { $0.page == example.page }) { break }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        XCTAssertEqual(library.lists("work").count, 2)
        let saved = ListLibrary(root: root)
        let last = try XCTUnwrap(saved.lists("work").last)
        XCTAssertEqual(ListVariant.prompt(for: last, lists: saved.lists("work")), "Show merged PRs by Michael Bennett")
        let query = "Show Michael’s merged PRs"
        XCTAssertTrue(ListVariant.resolve(query, lists: saved.lists("personal")).isEmpty)
        let variants = ListVariant.resolve(query, lists: saved.lists("work"))
        XCTAssertEqual(variants.count, 1)
        let variant = try XCTUnwrap(variants.first)
        XCTAssertEqual(variant.recipe.page, list("42","MERGED").page)
        XCTAssertNil(variant.recipe.feed)
        let wrong = try await read(variant.recipe, ignored: true)
        let mixed = try await read(variant.recipe, mixed: true)
        XCTAssertThrowsError(try variant.checkedRows(wrong))
        XCTAssertThrowsError(try variant.checkedRows(mixed))
        let fresh = try await read(variant.recipe)
        let results = try variant.items(fresh, profile: .defaultProfile)
        XCTAssertEqual(results.map(\.title), ["Make offline edits sync on reconnect", "Restore scroll position after reload"])
        XCTAssertEqual(results.first?.action, .item("https://fixture.test/team/atlas/pull-requests/51"))
        let state = CommandPaletteState()
        state.query = query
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
        if let path = ProcessInfo.processInfo.environment["BOWSER_VARIANT_PREVIEW"] {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    func testNonPRListPreservesFixedSettings() async throws {
        func tickets(_ category: String, _ status: String) -> LearnedList {
            let page = URL(string: "https://example.test/help/tickets?category=\(category)&sort=recent&status=\(status)")!
            return LearnedList(id: UUID(), name: category, page: page, kind: "grid",
                               heading: "Tickets", route: "/help/tickets/", verified: Date())
        }
        let lists = [tickets("billing","pending"),tickets("delivery","resolved")]
        let matches = ListVariant.resolve("Find resolved billing tickets", lists: lists)
        XCTAssertEqual(matches.map { $0.recipe.page }, [tickets("billing","resolved").page])
        XCTAssertTrue(ListVariant.resolve("Find pending returns tickets", lists: lists).isEmpty)
    }

    func testScopeAndAmbiguity() async throws {
        let a = list("alex","merged")
        let b = list("michael-bennett","open")
        let c = list("michael-jones","open")
        let query = "show merged pull requests by Michael"
        XCTAssertEqual(ListVariant.resolve(query, lists: [a,b,c]).count, 2)
        XCTAssertEqual(ListVariant.resolve("Michael Bennett's merged PRs in atlas", lists: [a,b,c]).count, 1)
        for input in ["merged PRs", "unknown's merged PRs", "merged PRs by Michael in other", "merged PRs by Michael &delete=1"] {
            XCTAssertTrue(ListVariant.resolve(input, lists: [a,b]).isEmpty)
        }
        var stale = b
        stale.needsReview = true
        for other in [stale, list("michael","open",repo:"other"),list("michael","open",extra:"&state=open"),
                      list("michael","open",extra:"&q=foo"), list("michael","open",extra:"&view=mine")] {
            XCTAssertTrue(ListVariant.resolve(query, lists: [a,other]).isEmpty)
        }
    }
}
