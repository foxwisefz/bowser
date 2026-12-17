import XCTest
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListInsightsTests: XCTestCase {
    let list = LearnedList(id: UUID(), name: "Releases", page: URL(string: "https://fixture.test/releases")!,
                           kind: "table", heading: "Releases", route: "/releases", verified: Date())
    let account = "work"
    let now = Date(timeIntervalSince1970: 1_780_000_000)
    func temporary() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func row(_ id: Int, _ state: String = "open", review: Bool = false) -> LearnedList.Row {
        .init(title: "Private release \(id)", url: list.page.appendingPathComponent(String(id)), state: state, needsReview: review)
    }
    func testFingerprintDiffAndPreviewDoNotAdvanceBaseline() async throws {
        let root = temporary()
        let engine = ListInsights(root: root)
        let original = [row(1),row(2),row(3),row(4)]
        let initial = try XCTUnwrap(engine.compare(original, list: list, account: account, now: now))
        XCTAssertNil(initial.summary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try engine.remember(initial, list: list, account: account, host: nil, train: true)
        let bytes = try String(contentsOf: XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first), encoding: .utf8)
        for text in ["fixture.test","Private release","open","work"] { XCTAssertFalse(bytes.contains(text)) }
        let restored = ListInsights(root: root)
        XCTAssertNil(restored.compare([], list: list, account: account))
        XCTAssertNil(restored.compare([row(1),row(1)], list: list, account: account))
        let update = [row(1),row(2,"resolved"),row(3, review: true),row(5)]
        let diff = try XCTUnwrap(restored.compare(update, list: list, account: account, now: now.addingTimeInterval(500)))
        XCTAssertEqual(diff.summary, "1 new · 1 changed · 1 resolved · 1 left this view")
        XCTAssertEqual(diff.badges[row(3).url.absoluteString], "Changed")
        XCTAssertEqual(diff.badges[row(2).url.absoluteString], "Resolved")
        XCTAssertEqual(diff.badges[row(5).url.absoluteString], "New")
        XCTAssertNil(restored.compare(update, list: list, account: "other")?.summary)
        XCTAssertEqual(restored.compare(update, list: list, account: account)?.badges, diff.badges)
        let rendered = diff.display(ListLibrary.liveRows(update, recipe: list, profile: .defaultProfile))
        XCTAssertEqual(rendered.map(\.badge), ["Resolved","Changed","New","Live","Source"])
        XCTAssertEqual(rendered[0].action, .item(row(2).url.absoluteString))
        try restored.remember(diff, list: list, account: account, host: nil, train: false)
        try restored.remember(initial, list: list, account: account, host: nil, train: true)
        XCTAssertEqual(restored.compare(update.reversed(), list: list, account: account)?.summary, "No changes since last check")
        try restored.forget(account, ids: [list.id])
        try restored.remember(diff, list: list, account: account, host: nil, train: true)
        XCTAssertNil(restored.compare(update, list: list, account: account)?.summary)
    }

    func testTimeSiteFrequencyAndFeedback() async throws {
        let root = temporary()
        let engine = ListInsights(root: root)
        func check(_ offset: Double) throws {
            let result = try XCTUnwrap(engine.compare([row(1)], list: list, account: account, now: now.addingTimeInterval(offset)))
            try engine.remember(result, list: list, account: account, host: "fixture.test", train: true)
        }
        func predict(_ host: String?, _ offset: Double = 0) -> ListInsights.Prediction? {
            engine.predict([list], account: account, host: host, after: nil, flows: [], now: now.addingTimeInterval(offset))
        }
        for offset in [-172800.0,-172799,-172798] { try check(offset) }
        XCTAssertNil(predict("fixture.test"))
        try check(-86400)
        try check(0)
        XCTAssertEqual(predict(nil)?.list.id, list.id)
        XCTAssertNil(predict(nil, 21600))
        XCTAssertEqual(predict("fixture.test",21600)?.list.id, list.id)
        XCTAssertNil(engine.predict([list], account: "other", host: "fixture.test", after: nil, flows: [], now: now))
        try engine.mute(list.id, account: account, now: now)
        XCTAssertNil(ListInsights(root: root).predict([list], account: account, host: "fixture.test", after: nil, flows: [], now: now))
        XCTAssertNil(predict(nil, 16*86400))
    }

    func testSequenceRequiresOptInAndSameWindow() async throws {
        let library = ListLibrary(root: temporary())
        let learner = ListSuggestions(library: library)
        let other = LearnedList(id: UUID(), name: "Notes", page: URL(string:"https://other.test/notes")!,
                                kind:"table", heading:"Notes", route:"/notes", verified: now)
        try library.replace([list,other], for: account)
        XCTAssertNil(learner.compare([row(1)], list: list, account: account, started: now))
        for host in ["fixture.test","other.test"] { try learner.set(true, host: host, account: account) }
        for _ in 0..<3 {
            learner.completed(list, account: account, window: "w")
            learner.completed(other, account: account, window: "w")
        }
        learner.completed(list, account: account, window: "w")
        XCTAssertEqual(learner.prediction(account, host: nil, window: "w")?.list.id, other.id)
        XCTAssertNil(learner.prediction(account, host: nil, window: "another"))
        try learner.mute(other, account: account)
        XCTAssertNil(learner.prediction(account, host: nil, window: "w"))
        let check = learner.compare([row(1)], list: list, account: account, started: now)
        learner.remember(check, list: list, account: account, host: nil, train: true)
        try learner.set(false, host:"fixture.test", account:account)
        try learner.set(true, host:"fixture.test", account:account)
        XCTAssertNil(learner.compare([row(2)], list: list, account:account, started: Date())?.summary)
    }

    func testOptionReturnOnlyMutesSelectedPrediction() async throws {
        _ = NSApplication.shared
        let state = CommandPaletteState()
        let key = "list-" + list.id.uuidString
        state.suggestedCommand = key
        state.commands = { [key: "Releases — Often checked here"] }
        var calls = [String]()
        state.command = { calls.append($0) }
        let view = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        let index = try XCTUnwrap(state.results.firstIndex { $0.query == ":" + key })
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        func findTable(_ node: NSView) -> NSTableView? {
            if let table = node as? NSTableView { return table }
            for child in node.subviews { if let table = findTable(child) { return table } }
            return nil
        }
        let table = try XCTUnwrap(findTable(view))
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        XCTAssertTrue(view.performKeyEquivalent(with: event))
        XCTAssertEqual(calls, ["mute-" + key])
    }
}
