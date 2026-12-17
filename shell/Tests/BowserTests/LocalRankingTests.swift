import XCTest
import BowserSurfaceKit
@testable import Bowser

@MainActor final class LocalRankingTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let query = "Show unresolved tickets"
    private func item(_ id: String, _ age: Double) -> HistorySearchItem {
        HistorySearchItem(id: id, url: "https://fixture.test/" + id, title: "Open issues",
                          snippet: "", seen: Date(timeIntervalSince1970: 48000 - age), image: nil, profile: "work")
    }

    func testFeedbackSurvivesRelaunchWithoutRawTextAndCanBeForgotten() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalRanking(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let a = item("one", 0), b = item("two", 1)
        await engine.record("work", kind: .history, query: query, first: a.url, chosen: b.url)
        let fresh = LocalRanking(root: root)
        let work = await fresh.history([a,b], account: "work", query: "Recall: " + query)
        let home = await fresh.history([a,b], account: "home", query: query)
        let similar = await fresh.history([a,b], account: "work", query: "Find unresolved tickets")
        XCTAssertEqual(work.first, b)
        XCTAssertEqual(similar.first, b)
        XCTAssertEqual(home.first, a)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("fixture.test") || text.contains("tickets") || text.contains("work"))
        }
        try await fresh.reset("work", kind: .history)
        let reset = await fresh.history([a,b], account: "work", query: query)
        XCTAssertEqual(reset.first, a)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testVerifiedChoicesRerankEligibleListsOnly() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalRanking(root: root)
        let a = LearnedList(id: UUID(), name: "Open issues", page: URL(string: "https://fixture.test/issues")!,
                            kind: "table", heading: "Issues", route: "/issues", verified: Date())
        var b = LearnedList(id: UUID(), name: a.name, page: a.page, kind: a.kind, heading: a.heading,
                            route: a.route, verified: .distantPast)
        func resolve() async -> [UUID] {
            await ListIntent.resolve(query, lists: [a,b], account: "work", ranking: engine).map(\.id)
        }
        await engine.record("work", kind: .list, query: query, first: a.id.uuidString, chosen: nil)
        await engine.record("work", kind: .list, query: query, first: a.id.uuidString, chosen: b.id.uuidString, verified: false)
        let before = await resolve()
        XCTAssertEqual(before, [a.id,b.id])
        await engine.record("work", kind: .list, query: query, first: a.id.uuidString, chosen: b.id.uuidString, verified: true)
        let after = await resolve()
        XCTAssertEqual(after, [b.id,a.id])
        b.needsReview = true
        let stale = await resolve()
        XCTAssertEqual(stale, [a.id])
        let stats = await engine.stats("work", kind: .list)
        XCTAssertEqual(stats, .init(first: 0, corrections: 2, successes: 1, failures: 1, ignored: 1))
        let separate = await engine.stats("work", kind: .history)
        XCTAssertEqual(separate.choices, 0)
    }

    func testSearchPreservesTimeBlocksAndNormalTimeline() {
        let a = item("one", 0), b = item("two", 1), c = item("three", 4000)
        let ranked = HistorySession.ranked([c,b,a])
        XCTAssertEqual(ranked.map(\.items), [[c],[b,a]])
        XCTAssertEqual(ranked.last?.latest, a.seen)
        XCTAssertEqual(ranked.last?.earliest, b.seen)
        XCTAssertEqual(HistorySession.group([c,b,a]).map(\.items), [[a,b],[c]])
    }

    func testForgettingOneResultRetainsOthers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalRanking(root: root)
        let items = [item("one", 0), item("two", 1), item("three", 3)]
        for page in items.dropFirst() {
            await engine.record("work", kind: .history, query: query, first: page.url, chosen: page.url)
        }
        await engine.forget("work", kind: .history, ids: [items[1].url])
        let fresh = LocalRanking(root: root)
        let ranked = await fresh.history(items, account: "work", query: query)
        XCTAssertEqual(ranked, [items[2], items[0], items[1]])
    }

    func testSentenceSimilarity() async throws {
        let engine = LocalRanking(root: root)
        let scores = await engine.scores("work", kind: .list, query: "Software development",
                                         candidates: [.init(id: "a", text: "Computer programming"),
                                                      .init(id: "b", text: "Banana smoothie")])
        guard scores != [0,0] else { throw XCTSkip("English sentence embeddings unavailable") }
        XCTAssertEqual(scores.count, 2)
        XCTAssertGreaterThan(scores.first ?? 0, scores.last ?? 0)
    }
}
