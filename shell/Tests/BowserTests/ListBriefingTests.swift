import AppKit
import BowserSurfaceKit
import XCTest
@testable import Bowser

@MainActor final class ListBriefingTests: XCTestCase {
    let account = "work"
    let now = Date().addingTimeInterval(-300)

    func list(_ name: String, host: String) -> LearnedList {
        LearnedList(id: UUID(), name: name, page: URL(string: "https://" + host + "/lists/" + name)!,
                    kind: "table", heading: name, route: "/items/", verified: now)
    }

    func fixture(_ lists: [LearnedList]) throws -> (ListLibrary, ListSuggestions) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = ListLibrary(root: root)
        try library.replace(lists, for: account)
        let learner = ListSuggestions(library: library)
        for host in Set(lists.compactMap({ $0.page.host })) { try learner.set(true, host: host, account: account) }
        return (library, learner)
    }

    func row(_ list: LearnedList, _ id: Int, _ state: String = "open", review: Bool = false) -> LearnedList.Row {
        .init(title: "Private ticket " + String(id),
              url: URL(string: "/items/" + String(id), relativeTo: list.page)!.absoluteURL,
              state: state, needsReview: review)
    }

    func testSummarySurvivesRelaunchWithOnlyDerivedCounts() async throws {
        let a = list("Bugs", host: "a.test")
        let (library, learner) = try fixture([a])
        for (time, rows) in [(now, [row(a,1),row(a,2)]), (now.addingTimeInterval(5), [row(a,1,"resolved"),row(a,3,"failed")])] {
            let check = learner.compare(rows, list: a, account: account, started: time)
            learner.remember(check, list: a, account: account, host: nil, train: true)
        }
        let fresh = ListSuggestions(library: ListLibrary(root: library.root))
        let sources = fresh.briefing(account, host: nil, predicted: nil)
        let source = try XCTUnwrap(sources.first)
        XCTAssertEqual(source.summary, "1 new · 1 resolved · 1 left this view")
        XCTAssertEqual(source.attention, 1)
        XCTAssertEqual(source.date, now.addingTimeInterval(5))
        XCTAssertTrue(fresh.briefing("personal", host: nil, predicted: nil).isEmpty)
        let folder = library.root.appendingPathComponent("insights")
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let data = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(data.contains("Private") || data.contains("a.test") || data.contains("failed"))
        try fresh.resetWorkflows(account)
        XCTAssertFalse(fresh.canBrief(sources, account: account))
        XCTAssertNil(fresh.briefing(account, host: nil, predicted: nil).first?.date)
    }

    func testPersonalizationAndConsent() async throws {
        let a = (1...5).map { list("List" + String($0), host: "a.test") }
        let b = list("Releases", host: "b.test")
        let (_, learner) = try fixture(a + [b])
        let sources = learner.briefing(account, host: "a.test", predicted: a[4].id)
        XCTAssertEqual(sources.count, 4)
        XCTAssertEqual(sources.first?.id, a[4].id)
        XCTAssertEqual(sources[1].id, b.id)
        XCTAssertTrue(learner.canBrief(sources, account: account))
        try learner.mute(b, account: account)
        XCTAssertFalse(learner.canBrief(sources, account: account))
        XCTAssertFalse(learner.briefing(account, host: nil, predicted: nil).contains { $0.id == b.id })
        try learner.set(false, host: "a.test", account: account)
        XCTAssertTrue(learner.briefing(account, host: nil, predicted: nil).isEmpty)
    }

    func testPartialFailureDeduplicatesAndPrioritizesVerifiedItems() async throws {
        let a = list("Tickets", host: "a.test"), b = list("Builds", host: "b.test")
        let c = list("Reviews", host: "a.test")
        let (_, learner) = try fixture([a,b,c])
        let initial = learner.compare([row(a,1)], list: a, account: account, started: now)
        learner.remember(initial, list: a, account: account, host: nil, train: true)
        let sources = learner.briefing(account, host: nil, predicted: nil)
        var progress = [Int]()
        let result = await ListBriefing.run(sources, account: account, learner: learner,
            authorized: { learner.canBrief(sources, account: self.account) },
            progress: { n, _ in progress.append(n) }) { list in
                if list.id == b.id { throw SiteActionError.incomplete }
                if list.id == c.id { return [self.row(c,2,review:true)] }
                return [self.row(a,1),self.row(a,2),self.row(a,3,"failed"),self.row(a,4)]
            }
        let report = try XCTUnwrap(result)
        XCTAssertEqual(progress, [1,2,3])
        XCTAssertEqual(report.checks.count, 2)
        XCTAssertEqual(report.summaries.filter { $0.badge == "Check site" }.count, 1)
        XCTAssertEqual(report.results.dropFirst(3).map(\.badge), ["Failed","Review","New"])
        XCTAssertEqual(report.results.last?.action, .item(row(a,4).url.absoluteString))
        XCTAssertTrue(learner.canBrief(sources, account: account))
    }

    func testRevocationStopsBeforeNextSourceAndNeverCommits() async throws {
        let a = list("A", host: "a.test"), b = list("B", host: "b.test")
        let (_, learner) = try fixture([a,b])
        let sources = learner.briefing(account, host: nil, predicted: a.id)
        var calls = 0
        let report = await ListBriefing.run(sources, account: account, learner: learner,
            authorized: { learner.canBrief(sources, account: self.account) }, progress: { _,_ in }) { list in
                calls += 1
                try learner.set(false, host: "b.test", account: self.account)
                return [self.row(list, 1)]
            }
        XCTAssertNil(report)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(learner.briefing(account, host: nil, predicted: nil).first?.date)
    }

    func testBriefingWaitsForReturnAndOpensVerifiedHighlight() async throws {
        _ = NSApplication.shared
        let state = CommandPaletteState()
        state.commands = { ["briefing": "Catch me up — Check 2 lists"] }
        state.query = "catch me up"
        let renderer = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = renderer
        defer { window.close() }
        var selected = [String]()
        state.command = { selected.append($0) }
        renderer.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        XCTAssertTrue(selected.isEmpty)
        XCTAssertEqual(state.results[state.selected].query, ":briefing")
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertEqual(selected, ["briefing"])
        let action = CommandPaletteState.Live.Action.item("https://a.test/items/3")
        state.liveResults = [.init("Builds","Failed · a.test","Failed",action)]
        state.refresh()
        var opened: CommandPaletteState.Live.Action?
        state.choose = { opened = $0.live?.action }
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertEqual(opened, action)
    }

    func testPaletteKeepsWebSearchAvailable() async {
        for query in ["What needs my attention?", "catch me up", "briefing"] {
            let results = PaletteSuggestions.results(query: query, tabs: [], profile: account,
                                                      active: nil, commands: ["briefing": "Catch me up"])
            XCTAssertEqual(results.first?.query, ":briefing")
            XCTAssertTrue(results.contains { $0.query == query })
        }
    }
}
