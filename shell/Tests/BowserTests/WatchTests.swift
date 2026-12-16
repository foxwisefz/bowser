import XCTest
import WebKit
@testable import Bowser

@MainActor final class WatchTests: XCTestCase {
    func testVersionsAndArchive() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = WatchArchive(home: home, key: "one")
        var project = WatchProject(name: "Test", sources: [])
        var event = WatchEvent(url: "https://example.org", title: "Pricing", body: "One plan", kind: "Page", captured: Date())
        XCTAssertTrue(project.record(event))
        event.body = " One   plan "
        event.metrics = [WatchReading(at: Date(), value: "10 views")]
        XCTAssertFalse(project.record(event))
        XCTAssertFalse(project.record(event))
        XCTAssertEqual(project.events.first?.metrics.count, 1)
        event.id = UUID()
        event.body = "Two plans"
        event.captured.addTimeInterval(120)
        XCTAssertTrue(project.record(event))
        XCTAssertEqual(project.previous(event)?.body, "One plan")
        XCTAssertEqual(project.evidence(for: "two").first?.id, event.id)
        try archive.save(project)
        XCTAssertEqual(try archive.load().first?.markdown, project.markdown)
        XCTAssertTrue(try WatchArchive(home: home, key: "two").load().isEmpty)
        XCTAssertNil(archive.snapshot("../unsafe.jpg"))
        try archive.export(project, to: home)
    }

    func testSources() {
        for url in ["file:///etc", "http://example.org", "https://x.com/messages", "https://127.0.0.1", "https://x.com/i/bookmarks"] {
            XCTAssertNil(WatchSource.validated(url))
        }
        XCTAssertNotNil(WatchSource.validated("https://x.com/example/with_replies"))
    }

    func testRenderedPost() async throws {
        let web = WKWebView()
        web.loadHTMLString("""
        <article data-testid="tweet"><a href="/example/status/1"><time datetime="2026-01-01T00:00:00Z"></time></a>
        <span data-testid="tweetText">Launch</span><div role="group" aria-label="21 likes, 20 views"></div></article>
        """, baseURL: URL(string: "https://x.com"))
        for _ in 0..<50 where web.isLoading { try await Task.sleep(for: .milliseconds(100)) }
        let rows = try await WatchCollector.extract(web, social: true)
        XCTAssertEqual(rows.first?.body, "Launch")
        XCTAssertEqual(rows.first?.metrics, "21 likes · 20 views")
    }

    func testOptInLiveCheck() async throws {
        guard let path = ProcessInfo.processInfo.environment["WATCH_LIVE_URL"],
              let url = WatchSource.validated(path) else { throw XCTSkip("Requires an explicit live source") }
        let result = try await WatchCollector(target: url).collect(WatchSource(url: path), profile: .defaultProfile)
        print("WATCH captured", result.0.count, result.0.first?.title ?? "")
        XCTAssertFalse(result.0.isEmpty)
    }

    func testOptInWindow() async throws {
        guard let path = ProcessInfo.processInfo.environment["WATCH_PREVIEW"] else { throw XCTSkip("Optional preview") }
        let home = URL(fileURLWithPath: path)
        let library = WatchLibrary(profile: .defaultProfile, home: home)
        let item = try XCTUnwrap(library.projects.first)
        try item.markdown.write(to: home.appendingPathComponent("Foil.md"), atomically: true, encoding: .utf8)
        let window = WatchCenter.makeWindow(library, suggested: nil)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        try await writeWindowPreview(window, to: home.appendingPathComponent("watch.png"))
    }

    func testNews() throws {
        let url = try XCTUnwrap(WatchSource.newsURL("launch & research"))
        XCTAssertTrue(url.absoluteString.contains("%26"))
        let sample = """
        <rss><channel><item><title>A &amp; B</title><source>Journal</source>
        <link>https://news.google.com/rss/articles/one</link>
        <pubDate>Tue, 08 Dec 2026 19:34:51 GMT</pubDate></item>
        <item><title>Unsafe</title><link>file:///tmp/a</link></item></channel></rss>
        """
        let events = try WatchNews(source: url.absoluteString).parse(Data(sample.utf8))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.body, "A & B")
        XCTAssertEqual(events.first?.published?.ISO8601Format(), "2026-12-08T19:34:51Z")
    }

    func testPostPreview() {
        var project = WatchProject(name: "Sample", sources: [])
        var item = WatchEvent(url: "https://x.com/example/status/1", title: "@example", body: "Just announced…", kind: "Post", captured: Date())
        project.record(item)
        item.body = "Just announced today"
        XCTAssertFalse(project.record(item))
        XCTAssertEqual(project.events.first?.body, item.body)
    }

    func testRecoveryPreservesGapAndOriginalText() {
        var source = WatchSource(url: "https://example.org")
        source.failed("Timed out", at: Date())
        source.failed("Timed out", at: Date())
        source.error = nil
        XCTAssertEqual(source.gaps?.count, 1)
        XCTAssertTrue(WatchProject(name: "Project", sources: [source]).markdown.contains("Timed out"))
        let banner = String(repeating: "This is a scrolling banner on a web page. ", count: 10)
        let item = WatchEvent(url: source.url, title: "News", body: banner + "\nA new release", kind: "Page", captured: Date())
        XCTAssertEqual(item.readingText, "A new release")
        XCTAssertTrue(item.body.contains(banner))
    }

    func testChecksAreReviewableUntilAcknowledged() throws {
        let now = Date(timeIntervalSince1970: 10000)
        let source = WatchSource(url: "https://example.org", checked: now, success: now)
        var project = WatchProject(name: "Sample", sources: [source])
        XCTAssertEqual(project.nextCheck, now.addingTimeInterval(3600))
        var item = WatchEvent(url: source.url, title: "Sample", body: "Hello", kind: "Post",
                              published: now.addingTimeInterval(-86400), captured: now)
        let first = project.finishCheck(index: 0, started: now, finished: now, manual: true, items: [item])
        XCTAssertEqual(first.added, [item.id])
        XCTAssertEqual(first.earlier, 1)
        XCTAssertTrue(first.manual)
        item.metrics = [WatchReading(at: now, value: "10 likes · 25 views")]
        let second = project.finishCheck(index: 0, started: now, manual: false, items: [item])
        XCTAssertEqual(second.updated, [item.id])
        XCTAssertEqual(project.pendingItems.count, 1)
        XCTAssertEqual(project.digest, "1 post")
        project.reviewed()
        item.metrics = [WatchReading(at: now, value: "10 likes")]
        let partial = project.finishCheck(index: 0, started: now, manual: false, items: [item])
        XCTAssertTrue(partial.updated.isEmpty)
        XCTAssertTrue(project.pendingItems.isEmpty)
        item.metrics = [WatchReading(at: now, value: "11 likes")]
        _ = project.finishCheck(index: 0, started: now, manual: false, items: [item])
        let restored = try JSONDecoder().decode(WatchProject.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(restored.digest, "1 updated")
        XCTAssertEqual(restored.pendingItems.first?.engagementChange, "+1 like")
        XCTAssertEqual(restored.runs?.count, 4)
        XCTAssertEqual(restored.pendingItems.first?.id, item.id)
    }

    func testFailuresDoNotErasePreviousResults() {
        let start = Date(timeIntervalSince1970: 200)
        let end = start.addingTimeInterval(30)
        var project = WatchProject(name: "Sample", sources: [WatchSource(url: "https://example.org", success: start)])
        let run = project.finishCheck(index: 0, started: start, finished: end, manual: false, items: [], error: "Timed out")
        XCTAssertEqual(run.error, "Timed out")
        XCTAssertEqual(project.sources[0].success, start)
        XCTAssertEqual(project.nextCheck, end.addingTimeInterval(3600))
        project.paused = true
        XCTAssertNil(project.nextCheck)
        project.paused = false
        project.sources[0].enabled = false
        XCTAssertNil(project.nextCheck)
    }
}
