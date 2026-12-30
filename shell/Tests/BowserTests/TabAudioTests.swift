import AppKit
import BowserSurfaceKit
import SwiftUI
import WebKit
import XCTest
@testable import Bowser

@MainActor final class TabAudioTests: XCTestCase {
    func testAudioIsScopedAndRemovedOnClose() async throws {
        _ = NSApplication.shared
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.inactiveSchedulingPolicy = .none
        let tab = EngineView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        let web = tab.webView
        let id = tab.webviewId
        let services = SurfaceServices.shared
        defer { if EngineView.live[id] != nil { tab.tearDown() } }
        try XCTSkipUnless(web.responds(to: NSSelectorFromString("_isPlayingAudio")))
        let original = services.audibleTabs
        let window = NSWindow(contentRect: tab.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab
        window.orderBack(nil)
        defer { window.close() }
        web.loadHTMLString("<body>Playback test</body>", baseURL: nil)
        for _ in 0..<50 where web.isLoading { try await Task.sleep(for: .milliseconds(100)) }
        _ = try await web.evaluateJavaScript("""
        window.context = new AudioContext();
        const osc = context.createOscillator(), gain = context.createGain();
        gain.gain.value = 0.0001;
        osc.connect(gain).connect(context.destination);
        osc.start(); void context.resume();
        """)
        func waitForAudio(_ playing: Bool) async throws {
            for _ in 0..<50 {
                if services.audibleTabs.contains(id) == playing { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(services.audibleTabs, playing ? original.union([id]) : original)
        }
        try await waitForAudio(true)
        _ = try await web.evaluateJavaScript("void context.suspend()")
        try await waitForAudio(false)
        _ = try await web.evaluateJavaScript("void context.resume()")
        try await waitForAudio(true)
        _ = try await web.evaluateJavaScript("""
        const stream = context.createMediaStreamDestination();
        gain.disconnect();
        gain.connect(stream);
        window.player = document.createElement("audio");
        player.srcObject = stream.stream;
        player.muted = true;
        document.body.appendChild(player);
        void player.play();
        """)
        try await waitForAudio(false)
        _ = try await web.evaluateJavaScript("player.muted = false")
        try await waitForAudio(true)
        _ = try await web.evaluateJavaScript("player.muted = true")
        try await waitForAudio(false)
        _ = try await web.evaluateJavaScript("player.muted = false")
        try await waitForAudio(true)
        if let path = ProcessInfo.processInfo.environment["DOCK_AUDIO_PREVIEW"] {
            let items: [[String: Any]] = [
                ["id": String(id), "symbol": "play.rectangle.fill", "tint": "#ffb340"],
                ["id": String(id + 1), "symbol": "globe", "active": true],
                ["id": String(id + 2), "symbol": "music.note.list"]
            ]
            let node: [String: Any] = ["t": "magnify_strip", "items": items, "size": 32.0, "spacing": 8.0]
            let root = SurfaceTreeView(surfaceId: "edge_dock", node: node, cursor: CursorModel())
            let dock = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 48, height: 190),
                                styleMask: [.borderless], backing: .buffered, defer: false)
            dock.isReleasedWhenClosed = false
            dock.contentView = NSHostingView(rootView: root.background(Color(white: 0.14)))
            dock.orderFront(nil)
            defer { dock.close() }
            try await Task.sleep(for: .milliseconds(400))
            try await writeWindowPreview(dock, to: URL(fileURLWithPath: path))
        }
        tab.tearDown()
        XCTAssertEqual(services.audibleTabs, original)
        // Removing a DockTabs indicator alone must not count as stopping audio.
        for _ in 0..<50 where web.value(forKey: "_isPlayingAudio") as? Bool == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(web.value(forKey: "_isPlayingAudio") as? Bool, false)
    }
}
