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

    private static func page(_ ids: ClosedRange<Int>, more: Bool = true) -> SavedX.Batch {
        .init(account: "me", posts: ids.map {
            .init(id: String($0), author: "author", name: "A writer", text: "Bookmark number \($0)")
        }, hasMore: more)
    }

    private func settled(_ source: SavedLibrary) async throws {
        for _ in 0..<200 where source.busy || source.searching { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(source.busy || source.searching || source.searchError)
    }

    func testScrollLoadsLocalThenOlderPagesWithoutReorderingOrReadingLikes() async throws {
        _ = NSApplication.shared
        let f = Fixture()
        defer { f.dispose() }
        var pages = [Self.page(1...40), Self.page(41...80), Self.page(81...120), Self.page(121...133, more: false)]
        var requested = [SavedX.Check]()
        let source = SavedLibrary(.main, defaults: f.preferences, worker: f.client, read: { check, _ in
            if check == .identify { return .init(account: "me", posts: []) }
            XCTAssertEqual(check, .read(.bookmarks, "me"))
            return Self.page(1...80)
        }, readPage: { cursor, _ in
            requested.append(cursor.check)
            guard !pages.isEmpty else { throw URLError(.badServerResponse) }
            return pages.removeFirst()
        })
        await source.identify()
        await source.connect([.bookmarks], automatic: false)
        source.collection = .bookmarks
        try await settled(source)
        XCTAssertEqual(source.items.count, 40)
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        let view = NSHostingView(rootView: SavedView(source: source))
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView?.frame.height ?? 0 > 1000 { return scroll }
            return view.subviews.lazy.compactMap(scrollView).first
        }
        try await Task.sleep(for: .milliseconds(250))
        for expected in [80, 120, 133] {
            view.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(scrollView(view))
            let document = try XCTUnwrap(scroll.documentView)
            let bottom = document.bounds.height - scroll.contentSize.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            for _ in 0..<120 where source.items.count < expected { try await Task.sleep(for: .milliseconds(25)) }
            try await settled(source)
            XCTAssertEqual(source.items.count, expected)
            if expected == 80 { XCTAssertTrue(requested.isEmpty) }
            XCTAssertEqual(source.items.map { $0.record.url }, (1...expected).map { "https://x.com/i/status/\($0)" })
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(source.canLoadOlder)
        XCTAssertEqual(requested, Array(repeating: .read(.bookmarks, "me"), count: 4))
        XCTAssertEqual(source.count, 133)
        source.query = "Bookmark"
        try await settled(source)
        for _ in 0..<4 {
            source.loadNext()
            try await settled(source)
        }
        XCTAssertEqual(Set(source.items.map(\.id)).count, 133)
        XCTAssertEqual(requested.count, 4)
        f.client.stop()
        let reloaded = SavedLibrary(.main, defaults: f.preferences, worker: f.client)
        let tail = try await reloaded.results(for: "", offset: 120)
        XCTAssertEqual(tail.hits.map(\.record.url), (121...133).map { "https://x.com/i/status/\($0)" })
    }

    func testSemanticPagesKeepOneRankingWhenKeywordsAndMeaningDisagree() throws {
        let f = Fixture()
        defer { f.dispose() }
        let store = try HistoryStore(directory: f.directory, profile: "me")
        let rows = (1...130).map { index in
            HistoryRecord(url: "https://x.com/i/status/\(index)", title: "Author", text: "Orbit",
                          appearance: "Bookmarked", seen: Date(timeIntervalSince1970: Double(200 - index)))
        }
        try store.archive(rows)
        var query = [Float](repeating: 0, count: HistoryModel.dimensions)
        query[0] = 1
        for (index, row) in rows.enumerated() {
            var vector = query
            vector[0] = 0.32 + Float(index) / 200
            vector[1] = sqrt(1 - vector[0] * vector[0])
            try store.setEmbedding(for: row, text: vector, image: nil)
        }
        let all = try store.search("orbit", embedding: query, limit: 130, saved: true)
        var ids = [String]()
        for offset in stride(from: 0, to: 130, by: 40) {
            let page = try store.search("orbit", embedding: query, limit: 41, offset: offset, saved: true)
            ids += page.prefix(40).map(\.id)
        }
        XCTAssertEqual(Set(ids).count, 130)
        XCTAssertTrue(ids == all.map(\.id))
    }

    func testOlderPagesCanBeCancelledRetriedAndCannotChangeAccounts() async throws {
        let f = Fixture()
        defer { f.dispose() }
        var calls = 0
        var failedCursor: SavedX.Cursor?
        let source = SavedLibrary(.main, defaults: f.preferences, worker: f.client, read: { check, _ in
            if check == .identify { return .init(account: "me", posts: []) }
            return Self.page(1...13)
        }, readPage: { cursor, _ in
            XCTAssertEqual(cursor.check, .read(.bookmarks, "me"))
            calls += 1
            switch calls {
            case 1:
                try? await Task.sleep(for: .seconds(5))
                return Self.page(14...15)
            case 2:
                failedCursor = cursor
                throw URLError(.timedOut)
            case 3:
                XCTAssertFalse(cursor === failedCursor, "Retry cannot skip an uncommitted page")
                return Self.page(11...18)
            default: return .init(account: "other", posts: [Self.post])
            }
        })
        await source.identify()
        await source.connect([.bookmarks], automatic: false)
        source.search()
        try await settled(source)
        source.loadNext()
        source.loadNext()
        for _ in 0..<100 where calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        source.query = "Bookmark"
        try await settled(source)
        XCTAssertFalse(source.loadingOlder)
        source.loadNext()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(source.count, 13)
        source.query = ""
        source.collection = .bookmarks
        try await settled(source)
        source.loadNext()
        try await settled(source)
        XCTAssertTrue(source.pageError)
        XCTAssertEqual(source.count, 13)
        source.loadNext()
        try await settled(source)
        XCTAssertFalse(source.pageError)
        XCTAssertEqual(source.items.count, 18)
        source.loadNext()
        try await settled(source)
        XCTAssertTrue(source.connection?.needsSignIn == true)
        XCTAssertFalse(source.canLoadOlder)
        XCTAssertEqual(source.count, 18)
        XCTAssertEqual(calls, 4)
    }

    func testScrollingAfterManualSyncKeepsItsPlaceButScheduledSyncReleasesIt() async throws {
        let f = Fixture()
        defer { f.dispose() }
        var pages = [Self.page(1...40), Self.page(41...80), Self.page(81...103, more: false)]
        var readers = [SavedX.Cursor]()
        let source = SavedLibrary(.main, defaults: f.preferences, worker: f.client, read: { check, _ in
            if check == .identify { return .init(account: "me", posts: []) }
            return Self.page(1...7)
        }, readPage: { cursor, _ in
            readers.append(cursor)
            return pages.removeFirst()
        })
        await source.identify()
        await source.connect([.bookmarks], automatic: true)
        XCTAssertTrue(readers.isEmpty)
        await source.refresh(keepingPlace: true)
        XCTAssertEqual(source.count, 80)
        source.search()
        try await settled(source)
        source.loadNext()
        try await settled(source)
        XCTAssertEqual(readers.count, 2)
        source.loadNext()
        try await settled(source)
        XCTAssertEqual(readers.count, 3)
        XCTAssertTrue(readers.allSatisfy { $0 === readers.first })
        XCTAssertEqual(source.items.count, 103)
        XCTAssertEqual(source.items.map(\.record.url), (1...103).map { "https://x.com/i/status/\($0)" },
                       "Filling the gap behind seven existing bookmarks must keep them at the top")
        let forgotten = source.items[91]
        await source.forget(forgotten)
        try await settled(source)
        XCTAssertEqual(source.items.count, 102)
        XCTAssertFalse(source.items.contains { $0.id == forgotten.id })
        await source.refresh()
        XCTAssertEqual(readers.count, 3)
        XCTAssertEqual(source.count, 102)
    }

    func testPageProtocolBoundsFramesAndRejectsInvalidSessions() async throws {
        let pipe = Pipe()
        let message = Data([1,0,2,10,3,255])
        try PageWorker.Pages.write(message, to: pipe.fileHandleForWriting)
        try PageWorker.Pages.write(Data(), to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.write(contentsOf: Data([0,0,0,4,1]))
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(try PageWorker.Pages.read(pipe.fileHandleForReading, limit: 6), message)
        XCTAssertTrue(try PageWorker.Pages.read(pipe.fileHandleForReading, limit: 0).isEmpty)
        XCTAssertThrowsError(try PageWorker.Pages.read(pipe.fileHandleForReading, limit: 4))
        let large = Pipe()
        try large.fileHandleForWriting.write(contentsOf: Data([255,255,255,255]))
        XCTAssertThrowsError(try PageWorker.Pages.read(large.fileHandleForReading, limit: PageWorker.maxOutput))
        let worker = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Bowser")
        for request in [SavedX.Check.identify, .read(.bookmarks, "me")] {
            let channel = PageWorker.Pages()
            defer { channel.stop() }
            let bytes = try await channel.next(request.payload(cookies: []), executable: worker)
            let reply = try JSONDecoder().decode(SavedX.Reply.self, from: bytes)
            XCTAssertNil(reply.batch)
            XCTAssertEqual(reply.signedOut, request != .identify)
        }
    }

    func testOlderMembershipMergesAtEndAndRespectsForgetAndErase() throws {
        let f = Fixture()
        defer { f.dispose() }
        let store = try HistoryStore(directory: f.directory, profile: "me")
        func rows(_ ids: ClosedRange<Int>, _ kind: SavedX.Collection, time: TimeInterval) throws -> [HistoryRecord] {
            try Self.page(ids).records(for: "me", collection: kind, now: Date(timeIntervalSince1970: time))
        }
        try store.archive(rows(1...4, .likes, time: 200))
        try store.archive(rows(5...8, .bookmarks, time: 100))
        let backfill = try rows(4...11, .bookmarks, time: 300)
        XCTAssertEqual(try store.archive(backfill, older: true, collection: "Bookmarked"), 4)
        XCTAssertEqual(try store.archive(backfill, older: true, collection: "Bookmarked"), 0)
        func order(_ collection: String? = nil) throws -> [Int] {
            try store.search("", embedding: nil, collection: collection, saved: true)
                .compactMap { Int($0.record.url.split(separator: "/").last!) }
        }
        XCTAssertEqual(try order("Bookmarked"), [5,6,7,8,4,9,10,11])
        XCTAssertEqual(try order("Liked"), [1,2,3,4])
        XCTAssertEqual(try order(), Array(1...11))
        try store.archive(rows(12...12, .bookmarks, time: 400))
        XCTAssertEqual(try order(), [12] + Array(1...11))
        try store.forgetSaved(url: "https://x.com/i/status/10")
        XCTAssertEqual(try store.archive(backfill, older: true), 0)
        XCTAssertFalse(try order().contains(10))
        try store.eraseSaved()
        try store.archive(backfill)
        XCTAssertEqual(try order(), Array(4...11))
    }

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
