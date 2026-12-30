import SwiftUI
import WebKit
import XCTest
import HistoryCore
import BowserSurfaceKit
@testable import Bowser

@MainActor final class SavedLibraryTests: XCTestCase {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "SavedTests." + UUID().uuidString
        let preferences: UserDefaults
        let client: HistoryWorkerClient

        init(model: URL? = nil) {
            preferences = UserDefaults(suiteName: suite)!
            let executable = Bundle(for: SavedLibraryTests.self).bundleURL.deletingLastPathComponent()
                .appendingPathComponent("BowserHistoryWorker")
            client = HistoryWorkerClient(directory: directory, model: model ?? directory.appendingPathComponent("none"),
                                         executable: executable, saved: true)
        }

        func dispose() {
            client.stop()
            preferences.removePersistentDomain(forName: suite)
            if FileManager.default.fileExists(atPath: directory.path) { try? FileManager.default.removeItem(at: directory) }
        }
    }

    private static let post = SavedX.Batch.Post(id: "100", author: "jo", name: "Jo Mahoney",
        text: "Foldable handhelds, real buttons, and the return of the pocket computer.")
    private static let bread = SavedX.Batch.Post(id: "101", author: "dahlia", name: "Dahlia Lee",
        text: "Let the sourdough ferment overnight before shaping. A warm kitchen can cut that time in half.")

    func testMobileChangeAppearsOnNextCheckAndSurvivesRestartAndUnlike() async throws {
        let fixture = Fixture()
        defer { fixture.dispose() }
        final class Phone { var posts = [SavedX.Batch.Post]() }
        let phone = Phone()
        var calls = [SavedX.Check]()
        let reader: SavedLibrary.Reader = { check, _ in
            calls.append(check)
            switch check {
            case .identify: return .init(account: "ME", posts: [])
            case .read(_, let handle): return .init(account: handle, posts: phone.posts)
            }
        }
        let source = SavedLibrary(.main, defaults: fixture.preferences, worker: fixture.client, read: reader)
        XCTAssertFalse(source.due(at: .distantFuture, lowPower: false))
        await source.refresh()
        XCTAssertTrue(calls.isEmpty)
        await source.identify()
        XCTAssertEqual(source.detected, "me")
        XCTAssertEqual(calls, [.identify])
        XCTAssertNil(source.connection)
        await source.connect([], automatic: true)
        XCTAssertNil(source.connection)
        await source.connect([.likes, .bookmarks], automatic: true)
        XCTAssertEqual(calls, [.identify, .read(.likes, "me"), .read(.bookmarks, "me")])
        let t = try XCTUnwrap(source.connection?.lastAttempt)
        XCTAssertFalse(source.due(at: t.addingTimeInterval(899), lowPower: false))
        XCTAssertTrue(source.due(at: t.addingTimeInterval(900), lowPower: false))
        XCTAssertFalse(source.due(at: t.addingTimeInterval(900), lowPower: true))
        XCTAssertTrue(source.due(at: t.addingTimeInterval(3600), lowPower: true))
        XCTAssertEqual(source.count, 0)

        phone.posts = [Self.post]
        await source.refresh()
        XCTAssertEqual(source.connection?.newCount, 1)
        XCTAssertEqual(source.count, 1)
        for kind in SavedX.Collection.allCases {
            let result = try await source.results(for: "handhelds", collection: kind)
            XCTAssertEqual(result.hits.first?.record.appearance, "Bookmarked · Liked")
            XCTAssertEqual(result.hits.first?.record.url, "https://x.com/i/status/100")
        }
        let matches = await CommandBar.savedResults(in: source, for: "handhelds")
        XCTAssertEqual(matches.map(\.action), [.savedPost("https://x.com/i/status/100"), .saved])
        let missing = await CommandBar.savedResults(in: source, for: "a missing phrase")
        XCTAssertEqual(missing.map(\.action), [.saved])
        await source.refresh()
        XCTAssertEqual(source.connection?.newCount, 0)
        fixture.client.stop()
        phone.posts = []
        let next = SavedLibrary(.main, defaults: fixture.preferences, worker: fixture.client, read: reader)
        XCTAssertEqual(next.account, "me")
        await next.refresh()
        let hits = try await next.results(for: "@jo")
        XCTAssertEqual(hits.hits.count, 1)
        next.automatic = false
        XCTAssertFalse(next.due(at: .distantFuture, lowPower: false))
        next.search()
        for _ in 0..<100 where next.searching { try await Task.sleep(for: .milliseconds(25)) }
        let item = try XCTUnwrap(next.items.first)
        await next.forget(item)
        phone.posts = [Self.post]
        await next.refresh()
        let removed = try await next.results(for: "")
        XCTAssertTrue(removed.hits.isEmpty)
        await next.disconnect()
        XCTAssertNil(next.connection)
        await next.identify()
        await next.connect([.bookmarks], automatic: false)
        XCTAssertEqual(next.count, 1, "Erase clears local exclusions too")
        XCTAssertEqual(calls.suffix(2), [.identify, .read(.bookmarks, "me")])
        let likes = try await next.results(for: "", collection: .likes)
        XCTAssertTrue(likes.hits.isEmpty)
    }

    func testChangedAccountAbortsBothCollectionsAndFailuresPreserveArchive() async throws {
        let f = Fixture()
        defer { f.dispose() }
        final class Session { var mode = 0 }
        let session = Session()
        let source = SavedLibrary(.main, defaults: f.preferences, worker: f.client) { check, _ in
            if check == .read(.bookmarks, "me") {
                if session.mode == 1 { return .init(account: "other", posts: [Self.bread]) }
                if session.mode == 2 { throw URLError(.timedOut) }
            }
            return .init(account: "me", posts: session.mode == 0 ? [Self.post] : [Self.bread])
        }
        await source.identify()
        await source.connect([.likes, .bookmarks], automatic: true)
        XCTAssertEqual(source.count, 1)
        session.mode = 1
        await source.refresh()
        XCTAssertTrue(source.connection?.needsSignIn == true)
        XCTAssertFalse(source.due(at: .distantFuture, lowPower: false))
        let old = try await source.results(for: "")
        XCTAssertEqual(old.hits.map(\.record.text), [Self.post.text])
        session.mode = 2
        await source.refresh()
        XCTAssertEqual(source.connection?.failed, [.bookmarks])
        XCTAssertEqual(source.count, 2)
        XCTAssertTrue(source.due(at: .distantFuture, lowPower: false))
        let likes = try await source.results(for: "sourdough", collection: .likes)
        XCTAssertEqual(likes.hits.first?.record.appearance, "Liked")
        let books = try await source.results(for: "sourdough", collection: .bookmarks)
        XCTAssertTrue(books.hits.isEmpty)
    }

    func testArchivePaginationFiltersAndRollback() throws {
        let f = Fixture()
        defer { f.dispose() }
        let store = try HistoryStore(directory: f.directory, profile: "home/x/me")
        let first = HistoryRecord(url: "https://x.com/i/status/1", title: "Other", text: "alpha", appearance: "Liked",
                                  seen: Date(timeIntervalSince1970: 10))
        let batch = (2...150).map {
            HistoryRecord(url: "https://x.com/i/status/\($0)", title: "Creator", text: "alpha \($0)", appearance: "Bookmarked",
                          seen: Date(timeIntervalSince1970: TimeInterval($0)))
        }
        var bad = first
        bad.url = "javascript:alert(0)"
        XCTAssertThrowsError(try store.archive([first, bad]))
        XCTAssertEqual(try store.stats().records, 0)
        XCTAssertEqual(try store.archive([first] + batch), 150)
        XCTAssertEqual(try store.search("", embedding: nil, limit: 40, offset: 120).count, 30)
        XCTAssertEqual(try store.search("alpha", embedding: nil, collection: "Liked").first?.record, first)
        XCTAssertEqual(try store.search("", embedding: nil, collection: "Liked").first?.record, first)
        let vector = [Float](repeating: 1, count: HistoryModel.dimensions)
        try store.setEmbedding(for: first, text: vector, image: nil)
        XCTAssertEqual(try store.search("zeta", embedding: vector, collection: "Liked").first?.record, first)
        XCTAssertTrue(try store.search("zeta", embedding: vector, collection: "Bookmarked").isEmpty)
        XCTAssertEqual(try store.archive([first] + batch), 0)
        XCTAssertEqual(try store.stats().pending, 149)
        let other = try HistoryStore(directory: f.directory, profile: "home/x/someone")
        XCTAssertEqual(try other.stats().records, 0)
        try store.eraseSaved()
        XCTAssertTrue(try store.search("alpha", embedding: nil).isEmpty)
    }

    func testChangingSourcesKeepsOldSavesAndReadsOnlyTheSelection() async throws {
        let fixture = Fixture()
        defer { fixture.dispose() }
        var checks = [SavedX.Check]()
        let source = SavedLibrary(.main, defaults: fixture.preferences, worker: fixture.client) { check, _ in
            checks.append(check)
            switch check {
            case .identify: return .init(account: "me", posts: [])
            case .read(let kind, _): return .init(account: "me", posts: [kind == .likes ? Self.post : Self.bread])
            }
        }
        await source.identify()
        await source.connect([.likes], automatic: false)
        source.select(.likes, enabled: false)
        XCTAssertEqual(source.connection?.collections, [.likes])
        source.select(.bookmarks, enabled: true)
        source.select(.likes, enabled: false)
        await source.refresh()
        XCTAssertEqual(checks, [.identify, .read(.likes, "me"), .read(.bookmarks, "me")])
        XCTAssertEqual(source.count, 2)
        let old = try await source.results(for: "", collection: .likes)
        XCTAssertEqual(old.hits.map(\.record.text), [Self.post.text])
        let reloaded = SavedLibrary(.main, defaults: fixture.preferences, worker: fixture.client)
        XCTAssertEqual(reloaded.connection?.collections, [.bookmarks])
        XCTAssertFalse(reloaded.automatic)
    }

    func testWorkerRejectsForeignCookiesInvalidHandlesAndArbitraryActions() throws {
        let cookies = ["x.com",".x.com","x.com.other","example.org"].compactMap {
            HTTPCookie(properties: [.name: "fixture", .value: "synthetic", .domain: $0, .path: "/"])
        }
        let action = SavedX.Check.read(.likes, "me")
        let payload = try action.payload(cookies: cookies)
        let (decoded, restored) = try SavedX.Check.unpack(payload)
        XCTAssertEqual(decoded, action)
        XCTAssertEqual(Set(restored.map(\.domain)), ["x.com",".x.com"])
        XCTAssertThrowsError(try SavedX.Check.read(.likes, "../i").payload(cookies: []))
        XCTAssertThrowsError(try SavedX.Check.unpack(Data(count: PageWorker.maxInput + 1)))
        let bad = try PropertyListSerialization.data(fromPropertyList: ["action": "https://example.org", "cookies": []],
                                                       format: .binary, options: 0)
        XCTAssertThrowsError(try SavedX.Check.unpack(bad))
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Bowser")
        for data in [bad, try action.payload(cookies: [])] {
            let process = Process()
            let result = try PageWorker.saved.exchange(process, executable, data)
            let reply = try JSONDecoder().decode(SavedX.Reply.self, from: result)
            XCTAssertNil(reply.batch)
            XCTAssertEqual(reply.signedOut, data != bad)
            XCTAssertFalse(process.isRunning)
        }
    }

    func testCommandSearchStaysLocal() async throws {
        XCTAssertEqual(PaletteSuggestions.savedText("Saved"), "")
        XCTAssertEqual(PaletteSuggestions.savedText("SAVED: old computer"), "old computer")
        XCTAssertEqual(PaletteSuggestions.savedText("saved @author"), "@author")
        XCTAssertNil(PaletteSuggestions.savedText("saved.net"))
        _ = NSApplication.shared
        let owner = BrowserWindowController(profile: .main)
        let bar = CommandBar.shared
        defer { bar.hide(); owner.window?.close() }
        bar.show(for: owner)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is NSPanel && ($0 as? BrowserOwnedPanel)?.browserOwner === owner })
        func editor(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(editor).first
        }
        let field = try XCTUnwrap(editor(try XCTUnwrap(panel.contentView)))
        field.stringValue = "saved: a private topic"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(bar.results.map { $0.live?.action }, [.saved])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(bar.results.map { $0.live?.action }, [.saved])
        bar.show(for: owner, invocation: .location)
        field.stringValue = "saved: another private topic"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(bar.results.map { $0.live?.action }, [.saved])
    }

    func testOptInLocalModelSearch() async throws {
        guard let path = ProcessInfo.processInfo.environment["SAVED_TEST_MODEL"] else { throw XCTSkip("Optional on-device model") }
        let f = Fixture(model: URL(fileURLWithPath: path))
        defer { f.dispose() }
        let profile = "fixture/x/me"
        var insert = HistoryRequest("archive", profile: profile)
        insert.batch = try SavedX.Batch(account: "me", posts: [Self.post, Self.bread]).records(for: "me", collection: .likes)
        let inserted = try await f.client.send(insert)
        XCTAssertEqual(inserted.inserted, 2)
        for _ in 0..<2 {
            let response = try await f.client.send(HistoryRequest("index", profile: profile))
            XCTAssertTrue(response.indexed)
        }
        let found = try await f.client.send(HistoryRequest("search", profile: profile, query: "baking bread"))
        XCTAssertNil(found.error)
        XCTAssertNil(found.keywordFallback)
        XCTAssertEqual(found.hits.first?.record.url, "https://x.com/i/status/101")
        let hardware = try await f.client.send(HistoryRequest("search", profile: profile, query: "physical devices"))
        XCTAssertEqual(hardware.hits.first?.record.url, "https://x.com/i/status/100")
    }

    func testOptInSavedPreview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SAVED_PREVIEW"] else { throw XCTSkip("Optional fixture previews") }
        _ = NSApplication.shared
        let f = Fixture()
        defer { f.dispose() }
        let source = SavedLibrary(.main, defaults: f.preferences, worker: f.client) { check, _ in
            let posts: [SavedX.Batch.Post]
            switch check {
            case .identify: posts = []
            case .read(.likes, _): posts = [Self.post, Self.bread]
            case .read(.bookmarks, _):
                posts = [Self.post,
                         .init(id: "103", author: "mayak", name: "Maya Khan", text: "A tiny bookshop in Kyoto with a library upstairs. Ask for the map at the counter."),
                         .init(id: "104", author: "sand", name: "Sand Studio", text: "Sketching with a single line, from the first mark to the last."),
                         .init(id: "105", author: "lars", name: "Lars", text: "The knobs on this synthesizer were inspired by 1970s radio controls.")]
            }
            return .init(account: "demo", posts: posts)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 630),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Saved — Personal"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SavedView(source: source))
        window.setContentSize(NSSize(width: 760, height: 630))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func screenshot(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(600))
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        try await screenshot("setup")
        await source.identify()
        try await screenshot("account")
        await source.connect([.likes, .bookmarks], automatic: true)
        source.search()
        try await screenshot("library")
        source.query = "sourdough"
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 570, height: 480))
        try await screenshot("search")
    }
}
