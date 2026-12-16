import XCTest
import WebKit
@testable import Bowser

@MainActor final class SiteActionTests: XCTestCase {
    let site = SiteService(website: "fixture.test", api: "api.fixture.test")

    func testObservedReadsStripUnapprovedData() async throws {
        _ = NSApplication.shared
        let web = WKWebView()
        web.loadHTMLString("<title>Fixture</title>", baseURL: URL(string: "https://fixture.test/"))
        for _ in 0..<100 {
            if web.title == "Fixture" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try await web.evaluateJavaScript("""
          performance.getEntriesByType = () => [
            {name:'https://api.fixture.test/items?private=value',initiatorType:'fetch'},
            {name:'https://other.test/second',initiatorType:'fetch'},
            {name:'https://api.fixture.test/third',initiatorType:'img'},
            {name:'https://api.fixture.test/unapproved',initiatorType:'xmlhttprequest'}]; true
          """, in: nil, in: .defaultClient)
        for enabled in [true,false] {
            let grant = SiteGrant(service: site, paths: ["/items","/second","/third"], observe: enabled)
            let observed = await grant.observed(in: web)
            XCTAssertEqual(observed, enabled ? ["/items"] : [])
        }
    }

    func testOnlyDeclaredReadsCanSend() async throws {
        let grant = SiteGrant(service: site, paths: ["/items", "/../other"], observe: false)
        let connection = try SiteConnection(grant: grant, email: "test", token: "fixture")
        let operation = SiteRead<[Int]>(service: site, path: "/items")
        let result = try await connection.read(operation) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "https://api.fixture.test/items")
            XCTAssertFalse(request.httpShouldHandleCookies)
            return (Data("[1]".utf8), 200)
        }
        XCTAssertEqual(result, [1])
        for path in ["/../other","/other","/items?delete"] {
            do {
                _ = try await connection.read(SiteRead<[Int]>(service: site, path: path)) { _ in
                    XCTFail("unexpected network request"); return (Data(), 200)
                }
                XCTFail()
            } catch SiteActionError.permission {}
        }
    }
}
