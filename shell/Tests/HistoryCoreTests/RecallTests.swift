import XCTest
@testable import HistoryCore

final class RecallTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    func testPostIdentityAndLegacyContent() throws {
        let store = try HistoryStore(directory: directory, profile: "work")
        let page = HistoryRecord(url: "https://x.com/home", title: "Home", text: "devices")
        try store.ingest(page)
        var item = HistoryRecord(url: "https://x.com/author/status/123", title: "Author @author",
                                 text: "physical devices", appearance: "X post")
        try store.ingest(item)
        let first = item.key
        item.seen.addTimeInterval(61)
        item.image = Data([1,2,3])
        XCTAssertEqual(first, item.key)
        try store.ingest(item)
        try store.visit(id: UUID().uuidString, record: item)
        let hits = try store.browse(query: "recall: devices")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.record.image, item.image)
        XCTAssertEqual(try XCTUnwrap(hits.first).record.seen.timeIntervalSince1970, item.seen.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(hits.first?.encounters?.count, 2)
        XCTAssertEqual(try store.browse(query: "recall:", before: Date()).count, 1)
        XCTAssertTrue(try store.browse(query: "recall:", host: "other.test").isEmpty)
        let other = try HistoryStore(directory: directory, profile: "personal")
        XCTAssertTrue(try other.browse(query: "recall:").isEmpty)
        try store.delete(key: first)
        XCTAssertTrue(try store.browse(query: "recall:").isEmpty)
        let old = HistoryRecord(url: item.url, title: "Home / X", text: "previously indexed devices")
        try store.ingest(old)
        XCTAssertEqual(try store.browse(query: "recall: devices").first?.record.text, old.text)
    }

    func testTextAndVisualRanking() throws {
        let store = try HistoryStore(directory: directory, profile: "example")
        var a = [Float](repeating: 0, count: HistoryModel.dimensions)
        a[0] = 1
        var b = a
        b[0] = 0; b[1] = 1
        for i in 1...3 {
            let post = HistoryRecord(url: "https://x.com/test/status/\(i)", title: "@test",
                                     text: i == 3 ? "different" : "physical devices", appearance: "X post")
            try store.ingest(post)
            try store.setEmbedding(for: post, text: i == 3 ? b : a, image: i == 1 ? a : b)
        }
        let query = try XCTUnwrap(RecallQuery("recall: physical devices avatar: Shakespeare"))
        XCTAssertEqual(query.visual, "Shakespeare")
        let natural = try XCTUnwrap(RecallQuery("Recall: physical devices from that guy with a Shakespeare profile pic on Twitter"))
        XCTAssertEqual(natural.text, query.text)
        XCTAssertEqual(natural.visual, query.visual)
        let results = try store.recall(query, textVector: a, imageVector: b)
        XCTAssertEqual(results.first?.record.url, "https://x.com/test/status/2")
    }

    func testAvoidPrivateSurfaces() throws {
        for url in ["https://x.com/messages/abc", "https://x.com/i/chat", "https://mail.google.com/mail/u/0/", "http://news.test"] {
            XCTAssertFalse(HistoryPolicy.allowsFeed(try XCTUnwrap(URL(string: url))))
        }
    }
}
