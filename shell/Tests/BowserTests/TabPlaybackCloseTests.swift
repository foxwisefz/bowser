import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class TabPlaybackCloseTests: XCTestCase {
    private func makeWindow() -> BrowserWindowController {
        _ = NSApplication.shared
        let host = BrowserWindowController(profile: .defaultProfile)
        host.window?.orderBack(nil)
        addTeardownBlock { @MainActor in host.window?.close() }
        return host
    }

    private func startPlayer(in tab: EngineView) async throws {
        // Exercise the real media pipeline without a network connection or audible output.
        let silence = AudioDub.wav(Array(repeating: 0, count: 16_000), rate: 8_000)
        let page = tab.webView
        page.loadHTMLString("""
            <video id="player" autoplay loop playsinline
                   src="data:audio/wav;base64,\(silence.base64EncodedString())"></video>
            """, baseURL: nil)
        for _ in 0..<100 {
            if await page.requestMediaPlaybackState() == .playing { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Fixture never started playback")
    }

    private func assertStopped(_ page: WKWebView, line: UInt = #line) async throws {
        // A callback or PiP session may keep the original WKWebView alive after removal.
        let afterClose = await page.requestMediaPlaybackState()
        XCTAssertNotEqual(afterClose, .playing, "Playback survived close", line: line)
        // Simulate a player that tries to resume after the pause.
        _ = try await page.evaluateJavaScript("void player.play().catch(() => {})")
        try await Task.sleep(for: .milliseconds(150))
        let state = await page.requestMediaPlaybackState()
        XCTAssertNotEqual(state, .playing, "Closed page restarted playback", line: line)
    }

    func testBackgroundPlaybackSurvivesSwitchButStopsOnClose() async throws {
        let host = makeWindow()
        let tab = try XCTUnwrap(host.activeTab)
        try await startPlayer(in: tab)
        let other = host.openTab()
        let background = await tab.webView.requestMediaPlaybackState()
        XCTAssertEqual(background, .playing)
        host.closeTab(id: tab.webviewId)
        XCTAssertTrue(host.activeTab === other)
        XCTAssertNil(EngineView.live[tab.webviewId])
        try await assertStopped(tab.webView)
    }

    func testClosingActiveTabLeavesOtherPlayerAlone() async throws {
        let host = makeWindow()
        let other = try XCTUnwrap(host.activeTab)
        try await startPlayer(in: other)
        let active = host.openTab()
        try await startPlayer(in: active)
        host.closeTab(active)
        XCTAssertTrue(host.activeTab === other)
        try await assertStopped(active.webView)
        let remaining = await other.webView.requestMediaPlaybackState()
        XCTAssertEqual(remaining, .playing)
    }

    func testRejectedCloseLeavesPlaybackAloneUntilLastTabCloses() async throws {
        let host = makeWindow()
        let tab = try XCTUnwrap(host.activeTab)
        try await startPlayer(in: tab)
        tab.setKept(true)
        host.closeTab(tab)
        XCTAssertTrue(host.activeTab === tab)
        let kept = await tab.webView.requestMediaPlaybackState()
        XCTAssertEqual(kept, .playing)
        tab.setKept(false)
        host.closeTab(tab)
        XCTAssertTrue(host.tabs.isEmpty)
        try await assertStopped(tab.webView)
    }

    func testWindowCloseStopsRetainedPlayer() async throws {
        let host = makeWindow()
        let tab = try XCTUnwrap(host.activeTab)
        try await startPlayer(in: tab)
        host.window?.close()
        XCTAssertTrue(host.tabs.isEmpty)
        try await assertStopped(tab.webView)
    }
}
