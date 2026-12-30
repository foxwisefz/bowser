import XCTest
import WebKit
@testable import Bowser

final class WatchWorkerTests: XCTestCase {
    @MainActor func testOnlyTargetSessionSurvivesPrivatePipe() async throws {
        let url = URL(string: "https://x.com/example/status/123")!
        let cookies = [".x.com", "x.com", "www.x.com", "notx.com", "x.com.example.org"].enumerated().flatMap { i, domain in
            HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie":
                "fixture\(i)=synthetic; Domain=\(domain); Path=/; Secure; HttpOnly"],
                for: URL(string: "https://\(domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))/")!)
        }
        XCTAssertEqual(cookies.count, 5)
        let payload = try WatchWorker.request(url, cookies: cookies)
        let (target, restored) = try WatchWorker.unpack(payload)
        XCTAssertEqual(target, url)
        XCTAssertEqual(Set(restored.map(\.name)), ["fixture0", "fixture1"])
        XCTAssertTrue(restored.allSatisfy { $0.isSecure && $0.isHTTPOnly && $0.path == "/" })
        let store = await PageWorker.temporaryStore(restored)
        XCTAssertFalse(store.isPersistent)
        let installed = await store.httpCookieStore.allCookies()
        XCTAssertEqual(Set(installed.map(\.name)), ["fixture0", "fixture1"])
        XCTAssertTrue(installed.allSatisfy { $0.isSecure && $0.isHTTPOnly })
        let other = await PageWorker.temporaryStore([])
        let isolated = await other.httpCookieStore.allCookies()
        XCTAssertTrue(isolated.isEmpty)
    }

    func testNoArbitraryNavigationOrOversizePayload() throws {
        for url in ["https://example.org/a","https://x.com/messages","http://x.com/a","https://x.com.evil.test/a"] {
            XCTAssertThrowsError(try WatchWorker.request(URL(string: url)!, cookies: []))
            let forged = try PropertyListSerialization.data(fromPropertyList: ["url":url,"cookies":[]], format:.binary, options:0)
            XCTAssertThrowsError(try WatchWorker.unpack(forged))
        }
        XCTAssertThrowsError(try WatchWorker.unpack(Data(count: PageWorker.maxInput + 1)))
    }

    func testWorkerReturnsErrorAndExitsForBadRequest() throws {
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Bowser")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))
        let process = Process()
        let data = try PageWorker.watch.exchange(process, executable, Data("invalid".utf8))
        let reply = try JSONDecoder().decode(WatchWorker.Reply.self, from: data)
        XCTAssertNil(reply.events)
        XCTAssertNotNil(reply.error)
        XCTAssertFalse(process.isRunning)
    }
}
