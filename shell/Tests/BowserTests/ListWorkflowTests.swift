import XCTest
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListWorkflowTests: XCTestCase {
    let account = "work"
    let window = UUID().uuidString
    let first = LearnedList(id: UUID(), name: "Open tickets", page: URL(string: "https://one.test/issues")!,
                            kind: "table", heading: "Issues", route: "/issues", verified: Date())
    let second = LearnedList(id: UUID(), name: "Failed builds", page: URL(string: "https://two.test/builds")!,
                             kind: "table", heading: "Builds", route: "/builds", verified: Date())
    func temporary() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testWindowTimingPersistenceAndDismissal() async throws {
        let root = temporary()
        let tracker = ListWorkflows(root: root)
        let other = UUID().uuidString
        let time = Date()
        let lists = [first,second]
        for _ in 0..<4 {
            try tracker.record(first.id, account: account, window: window, now: time)
            try tracker.record(second.id, account: account, window: other, now: time)
        }
        try tracker.record(second.id, account: account, window: window, now: time.addingTimeInterval(601))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try tracker.record(nil, account: account, window: window)
        func pair(_ engine: ListWorkflows) throws {
            try engine.record(first.id, account: account, window: window)
            try engine.record(second.id, account: account, window: window)
        }
        try pair(tracker)
        try pair(tracker)
        XCTAssertTrue(tracker.suggestions(account, available: lists).isEmpty)
        let fresh = ListWorkflows(root: root)
        try pair(fresh)
        try pair(fresh)
        let suggestions = fresh.suggestions(account, available: lists)
        XCTAssertEqual(suggestions.count, 1)
        let flow = try XCTUnwrap(suggestions.first)
        XCTAssertEqual(flow.title, "Open tickets → Failed builds")
        XCTAssertEqual(flow.count, 4)
        XCTAssertTrue(fresh.suggestions("personal", available: lists).isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let data = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertFalse(data.contains("one.test") || data.contains("tickets") || data.contains(account))
        try fresh.dismiss(flow, account: account)
        let restored = ListWorkflows(root: root)
        for _ in 0..<4 { try pair(restored) }
        XCTAssertTrue(restored.suggestions(account, available: lists).isEmpty)
        try restored.forget(account)
        for _ in 0..<3 { try pair(restored) }
        XCTAssertTrue(restored.suggestions(account, available: lists, now: time.addingTimeInterval(15*86400)).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testSiteConsentFailureAndForgetting() async throws {
        let library = ListLibrary(root: temporary())
        let learner = ListSuggestions(library: library)
        try library.replace([first,second], for: account)
        try learner.set(true, host: "one.test", account: account)
        func repeatPair(interrupted: Bool = false) {
            for _ in 0..<3 {
                learner.completed(first, account: account, window: window)
                if interrupted { learner.completed(nil, account: account, window: window) }
                learner.completed(second, account: account, window: window)
                if interrupted { learner.completed(nil, account: account, window: window) }
            }
        }
        repeatPair()
        try learner.set(true, host: "two.test", account: account)
        repeatPair(interrupted: true)
        XCTAssertTrue(learner.routines(account).isEmpty)
        repeatPair()
        XCTAssertEqual(learner.routines(account).count, 1)
        var stale = second
        stale.needsReview = true
        try library.replace([first,stale], for: account)
        XCTAssertTrue(learner.routines(account).isEmpty)
        try library.replace([first,second], for: account)
        try learner.set(false, host: "two.test", account: account)
        try learner.set(true, host: "two.test", account: account)
        XCTAssertTrue(learner.routines(account).isEmpty)
        repeatPair()
        try learner.forget(first, account: account)
        try library.save(first, account: account)
        XCTAssertTrue(learner.routines(account).isEmpty)
    }

    func testExplicitRunInterleavesAndStopsOnFailureOrRevocation() async throws {
        let flow = ListWorkflows.Suggestion(first: first, second: second, count: 3)
        let commands = [flow.id: flow.title + " — Workflow · " + flow.sources]
        XCTAssertEqual(PaletteSuggestions.actions(query: "workflow", commands: commands).first?.query, ":" + flow.id)
        let matches = PaletteSuggestions.results(query: "workflows", tabs: [], profile: account, active: nil, commands: commands)
        XCTAssertEqual(matches.first?.query, ":" + flow.id)
        var calls = [UUID]()
        func read(_ list: LearnedList) -> [ListWorkflows.Live] {
            calls.append(list.id)
            return ["a","b"].map { .init($0,"Detail","Live",.item(list.page.absoluteString + "/" + $0)) }
        }
        let rows = await ListWorkflows.run(flow, authorized: { true }, read: { read($0) })
        XCTAssertEqual(calls, [first.id,second.id])
        XCTAssertEqual(rows?.map(\.detail), [first,second,first,second].map { $0.name + " · Detail" })
        calls = []
        let revoked = await ListWorkflows.run(flow, authorized: { calls.isEmpty }, read: { read($0) })
        XCTAssertNil(revoked)
        XCTAssertEqual(calls, [first.id])
        calls = []
        let failed = await ListWorkflows.run(flow, authorized: { true }) { list in
            calls.append(list.id)
            return [.init("Sign in", "", "Source", .source(list.page.absoluteString))]
        }
        XCTAssertEqual(calls, [first.id])
        XCTAssertEqual(failed?.first?.action, .source(first.page.absoluteString))
        calls = []
        let stopped = Task { @MainActor in
            let response = await ListWorkflows.run(flow, authorized: { true }) { list in
                withUnsafeCurrentTask { $0?.cancel() }
                return read(list)
            }
            return response == nil
        }
        let cancelled = await stopped.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(calls, [first.id])
    }
}
