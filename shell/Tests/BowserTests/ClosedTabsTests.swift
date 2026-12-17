import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class ClosedTabsTests: XCTestCase {
    private func wait(_ ready: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<250 where !ready() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready(), line: line)
    }

    func testUndoRestoresPositionHistoryAndRespectsEditing() async throws {
        _ = NSApplication.shared
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        try await wait { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let app = AppDelegate()
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let window = try XCTUnwrap(host.window)
        window.makeKeyAndOrderFront(nil)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "z",
            charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        let first = try XCTUnwrap(host.activeTab)
        first.load(urlString: origin + "/post")
        try await wait { first.webView.title == "Browser fixture" && !first.webView.isLoading }
        let second = host.openTab()
        second.load(urlString: origin + "/watch")
        try await wait { second.webView.url?.path == "/watch" && !second.webView.isLoading }
        second.load(urlString: origin + "/next")
        try await wait { second.webView.canGoBack && !second.webView.isLoading }
        let last = host.openTab(activate: false)
        host.closeTab(second, selecting: first.webviewId)
        host.showFindInPage()
        XCTAssertNotNil(app.handleShortcut(event))
        host.pageFindBar?.dismiss()
        _ = try await first.webView.evaluateJavaScript("const editor = document.createElement('textarea'); document.body.append(editor); editor.focus(); true")
        try await wait { first.editorFocused }
        XCTAssertNotNil(app.handleShortcut(event))
        XCTAssertEqual(host.tabs.count, 2)
        _ = try await first.webView.evaluateJavaScript("editor.blur(); true")
        try await wait { !first.editorFocused }
        XCTAssertNil(app.handleShortcut(event))
        XCTAssertEqual(host.tabs.count, 3)
        let restored = try XCTUnwrap(host.activeTab)
        XCTAssertTrue(host.tabs[1] === restored)
        XCTAssertTrue(host.tabs.last === last)
        try await wait { restored.webView.url?.path == "/next" && !restored.webView.isLoading }
        XCTAssertEqual(restored.webView.backForwardList.backItem?.url.path, "/watch")
    }

    func testClosingFinalTabCanRecreateItsWindow() throws {
        _ = NSApplication.shared
        let host = BrowserWindowController(profile: .defaultProfile)
        let tab = try XCTUnwrap(host.activeTab)
        tab.load(urlString: EngineView.historyURL)
        host.closeTab(tab)
        XCTAssertTrue(ClosedTabs.shared.undo(in: nil))
        let restored = try XCTUnwrap(BrowserWindowController.all.last)
        defer { restored.window?.close() }
        XCTAssertTrue(restored.activeTab?.isHistoryPage == true)
    }

    func testRepeatedUndoAndProfileIsolation() async throws {
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        try await wait { server.origin != nil }
        let origin = try XCTUnwrap(server.origin)
        let stack = ClosedTabs()
        let host = BrowserWindowController(profile: .defaultProfile)
        let other = BrowserWindowController(profile: Profile(id: "work", name: "Work"))
        defer { host.window?.close(); other.window?.close() }
        let tab = host.openTab(activate: false)
        for path in ["a", "b"] {
            tab.restore(urlString: origin + "/" + path)
            stack.remember(tab, at: 1, in: host)
        }
        XCTAssertFalse(stack.undo(in: other))
        for path in ["b", "a"] {
            XCTAssertTrue(stack.undo(in: host))
            XCTAssertEqual(host.activeTab?.currentURLString, origin + "/" + path)
        }
        XCTAssertFalse(stack.undo(in: host))
    }
}
