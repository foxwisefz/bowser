import XCTest
import WebKit
import HistoryCore
@testable import Bowser

final class SavedTests: XCTestCase {
    func testOwnerAndCanonicalURL() throws {
        XCTAssertNil(SavedX.handle("x/likes"))
        XCTAssertEqual(SavedX.handle(" @Me "), "me")
        let posts = SavedX.Batch(account: "Me", posts: [
            .init(id: "123", author: "post", name: "Author", text: "test"),
            .init(id: "../../other", author: "post", name: "Bad", text: "test")
        ])
        XCTAssertThrowsError(try posts.records(for: "other", collection: .likes))
        let result = try posts.records(for: "me", collection: .likes)
        XCTAssertEqual(result.map(\.url), ["https://x.com/i/status/123"])
        XCTAssertEqual(result.first?.appearance, "Liked")
    }

    @MainActor func testCollectionReaderExcludesRecommendationsAndWrongAction() async throws {
        let page = WKWebView()
        let html = """
        <a data-testid="AppTabBar_Profile_Link" href="/me"></a>
        <div data-testid="primaryColumn">
          <article data-testid="tweet">
            <a href="/one/status/12"><time>Today</time></a>
            <div data-testid="tweetText">a tiny machine</div>
            <button data-testid="unlike"></button>
          </article>
          <article data-testid="tweet">
            <a href="/two/status/34"><time>Today</time></a>
            <button data-testid="removeBookmark"></button>
          </article>
          <article data-testid="tweet"><a href="/ad/status/56"><time>Today</time></a></article>
        </div>
        """
        page.loadHTMLString(html, baseURL: URL(string: "https://x.com/i/bookmarks"))
        for _ in 0..<100 where page.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        for collection in SavedX.Collection.allCases {
            let json = try await page.evaluateJavaScript(SavedX.extract(collection), in: nil, contentWorld: .defaultClient)
            let text = try XCTUnwrap(json as? String)
            let result = try JSONDecoder().decode(SavedX.Batch.self, from: Data(text.utf8))
            XCTAssertEqual(result.account, "me")
            XCTAssertEqual(result.posts.map(\.id), [collection == .likes ? "12" : "34"])
        }
    }

    @MainActor func testVirtualizedRowsAreKeptAndAccountChangesRejected() async throws {
        let page = WKWebView()
        page.loadHTMLString("""
        <a data-testid="AppTabBar_Profile_Link" href="/me"></a>
        <div data-testid="primaryColumn">
          <article data-testid="tweet"><a href="/a/status/1"><time>now</time></a>
          <button data-testid="unlike"></button></article>
        </div>
        """, baseURL: URL(string: "https://x.com/me/likes"))
        for _ in 0..<100 where page.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        let script = SavedX.collect(.likes, owner: "me")
        let initial = try await page.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        XCTAssertTrue(initial is NSNull)
        _ = try await page.evaluateJavaScript("document.querySelector('article a').href='/a/status/2'")
        var batch: SavedX.Batch?
        for _ in 0..<8 {
            if let json = try await page.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? String {
                batch = try JSONDecoder().decode(SavedX.Batch.self, from: Data(json.utf8))
                break
            }
        }
        XCTAssertEqual(batch?.posts.map(\.id), ["1","2"])
        _ = try await page.evaluateJavaScript("document.querySelector('a').href='/other'")
        let result = try await page.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        let json = try XCTUnwrap(result as? String)
        let changed = try JSONDecoder().decode(SavedX.Batch.self, from: Data(json.utf8))
        XCTAssertTrue(changed.posts.isEmpty)
        XCTAssertThrowsError(try changed.records(for: "me", collection: .likes))
    }

    func testReimportAndMergePreserveDateAndIndex() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, profile: "work")
        let then = Date(timeIntervalSince1970: 100)
        var row = HistoryRecord(url: "https://x.com/i/status/123", title: "Creator", text: "dough", appearance: "Liked", seen: then)
        try store.archive(row)
        row.seen = Date()
        row.appearance = "Bookmarked"
        try store.archive(row)
        try store.archive(row)
        let hits = try store.search("dough", embedding: nil)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.record.seen, then)
        XCTAssertEqual(hits.first?.record.appearance, "Bookmarked · Liked")
        XCTAssertEqual(try store.stats().records, 1)
        let other = try HistoryStore(directory: directory, profile: "personal")
        XCTAssertEqual(try other.stats().records, 0)
        try store.delete()
        XCTAssertEqual(try store.stats().records, 0)
    }
}
