import AppKit
import BowserSurfaceKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class TabAutoArchiveTests: XCTestCase {
    private func browser(_ policy: TabArchivePolicy?) -> BrowserWindowController {
        _ = NSApplication.shared
        var profile = Profile(id: UUID().uuidString, name: "Fixture", tint: nil, icon: nil, uuid: UUID().uuidString)
        profile.tabArchivePolicy = policy
        return BrowserWindowController(profile: profile)
    }

    func testDeferredTabsUseTheirOwnProfileDeadlineAndStayOpenIfSavingFails() async throws {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let lastUse = now.addingTimeInterval(-12 * 3600)
        let halfDay = browser(.after12Hours), day = browser(.after24Hours), never = browser(nil)
        let hosts = [halfDay, day, never]
        defer { hosts.forEach { $0.window?.close() } }
        let url = "https://example.test/reading"
        func tab(for host: BrowserWindowController) -> EngineView {
            let tab = host.openTab(activate: false)
            tab.restore(urlString: url)
            tab.restoreLastActiveAt(lastUse.timeIntervalSince1970)
            return tab
        }
        let eligible = tab(for: halfDay), tomorrow = tab(for: day), permanent = tab(for: never)
        var saved: [String] = []
        func save(_ savedURL: URL, _ title: String, _ profile: Profile) {
            XCTAssertEqual(savedURL.absoluteString, url)
            saved.append(profile.id)
        }
        eligible.setKept(true, restoring: true)
        let protected = try await halfDay.archiveTabIfInactive(eligible, now: now, save: save)
        XCTAssertFalse(protected)
        eligible.setKept(false)
        let early = try await halfDay.archiveTabIfInactive(eligible, now: now.addingTimeInterval(-1), save: save)
        let later = try await day.archiveTabIfInactive(tomorrow, now: now, save: save)
        let off = try await never.archiveTabIfInactive(permanent, now: now.addingTimeInterval(86400), save: save)
        XCTAssertFalse(early || later || off)
        XCTAssertTrue(saved.isEmpty)
        do {
            try await halfDay.archiveTabIfInactive(eligible, now: now) { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }
            XCTFail("The archive write should fail")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteOutOfSpace) }
        XCTAssertTrue(halfDay.tabs.contains { $0 === eligible })
        XCTAssertNil(eligible.webView.url, "Archiving a restored tab should not wake it")
        let archived = try await halfDay.archiveTabIfInactive(eligible, now: now, save: save)
        let again = try await halfDay.archiveTabIfInactive(eligible, now: now, save: save)
        let at24 = try await day.archiveTabIfInactive(tomorrow, now: now.addingTimeInterval(12 * 3600), save: save)
        XCTAssertTrue(archived && at24)
        XCTAssertFalse(again)
        XCTAssertEqual(saved, [halfDay.profile.id, day.profile.id])
        XCTAssertNil(EngineView.live[eligible.webviewId])
        XCTAssertTrue(never.tabs.contains { $0 === permanent })
    }

    func testArchiveRejectsReusedProfileIDAndMismatchedWebKitStore() {
        let host = browser(.after12Hours)
        defer { host.window?.close() }
        let original = host.openTab(activate: false)
        let raw = "https://example.test/identity"
        original.restore(urlString: raw)
        var replacement = host.profile
        replacement.uuid = UUID().uuidString
        XCTAssertEqual(original.archiveURL(for: host.profile)?.absoluteString, raw)
        XCTAssertNil(original.archiveURL(for: replacement))
        XCTAssertNil(original.archiveURL(for: .defaultProfile))

        let config = WKWebViewConfiguration()
        config.websiteDataStore = replacement.dataStore
        let foreign = host.openTab(configuration: config, activate: false)
        foreign.restore(urlString: raw)
        XCTAssertNil(foreign.archiveURL(for: host.profile))
    }

    func testVisiblePrivateAndEditedTabsStayOpenAndReadingGesturesAllowArchive() async throws {
        let host = browser(.after12Hours)
        defer { host.window?.close() }
        let selected = try XCTUnwrap(host.activeTab)
        let now = Date().addingTimeInterval(24 * 3600)
        let url = URL(string: "https://example.test/article")!
        let reading = host.openTab(activate: false)
        reading.webView.loadHTMLString("<title>Article</title><input id='draft'>", baseURL: url)
        let deadline = Date().addingTimeInterval(10)
        while (reading.webView.isLoading || reading.webView.title != "Article"), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let ephemeral = host.openTab(configuration: config, activate: false)
        ephemeral.restore(urlString: url.absoluteString)
        let edited = host.openTab(activate: false)
        edited.restore(urlString: url.absoluteString)
        edited.noteUserEdit()
        var saved: [String] = []
        func save(_ url: URL, _ title: String, _ profile: Profile) { saved.append(title) }
        for protected in [selected, ephemeral, edited] {
            let archived = try await host.archiveTabIfInactive(protected, now: now, save: save)
            XCTAssertFalse(archived)
        }
        reading.noteUserEdit(changedDocument: false)
        _ = try await reading.webView.evaluateJavaScript("document.getElementById('draft').value = 'work in progress'")
        let dirty = try await host.archiveTabIfInactive(reading, now: now, save: save)
        XCTAssertFalse(dirty)
        _ = try await reading.webView.evaluateJavaScript("document.getElementById('draft').value = ''")
        let panes = [selected, reading].map { ["type": "webview", "webview": $0.webviewId] as [String: Any] }
        try host.applyWebsiteLayout(tree: ["type": "row", "children": panes])
        let inSplit = try await host.archiveTabIfInactive(reading, now: now, save: save)
        XCTAssertFalse(inSplit)
        host.resetWebsiteLayout()
        let archived = try await host.archiveTabIfInactive(reading, now: now, save: save)
        XCTAssertTrue(archived)
        XCTAssertEqual(saved, ["Article"])
        XCTAssertTrue(host.activeTab === selected)
    }
}
