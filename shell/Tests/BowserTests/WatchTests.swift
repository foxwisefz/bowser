import SwiftUI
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
        let report = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 570),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        report.isReleasedWhenClosed = false
        report.contentView = NSHostingView(rootView: WatchBriefingsView(library: library, projectID: item.id) { _, _ in })
        report.center()
        report.makeKeyAndOrderFront(nil)
        defer { report.close() }
        try await Task.sleep(for: .seconds(ProcessInfo.processInfo.environment["WATCH_WAIT_FOR_MODEL"] == "1" ? 12 : 1))
        try await writeWindowPreview(report, to: home.appendingPathComponent("briefing.png"))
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

    func testBriefingsGroupChecksAndKeepUnrelatedEvidence() throws {
        let t = Date(timeIntervalSince1970: 3000)
        var project = WatchProject(name: "Example", sources: [
            WatchSource(url: "https://example.org"), WatchSource(url: "https://example.net")])
        let news = WatchEvent(url: "https://example.org/1", title: "Journal", body: "A sports update", kind: "Headline", captured: t)
        let post = WatchEvent(url: "https://example.org/2", title: "Team", body: "Example offers paid access", kind: "Post", published: .distantPast, captured: t)
        _ = project.finishCheck(index: 0, started: t, finished: t, manual: false, items: [news, post])
        _ = project.finishCheck(index: 1, started: t.addingTimeInterval(420), finished: t.addingTimeInterval(425), manual: false, items: [], error: "Offline")
        let cycle = try XCTUnwrap(project.cycles.first)
        let report = WatchBriefing(project: project, cycle: cycle)
        XCTAssertEqual(cycle.checks.count, 2)
        XCTAssertEqual(cycle.failures, 1)
        XCTAssertEqual(report.older, 1)
        XCTAssertEqual(report.other.map(\.id), [news.id])
        XCTAssertEqual(report.findings.first?.evidence.first?.id, post.id)
        let batch = UUID()
        for index in 0...1 {
            _ = project.finishCheck(index: index, started: t.addingTimeInterval(480), finished: t.addingTimeInterval(482), manual: true, items: [], batch: batch)
        }
        XCTAssertEqual(project.cycles.count, 2)
        let quiet = WatchBriefing(project: project, cycle: project.cycles[0])
        XCTAssertTrue(quiet.findings.isEmpty)
        XCTAssertTrue(quiet.changes.isEmpty)
        XCTAssertTrue(quiet.observations.isEmpty)
    }

    func testBriefingMetricsExcludeFutureAndMissingReadings() {
        let start = Date(timeIntervalSince1970: 500)
        let end = start.addingTimeInterval(30)
        let item = WatchEvent(url: "https://example.org", title: "Sample", body: "Test", kind: "Post", captured: .distantPast, metrics: [
            WatchReading(at: .distantPast, value: "100 views · 1 like"),
            WatchReading(at: start, value: "125 views · 2 likes"),
            WatchReading(at: end, value: "2 likes"),
            WatchReading(at: .distantFuture, value: "800 views")])
        let delta = item.change(during: start...end)
        XCTAssertTrue(delta?.contains("+25") == true)
        XCTAssertTrue(delta?.contains("+1") == true)
        XCTAssertFalse(delta?.contains("800") == true)
    }

    func testLegacyRecapAndHandleWhitespace() throws {
        var project = WatchProject(name: "Example", sources: [])
        var item = WatchEvent(url: "https://x.com/example/status/123", title: "Team", body: "Meet @example , our partner", kind: "Post", captured: Date())
        XCTAssertTrue(project.record(item))
        item.body = "Meet @example, our partner"
        XCTAssertFalse(project.record(item))
        let cycle = try XCTUnwrap(project.cycles.first)
        XCTAssertTrue(cycle.recap)
        XCTAssertEqual(WatchBriefing(project: project, cycle: cycle).added, 1)
        XCTAssertNil(project.runs)
    }

    func testLegacyDuplicatesAndPartialCoverage() throws {
        let t = Date(timeIntervalSince1970: 1_000_000)
        let source = WatchSource(url: "https://x.com/example")
        let earlier = WatchEvent(url: source.url + "/status/1", title: "@example", body: "Meet @guest , a new partner", kind: "Post", captured: t)
        let later = WatchEvent(url: earlier.url, title: earlier.title, body: "Meet @guest, a new partner", kind: "Post", captured: t.addingTimeInterval(3600))
        var project = WatchProject(name: "Example", sources: [source], events: [earlier, later])
        _ = project.finishCheck(index: 0, started: t.addingTimeInterval(7200), manual: true, items: [], error: "No access")
        XCTAssertEqual(project.cycles.count, 2)
        let recap = WatchBriefing(project: project, cycle: project.cycles[1])
        XCTAssertTrue(recap.findings.isEmpty)
        XCTAssertEqual(recap.other.map(\.id), [later.id])
        XCTAssertEqual(project.cycles[0].failures, 1)
    }
}
