import XCTest
import WebKit
import HistoryCore
@testable import Bowser

final class SavedTests: XCTestCase {
    func testXHistoryRedirectsStayInTheRequestedCollection() throws {
        for (route, expected) in [
            ("/i/history", SavedX.Collection.bookmarks), ("/i/bookmarks", .bookmarks),
            ("/i/history/likes", .likes), ("/Me/likes", .likes)
        ] {
            let url = try XCTUnwrap(URL(string: "https://x.com" + route))
            XCTAssertEqual(SavedX.Collection.allCases.filter { $0.accepts(url, owner: "me") }, [expected])
        }
        for raw in ["https://x.com/i/history/views", "https://x.com/i/history?tab=views",
                    "https://x.com/other/likes", "https://example.org/i/history", "http://x.com/i/history",
                    "https://x.com/i/history/likes/search", "https://x.com/home"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(SavedX.Collection.allCases.contains { $0.accepts(url, owner: "me") })
        }
    }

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
          <article data-testid="tweet">
            <a href="https://example.com/a/status/98"><time>Today</time></a><button data-testid="unlike"></button>
          </article>
          <div data-testid="placementTracking"><article data-testid="tweet">
            <a href="/ad/status/77"><time>Today</time></a><button data-testid="removeBookmark"></button>
          </article></div>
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
        _ = try await page.evaluateJavaScript("document.querySelector('a').href = 'https://elsewhere.test/me'")
        let forged = try await page.evaluateJavaScript(SavedX.extract(.likes), in: nil, contentWorld: .defaultClient)
        XCTAssertTrue(forged is NSNull)
    }

    // No new cards exist until WebKit delivers a frame after each scroll.
    // The first screen is recycled and there's a loading pause midway.
    @MainActor func testScrollingReachesRecycledBookmarks() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.preferences.inactiveSchedulingPolicy = .none
        config.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1440, height: 1100), configuration: config)
        let host = SiteSessionReader.renderHost(for: page)
        defer { host.close() }
        XCTAssertEqual(host.alphaValue, 0)
        XCTAssertTrue(host.ignoresMouseEvents)
        XCTAssertFalse(host.isKeyWindow)
        page.loadHTMLString("""
        <a data-testid="AppTabBar_Profile_Link" href="/me"></a>
        <div data-testid="primaryColumn" style="height:900px;overflow-y:auto">
          <div id="feed" style="height:2700px"></div>
          <div role="progressbar"></div>
        </div>
        <script>
          const feed = document.getElementById('feed'), host = feed.parentElement;
          function draw() {
            const first = Math.floor(host.scrollTop / 300);
            const count = Math.min(5, feed.clientHeight / 300 - first);
            feed.innerHTML = Array.from({length:count}, (_,n) =>
              '<article data-testid="tweet"><a href="/user/status/' + (first+n+1) +
              '"><time>now</time></a><button data-testid="removeBookmark"></button></article>').join('');
            if(first >= 6 && host.lastElementChild !== feed) {
              setTimeout(() => {
                if (host.lastElementChild === feed) return;
                host.lastElementChild.remove();
                feed.style.height = '27300px';
                requestAnimationFrame(draw);
              }, 950);
            }
          }
          host.onscroll = () => requestAnimationFrame(draw);
          draw();
        </script>
        """, baseURL: URL(string: "https://x.com/i/bookmarks"))
        for _ in 0..<100 where page.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        for index in 0...1 {
            let script = SavedX.collect(.bookmarks, owner: "me", page: index)
            var batch: SavedX.Batch?
            for _ in 0..<110 {
                if let json = try await page.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? String {
                    batch = try JSONDecoder().decode(SavedX.Batch.self, from: Data(json.utf8))
                    break
                }
                try await Task.sleep(for: .milliseconds(75))
            }
            XCTAssertEqual(batch?.posts.map(\.id), (index == 0 ? 1...80 : 81...91).map(String.init))
            XCTAssertEqual(batch?.hasMore, index == 0)
        }
    }

    @MainActor func testVirtualizedRowsAreKeptAndAccountChangesRejected() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.preferences.inactiveSchedulingPolicy = .none
        config.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1440, height: 1100), configuration: config)
        let host = SiteSessionReader.renderHost(for: page)
        defer { host.close() }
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
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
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

    @MainActor func testQuotedPostIsSearchableUnderOneBookmark() async throws {
        let page = WKWebView()
        page.loadHTMLString("""
        <button data-testid="SideNav_AccountSwitcher_Button">Me @owner</button>
        <div data-testid="primaryColumn">
          <article data-testid="tweet">
            <div data-testid="User-Name"><span>First</span> @one</div>
            <a href="/one/status/123/"><time>now</time></a>
            <div data-testid="tweetText">Worth reading</div>
            <article data-testid="tweet">
              <div data-testid="User-Name"><span>Second</span> @two · Today</div>
              <a href="/two/status/456"><time>now</time></a>
              <div data-testid="tweetText">A tiny optical computer</div>
              <button data-testid="unlike"></button>
              <button data-testid="removeBookmark"></button>
            </article>
            <div data-testid="tweetPhoto"><img alt="A blue circuit board"></div>
            <button data-testid="removeBookmark"></button>
          </article>
        </div>
        """, baseURL: URL(string: "https://x.com/i/history"))
        for _ in 0..<100 where page.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        let value = try await page.evaluateJavaScript(SavedX.extract(.bookmarks), in: nil, contentWorld: .defaultClient)
        let batch = try JSONDecoder().decode(SavedX.Batch.self, from: Data(try XCTUnwrap(value as? String).utf8))
        let rows = try batch.records(for: "owner", collection: .bookmarks)
        XCTAssertEqual(rows.map(\.url), ["https://x.com/i/status/123"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.title, "First @one")
        XCTAssertEqual(row.text, "Worth reading\nSecond @two\nA tiny optical computer\nA blue circuit board")
        let unliked = try await page.evaluateJavaScript(SavedX.extract(.likes), in: nil, contentWorld: .defaultClient)
        XCTAssertTrue(unliked is NSNull)
        _ = try await page.evaluateJavaScript("""
          document.body.insertAdjacentHTML('afterbegin','<a data-testid="AppTabBar_Profile_Link" href="/someoneElse"></a>')
        """)
        let switching = try await page.evaluateJavaScript(SavedX.identity, in: nil, contentWorld: .defaultClient)
        XCTAssertTrue(switching is NSNull)
    }

    func testReimportAndMergePreserveDateAndIndex() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, profile: "work")
        let then = Date(timeIntervalSince1970: 100)
        var row = HistoryRecord(url: "https://x.com/i/status/123", title: "Creator", text: "dough", appearance: "Liked", seen: then)
        try store.archive([row])
        row.seen = Date()
        row.appearance = "Bookmarked"
        try store.archive([row])
        try store.archive([row])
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
