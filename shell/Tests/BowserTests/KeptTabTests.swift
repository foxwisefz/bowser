import AppKit
import WebKit
import BowserSurfaceKit
import XCTest
@testable import Bowser

@MainActor final class KeptTabTests: XCTestCase {
    private func waitForPage(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testKeepingOneCopyLeavesIdenticalTabFreeToNavigate() async throws {
        _ = NSApplication.shared
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        try await waitForPage { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let first = try XCTUnwrap(host.activeTab)
        first.load(urlString: origin + "/post")
        try await waitForPage { first.webView.title == "Browser fixture" && !first.webView.isLoading }
        first.setKept(true)
        defer { first.setKept(false) }
        let copy = host.openTab()
        copy.load(urlString: origin + "/post")
        try await waitForPage { copy.webView.title == "Browser fixture" && !copy.webView.isLoading }
        XCTAssertNotEqual(first.keepID, copy.keepID)
        XCTAssertFalse(copy.isKept)
        for tab in [first, copy] {
            _ = try await tab.webView.evaluateJavaScript("const a = document.createElement('a'); a.href = '/next'; document.body.append(a); a.click(); true")
        }
        try await waitForPage { copy.webView.url?.path == "/next" && first.keptPage.showingNotice }
        XCTAssertEqual(first.webView.url?.path, "/post")
    }

    func testSearchEnterStopsBeforeRouterAndUnkeepRestoresSubmission() async throws {
        _ = NSApplication.shared
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        try await waitForPage { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let tab = try XCTUnwrap(host.activeTab)
        let page = tab.webView
        tab.load(urlString: origin + "/watch")
        try await waitForPage { page.title == "Browser fixture" && !page.isLoading }
        _ = try await page.evaluateJavaScript("""
            document.body.innerHTML = `
              <form action="/results"><input role="combobox" name="search_query" value="music">
              <button type="submit">Search</button></form>
              <form target="_blank"><input type="search"></form>
              <textarea></textarea><input name="message">`;
            window.searchForm = document.forms[0];
            window.searchBox = searchForm.elements[0];
            window.enter = (field, init = {}) => field.dispatchEvent(new KeyboardEvent('keydown',
                {key:'Enter', bubbles:true, cancelable:true, ...init}));
            window.routeCount = 0;
            function route(e) {
                e.preventDefault();
                routeCount++;
                setTimeout(() => history.pushState({}, '', '/results'), 900);
            }
            searchBox.onkeydown = e => { if (!e.isComposing && e.key === 'Enter') route(e); };
            searchForm.onsubmit = route;
            true
            """)
        tab.setKept(true)
        _ = try await page.evaluateJavaScript("enter(searchBox); true")
        try await waitForPage { tab.keptPage.showingNotice || page.url?.path != "/watch" }
        XCTAssertTrue(tab.keptPage.showingNotice)
        _ = try await page.evaluateJavaScript("searchForm.requestSubmit(); searchForm.querySelector('button').click(); true")
        let unaffected = try await page.evaluateJavaScript("""
            enter(searchBox, {isComposing:true}) && enter(document.forms[1].elements[0]) &&
            enter(document.querySelector('textarea')) && enter(document.querySelector('[name=message]')) &&
            searchBox.value === 'music' && routeCount === 0
            """)
        XCTAssertEqual(unaffected as? Bool, true)
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(page.url?.path, "/watch")
        tab.setKept(false)
        _ = try await page.evaluateJavaScript("enter(searchBox); true")
        try await waitForPage { page.url?.path == "/results" }
    }

    func testKeptPageResistsLinksHistoryCardsAndAddressChanges() async throws {
        _ = NSApplication.shared
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        try await waitForPage { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let tab = try XCTUnwrap(host.activeTab)
        let page = tab.webView
        tab.load(urlString: origin + "/post")
        try await waitForPage { page.title == "Browser fixture" && !page.isLoading }
        tab.setKept(true)
        _ = try await page.evaluateJavaScript("""
            document.body.innerHTML = '<a id="link" href="/other">Leave</a><button id="card">Next</button>';
            document.querySelector('#card').onclick = () => history.pushState({}, '', '/card');
            document.querySelector('#link').click();
            true
            """)
        try await waitForPage { tab.keptPage.showingNotice }
        tab.keptPage.dismiss()
        _ = try await page.evaluateJavaScript("document.querySelector('#card').click(); true")
        try await waitForPage { tab.keptPage.showingNotice }
        tab.keptPage.dismiss()
        let result = try await page.evaluateJavaScript("""
            const row = document.createElement('div');
            row.setAttribute('role', 'link');
            row.innerHTML = '<span>Visit</span><button>Like</button>';
            document.body.appendChild(row);
            row.onclick = () => document.body.dataset.opened = 'true';
            row.lastChild.onclick = e => { e.stopPropagation(); row.dataset.liked = 'true' };
            row.firstChild.click();
            row.lastChild.click();
            !document.body.dataset.opened && row.dataset.liked === 'true'
            """)
        XCTAssertEqual(result as? Bool, true)
        try await waitForPage { tab.keptPage.showingNotice }
        tab.keptPage.dismiss()
        _ = try await page.evaluateJavaScript("""
            document.querySelector('#card').onclick = () => location.assign('/script');
            document.querySelector('#card').click();
            true
            """)
        try await waitForPage { tab.keptPage.showingNotice }
        XCTAssertEqual(server.requests("/script"), 0)
        tab.keptPage.dismiss()
        tab.load(urlString: origin + "/address", fromAddressField: true)
        XCTAssertTrue(tab.keptPage.showingNotice)
        XCTAssertEqual(page.url?.path, "/post")
        XCTAssertEqual(server.requests("/other"), 0)
        XCTAssertEqual(server.requests("/address"), 0)
        tab.setKept(false)
        XCTAssertFalse(tab.keptPage.showingNotice)
        _ = try await page.evaluateJavaScript("history.pushState({}, '', '/card'); true")
        try await waitForPage { page.url?.path == "/card" }
        tab.setKept(true)
        tab.goBack(nil)
        XCTAssertTrue(tab.keptPage.showingNotice)
        XCTAssertEqual(page.url?.path, "/card")
        tab.setKept(false)
        tab.goBack(nil)
        try await waitForPage { page.url?.path == "/post" }
    }

    func testKeptRestoreReloadAndAutomaticRedirectStillWork() async throws {
        _ = NSApplication.shared
        let server = try BrowserFixtureServer(rootMode: .redirect)
        defer { server.stop() }
        try await waitForPage { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let tab = host.openTab(activate: false)
        tab.setKept(true, restoring: true)
        tab.restore(urlString: origin + "/")
        host.activate(tab)
        try await waitForPage { tab.webView.url?.path == "/slow" && !tab.webView.isLoading }
        tab.reloadPage()
        try await waitForPage { server.requests("/slow") > 1 && !tab.webView.isLoading }
        _ = try await tab.webView.evaluateJavaScript("location.replace('/signed-out'); true")
        try await waitForPage { tab.webView.url?.path == "/signed-out" && !tab.webView.isLoading }
        XCTAssertTrue(tab.isKept)
        XCTAssertFalse(tab.keptPage.showingNotice)
        tab.load(urlString: origin + "/attempt")
        XCTAssertTrue(tab.keptPage.showingNotice)
        XCTAssertEqual(tab.currentURLString, origin + "/signed-out")
    }

    func testKeepProtectsOnlyTargetUntilReleased() throws {
        _ = NSApplication.shared
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let first = try XCTUnwrap(host.activeTab)
        let target = host.openTab(activate: false)
        let drag = TabAppDragView()
        drag.webviewID = target.webviewId
        drag.isAuthorized = { false }
        drag.toggleKeepFromMenu()
        XCTAssertFalse(target.isKept)
        drag.isAuthorized = { true }
        drag.toggleKeepFromMenu()
        XCTAssertTrue(target.isKept)
        XCTAssertFalse(first.isKept)
        XCTAssertFalse(SurfaceServices.shared.closeTab(target.webviewId))
        drag.closeFromMenu()
        host.closeTab(target)
        XCTAssertEqual(host.tabs.count, 2)
        XCTAssertTrue(host.activeTab === first)
        host.closeTab(first)
        XCTAssertEqual(host.tabs.count, 1)
        XCTAssertFalse(host.windowShouldClose(try XCTUnwrap(host.window)))
        drag.toggleKeepFromMenu()
        XCTAssertFalse(target.isKept)
        XCTAssertTrue(host.windowShouldClose(try XCTUnwrap(host.window)))
    }
}
