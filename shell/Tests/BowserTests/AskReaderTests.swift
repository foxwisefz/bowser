import XCTest
import WebKit
@testable import Bowser

@MainActor final class AskReaderTests: XCTestCase {
    func testWebKitRecognizesNavigationChecks() {
        let reader = AskReader()
        XCTAssertTrue(reader.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")))
        XCTAssertTrue(reader.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationResponse:decisionHandler:")))
    }

    func testDestinationLimits() {
        let root = URL(string: "https://example.com/pr/356")!
        XCTAssertTrue(AskReader.allowed(URL(string: "https://example.com/deployments")!, from: root))
        for url in ["http://example.com/", "https://other.example.com/", "https://example.com:444/",
                    "https://user@example.com/", "https://example.com/%6Cogout", "https://example.com/?action=delete"] {
            XCTAssertFalse(AskReader.allowed(URL(string: url)!, from: root), url)
        }
    }

    func testVisibleLinksAndBackgroundRead() async throws {
        _ = NSApplication.shared
        let root = URL(string: "https://example.com/pr/356")!
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        page.loadHTMLString("""
            <title>Pull request</title><h1>Merged</h1>
            <a href="/">Deployments</a><a href="/" >Duplicate</a><a href="/logout">Leave</a>
            <a href="https://other.example.com/">Other</a><a hidden href="/secret">Hidden</a>
            <a download href="/file">File</a><a href="/hidden" style="opacity:0">Hidden</a>
            """, baseURL: root)
        for _ in 0..<100 {
            if !page.isLoading && page.title == "Pull request" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let reader = AskReader()
        var visits = [URL]()
        func follow(_ id: Int) async throws -> [String: Any] {
            try await reader.read(id, original: page, root: root, progress: { _ in }, visited: { visits.append($0.id) })
        }
        let result = try await follow(0)
        XCTAssertTrue((result["text"] as? String)?.contains("Merged") == true)
        let links = try XCTUnwrap(result["links"] as? [[String: Any]])
        XCTAssertEqual(links.compactMap { $0["label"] as? String }, ["Deployments"])
        do { _ = try await follow(2); XCTFail("Unobserved link") } catch {}
        if ProcessInfo.processInfo.environment["BOWSER_TEST_PUBLIC_LINK"] == "1" {
            let next = try await follow(1)
            let body = try XCTUnwrap(next["text"] as? String)
            XCTAssertFalse(body.isEmpty)
            XCTAssertFalse(body.contains("Merged"))
            XCTAssertEqual(next["url"] as? String, "https://example.com/")
            XCTAssertEqual(visits.map(\.absoluteString), ["https://example.com/"])
        }
        XCTAssertEqual(page.url, root)
        XCTAssertEqual(page.title, "Pull request")
        reader.stop()
        do { _ = try await follow(1); XCTFail("Cancelled reader") } catch {}
    }
}
