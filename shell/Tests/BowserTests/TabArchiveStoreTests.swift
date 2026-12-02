import AppKit
import BowserSurfaceKit
import XCTest
@testable import Bowser

@MainActor final class TabArchiveStoreTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func testRecoverySurvivesRelaunchAndRespectsProfileIdentity() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let work = Profile(id: "work", name: "Work", uuid: UUID().uuidString)
        let recreated = Profile(id: work.id, name: work.name, uuid: UUID().uuidString)
        let old = TabArchiveStore(directory: root)
        XCTAssertTrue(try old.contents(for: work).tabs.isEmpty)
        let address = try XCTUnwrap(URL(string: "https://example.test/notes?q=project#last"))
        try old.archive(url: address, title: "Notes", profile: work)
        try old.archive(url: address, title: "Second tab", profile: work)

        let restored = TabArchiveStore(directory: root)
        let entries = try restored.contents(for: work).tabs
        XCTAssertEqual(Set(entries.map(\.title)), ["Notes", "Second tab"])
        XCTAssertTrue(try restored.contents(for: recreated).tabs.isEmpty)
        XCTAssertTrue(try restored.contents(for: .defaultProfile).tabs.isEmpty)
        let id = try XCTUnwrap(entries.first?.id)
        XCTAssertThrowsError(try restored.archivedURL(id, profile: recreated))
        XCTAssertThrowsError(try restored.remove(id, profile: recreated))
        XCTAssertEqual(try restored.archivedURL(id, profile: work), address)
        XCTAssertEqual(try restored.contents(for: work).tabs.count, 2)
        try restored.remove(id, profile: work)
        XCTAssertThrowsError(try restored.archivedURL(id, profile: work))
        XCTAssertEqual(try restored.contents(for: work).tabs.count, 1)
    }

    func testDamagedEntryDoesNotHideOtherTabs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TabArchiveStore(directory: root)
        let address = try XCTUnwrap(URL(string: "https://example.test/"))
        try store.archive(url: address, title: "Page", profile: .defaultProfile)
        try Data("incomplete".utf8).write(to: root.appendingPathComponent("default/broken.json"))
        let contents = try store.contents(for: .defaultProfile)
        XCTAssertEqual(contents.unreadable, 1)
        XCTAssertEqual(contents.tabs.map(\.url), [address])
        XCTAssertThrowsError(try store.archive(url: root, title: "File", profile: .defaultProfile))
    }

    func testGoMenuAndRestoringIntoTheOriginalProfile() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        let context = NativeMenuContext(target: app, siteHost: nil, targets: [:], siteActions: [])
        let go = try XCTUnwrap(NativeUIPresentation.menus(context).main.items.compactMap(\.submenu).first { $0.title == "Go" })
        let archive = try XCTUnwrap(go.items.first { $0.action == #selector(AppDelegate.openArchivedTabs(_:)) })
        XCTAssertTrue(archive.target === app)

        let original = Profile.all
        let work = Profile(id: "work", name: "Work", uuid: UUID().uuidString)
        Profile.all = [.defaultProfile, work]
        let workWindow = BrowserWindowController(profile: work)
        let personal = BrowserWindowController(profile: .defaultProfile)
        defer {
            personal.window?.close()
            workWindow.window?.close()
            Profile.all = original
        }
        personal.window?.makeKeyAndOrderFront(nil)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1/archived"))
        try app.reopenArchivedTab(url, in: work)
        XCTAssertEqual(workWindow.activeTab.currentURLString, url.absoluteString)
        XCTAssertEqual(personal.tabs.count, 1)
        Profile.all = [.defaultProfile, Profile(id: "work", name: "Replacement", uuid: UUID().uuidString)]
        XCTAssertThrowsError(try app.reopenArchivedTab(url, in: work))
        XCTAssertEqual(workWindow.tabs.count, 2)
    }
}
