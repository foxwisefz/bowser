import AppKit
import WebKit
import XCTest

@testable import Bowser

@MainActor final class PictureInPictureTests: XCTestCase {
    private final class Transitions: NSObject, WKScriptMessageHandler {
        var events = [String]()
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let data = message.body as? [String: Any], let kind = data["kind"] as? String,
                kind == "pipEnter" || kind == "pipExit"
            {
                events.append(kind)
            }
        }
    }

    func testRealVideoEntersExitsAndSurvivesDetachingTab() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let engine = EngineView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        // Nonpersistent views have no recorder. Route the production monitor
        // to a test-only receiver so the real WebKit events stay in memory.
        let transitions = Transitions()
        let controller = engine.webView.configuration.userContentController
        controller.add(transitions, contentWorld: .defaultClient, name: "bowserPlayback")
        controller.addUserScript(
            WKUserScript(
                source: PlaybackMonitor.script,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let window = NSWindow(contentRect: engine.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = engine
        window.makeKeyAndOrderFront(nil)
        defer {
            engine.tearDown()
            window.close()
        }
        let video = Self.clip
        engine.webView.loadHTMLString(
            "<video id='v' controls muted autoplay loop src='data:video/mp4;base64,\(video)'></video>",
            baseURL: URL(string: "https://pip.fixture"))
        for _ in 0..<100 {
            if (try? await engine.webView.evaluateJavaScript("document.querySelector('video')?.readyState")) as? Int
                ?? 0 >= 2
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let supported = try await engine.webView.evaluateJavaScript(
            "document.querySelector('video').webkitSupportsPresentationMode('picture-in-picture')")
        XCTAssertEqual(supported as? Bool, true)
        let entered = try await engine.webView.evaluateJavaScript(PictureInPicture.toggleScript)
        XCTAssertEqual(entered as? String, "entering")
        for _ in 0..<60 {
            if (try? await engine.webView.evaluateJavaScript(
                "document.querySelector('video').webkitPresentationMode")) as? String == "picture-in-picture"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let mode = try await engine.webView.evaluateJavaScript(
            "document.querySelector('video').webkitPresentationMode")
        XCTAssertEqual(mode as? String, "picture-in-picture")
        // WebKit updates presentationMode before its window animation completes.
        try await Task.sleep(for: .seconds(1))
        engine.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(250))
        let detached = try await engine.webView.evaluateJavaScript(
            "document.querySelector('video').webkitPresentationMode")
        XCTAssertEqual(detached as? String, "picture-in-picture")
        window.contentView = engine
        try await Task.sleep(for: .milliseconds(250))
        let exited = try await engine.webView.evaluateJavaScript(PictureInPicture.toggleScript)
        XCTAssertEqual(exited as? String, "exiting")
        for _ in 0..<60 {
            if (try? await engine.webView.evaluateJavaScript(
                "document.querySelector('video').webkitPresentationMode")) as? String == "inline"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let inline = try await engine.webView.evaluateJavaScript(
            "document.querySelector('video').webkitPresentationMode")
        XCTAssertEqual(inline as? String, "inline")
        for _ in 0..<30 where transitions.events.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(transitions.events, ["pipEnter", "pipExit"])
    }

    private static let clip =
        "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAQjbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAA010cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAB9AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAKAAAABaAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAfQAAAIAAABAAAAAALFbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAAUABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAACcG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAjBzdGJsAAAAwHN0c2QAAAAAAAAAAQAAALBhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAKAAWgBIAAAASAAAAAAAAAABFUxhdmM2Mi4yOC4xMDAgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAANmF2Y0MBZAAK/+EAGWdkAAqs2UKN+TARAAADAAEAAAMAFA8SJZYBAAZo6+PLIsD9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAEEAAAAAAAAAAGHN0dHMAAAAAAAAAAQAAABQAAAQAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAACoY3R0cwAAAAAAAAATAAAAAQAACAAAAAABAAAUAAAAAAEAAAgAAAAAAQAAAAAAAAABAAAEAAAAAAEAABQAAAAAAQAACAAAAAABAAAAAAAAAAEAAAQAAAAAAQAAFAAAAAABAAAIAAAAAAEAAAAAAAAAAQAABAAAAAABAAAUAAAAAAEAAAgAAAAAAQAAAAAAAAABAAAEAAAAAAEAABAAAAAAAgAABAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAABQAAAABAAAAZHN0c3oAAAAAAAAAAAAAABQAAALrAAAAEAAAAA0AAAANAAAADQAAABYAAAAPAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAADQAAABUAAAAPAAAADQAAABRzdGNvAAAAAAAAAAEAAARTAAAAYnVkdGEAAABabWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAtaWxzdAAAACWpdG9vAAAAHWRhdGEAAAABAAAAAExhdmY2Mi4xMi4xMDAAAAAIZnJlZQAABBhtZGF0AAACrgYF//+q3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTMgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTEwIHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0xIGNyZj0yMy4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAANWWIhAAR//7n4/wKbXzEcTp2GPr31tdyoujXh1cYhTyC6u2OqN+Hdwy1OBQfXYESAAXsGvrxAAAADEGaJGxBH/61KoAeMAAAAAlBnkJ4h38AaEEAAAAJAZ5hdEN/AJSAAAAACQGeY2pDfwCUgQAAABJBmmhJqEFomUwII//+tSqAHjEAAAALQZ6GRREsO/8AaEEAAAAJAZ6ldEN/AJSBAAAACQGep2pDfwCUgAAAABJBmqxJqEFsmUwIIf/+qlUAPGAAAAALQZ7KRRUsO/8AaEEAAAAJAZ7pdEN/AJSAAAAACQGe62pDfwCUgAAAABJBmvBJqEFsmUwIf//+qZYA5oEAAAALQZ8ORRUsO/8AaEEAAAAJAZ8tdEN/AJSBAAAACQGfL2pDfwCUgAAAABFBmzNJqEFsmUwIb//+p4QBxwAAAAtBn1FFFSw3/wCUgQAAAAkBn3JqQ38AlIA="

    func testFreeformMovesLivePlayerResizesAndRestoresOriginalTab() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let engine = EngineView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        let window = NSWindow(contentRect: engine.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = engine
        window.makeKeyAndOrderFront(nil)
        defer {
            engine.tearDown()
            window.close()
        }
        let web = engine.webView
        web.loadHTMLString(
            "<video style='width:240px' controls muted autoplay loop src='data:video/mp4;base64,\(Self.clip)'></video>",
            baseURL: URL(string: "https://pip.fixture"))
        for _ in 0..<100 {
            if !web.isLoading,
                (try? await web.evaluateJavaScript("document.querySelector('video')?.readyState")) as? Int ?? 0 >= 2
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await web.evaluateJavaScript(
            "window.original = document.querySelector('video'); original.play(); true")
        let started = await FreeformPiP.start(engine)
        XCTAssertTrue(started)
        let session = try XCTUnwrap(FreeformPiP.current)
        XCTAssertTrue(web.window === session.panel)
        window.contentView = nil
        let area = try XCTUnwrap(session.panel.screen?.visibleFrame)
        let offscreen = NSRect(x: area.midX, y: area.minY - 100, width: 300, height: 310)
        let fitted = FreeformPiP.fit(offscreen, in: area)
        XCTAssertEqual(fitted.minY, area.minY)
        session.panel.setFrame(fitted, display: true)
        _ = try await web.evaluateJavaScript(
            """
            window.displayed = 0;
            original.requestVideoFrameCallback(function count() {
                if (++window.displayed < 3) original.requestVideoFrameCallback(count);
            });
            true
            """)
        try await Task.sleep(for: .milliseconds(1250))
        let displayed = try await web.evaluateJavaScript("window.displayed")
        XCTAssertEqual(displayed as? Int, 3)
        XCTAssertEqual(web.bounds.size, NSSize(width: 300, height: 310))
        let playing = try await web.evaluateJavaScript(
            "original.matches(':popover-open') && !original.paused && original.currentTime>0 && Math.abs(original.getBoundingClientRect().width-300)<2"
        )
        XCTAssertEqual(playing as? Bool, true)
        let small = session.panel.frame
        session.expand()
        XCTAssertGreaterThan(session.panel.frame.width, small.width)
        session.expand()
        XCTAssertEqual(session.panel.frame, small)
        session.panel.contentView?.layoutSubtreeIfNeeded()
        let play = session.canvas.play
        let center = play.convert(NSPoint(x: play.bounds.midX, y: play.bounds.midY), to: session.canvas.superview)
        session.canvas.hideControls()
        XCTAssertTrue(session.canvas.hitTest(center) === session.canvas)
        session.canvas.reveal()
        XCTAssertTrue(session.canvas.hitTest(center) === play)
        play.performClick(nil)
        let paused = try await web.evaluateJavaScript("original.paused")
        XCTAssertEqual(paused as? Bool, true)
        let timeline = session.canvas.timeline
        XCTAssertFalse(timeline.isHidden)
        timeline.doubleValue = 0.75
        XCTAssertTrue(timeline.sendAction(timeline.action, to: timeline.target))
        let position = try await web.evaluateJavaScript("original.currentTime")
        XCTAssertEqual(try XCTUnwrap(position as? Double), 0.75, accuracy: 0.05)
        session.canvas.rewind.performClick(nil)
        let rewound = try await web.evaluateJavaScript("original.currentTime")
        XCTAssertEqual(rewound as? Double, 0)
        session.canvas.mute.performClick(nil)
        let muted = try await web.evaluateJavaScript("original.muted")
        XCTAssertEqual(muted as? Bool, false)
        session.canvas.mute.performClick(nil)
        play.performClick(nil)
        let lock = session.canvas.lock
        lock.performClick(nil)
        XCTAssertEqual(
            session.panel.aspectRatio.width / session.panel.aspectRatio.height, 160.0 / 90.0, accuracy: 0.01)
        lock.performClick(nil)
        XCTAssertEqual(session.panel.aspectRatio, .zero)
        // Locking changed the frame to match the video. After unlocking,
        // choose an arbitrary shape again and verify that it persists.
        session.panel.setFrame(small, display: true)
        XCTAssertEqual(session.panel.frame, small)
        session.finish()
        XCTAssertTrue(web.superview === engine)
        window.contentView = engine
        let returned = try await web.evaluateJavaScript(
            "original===document.querySelector('video') && !original.hasAttribute('popover') && original.controls && original.getAttribute('style')==='width:240px' && !original.paused"
        )
        XCTAssertEqual(returned as? Bool, true)
        XCTAssertNil(FreeformPiP.current)
        let reopened = await FreeformPiP.start(engine)
        XCTAssertTrue(reopened)
        XCTAssertEqual(FreeformPiP.current?.panel.frame, small)
        engine.load(urlString: "about:blank")
        XCTAssertNil(FreeformPiP.current)
        XCTAssertTrue(web.superview === engine)
    }

    func testFreeformControlLayoutAndLiveVideo() throws {
        _ = NSApplication.shared
        let canvas = VideoCanvas(frame: .zero)
        canvas.update(paused: false, muted: false, time: 1382, duration: 5320)
        XCTAssertEqual(VideoCanvas.time(1382), "23:02")
        XCTAssertEqual(VideoCanvas.time(5320), "1:28:40")
        for size in [
            NSSize(width: 144, height: 90), NSSize(width: 144, height: 160),
            NSSize(width: 420, height: 236), NSSize(width: 700, height: 140),
        ] {
            canvas.frame = NSRect(origin: .zero, size: size)
            canvas.needsLayout = true
            canvas.layoutSubtreeIfNeeded()
            let controls: [NSView] = [
                canvas.close, canvas.restore, canvas.mute, canvas.lock,
                canvas.rewind, canvas.play, canvas.forward, canvas.timeline,
            ]
            let visible = controls.filter { !$0.isHidden }
            for (i, view) in visible.enumerated() {
                XCTAssertTrue(canvas.bounds.contains(view.frame), "\(view.frame) inside \(size)")
                for other in visible.dropFirst(i + 1) {
                    XCTAssertFalse(view.frame.intersects(other.frame), "\(view.frame) meets \(other.frame)")
                }
            }
        }
        canvas.update(paused: true, muted: true, time: 5, duration: 0)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(canvas.timeline.isHidden && canvas.rewind.isHidden && canvas.forward.isHidden)
        XCTAssertEqual(canvas.play.toolTip, "Play")
        XCTAssertEqual(canvas.mute.toolTip, "Unmute")
    }

    func testPageWithoutVideoReportsUnavailable() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let engine = EngineView(frame: .zero, configuration: config)
        defer { engine.tearDown() }
        let result = try await engine.webView.evaluateJavaScript(PictureInPicture.toggleScript)
        XCTAssertEqual(result as? String, "unavailable")
    }
}
