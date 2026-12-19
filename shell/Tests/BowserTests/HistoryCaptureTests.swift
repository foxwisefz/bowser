import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor private final class HistoryRecorder: NSObject, WKScriptMessageHandler {
    var batches: [[String: Any]] = []
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] { batches.append(body) }
    }
    var records: [[String: Any]] { batches.flatMap { $0["records"] as? [[String: Any]] ?? [] } }
}

@MainActor final class HistoryCaptureTests: XCTestCase {
    private func run(_ web: WKWebView, _ script: String, arguments: [String: Any] = [:], world: WKContentWorld = HistoryCapture.world) async throws -> Bool? {
        try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: world) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value as? Bool)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }
    private func fixture() async throws -> (WKWebView, NSWindow, HistoryRecorder) {
        _ = NSApplication.shared
        let recorder = HistoryRecorder(), config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(recorder, contentWorld: HistoryCapture.world, name: "bowserHistory")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 700, height: 550), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = web; window.orderBack(nil)
        web.loadHTMLString("""
        <html><head><title>Fixture network page</title><style>.hidden{display:none}button{background:rgb(246,130,31)}</style></head>
        <body><article id="post"><p>First observed post about solar energy.</p><input value="secret-input"><div contenteditable>secret-draft</div><span class="hidden">secret-hidden</span><a rel="bookmark" href="/post/first">Open post</a></article><button>Orange network services</button><p style="visibility:hidden">secret-invisible</p><p style="opacity:0">secret-transparent</p></body></html>
        """, baseURL: URL(string: "https://fixture.test/feed"))
        for _ in 0..<200 {
            if !web.isLoading, (try? await web.evaluateJavaScript("document.title")) as? String == "Fixture network page" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await run(web, HistoryCapture.script)
        _ = try await run(web, "__bowserHistory.start('test',false)")
        return (web, window, recorder)
    }
    func testLocalHTMLCapturesVisibleTextAtOriginalFragment() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Sample Atlas (1).html")
        try """
        <title>Local Atlas</title><article id="lab">
        <p>Visible research notes about astronomy.</p>
        <a href="https://example.test/bookmark" rel="bookmark">Research reference</a>
        <span data-private>secret note</span><input value="secret draft">
        </article><div>Visible project milestones</div>
        """.write(to: file, atomically: true, encoding: .utf8)
        let address = file.absoluteString + "#lab"
        let recorder = HistoryRecorder(), config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let engine = EngineView(frame: CGRect(x: 0, y: 0, width: 700, height: 550), configuration: config)
        let web = engine.webView
        let controller = web.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "bowserHistory", contentWorld: HistoryCapture.world)
        controller.add(recorder, contentWorld: HistoryCapture.world, name: "bowserHistory")
        let window = NSWindow(contentRect: engine.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = engine
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; engine.tearDown() }
        engine.load(urlString: address)
        for _ in 0..<200 where web.isLoading || web.title != "Local Atlas" {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(web.url?.absoluteString, address)
        _ = try await run(web, HistoryCapture.script)
        _ = try await run(web, "__bowserHistory.start('local',true)")
        for _ in 0..<150 where recorder.records.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        let text = recorder.records.compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(text.contains("astronomy"))
        XCTAssertTrue(text.contains("milestones"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertTrue(recorder.batches.allSatisfy { $0["url"] as? String == address })
        XCTAssertTrue(recorder.records.allSatisfy { $0["url"] as? String == address && $0["title"] as? String == "Local Atlas" })
    }

    func testCapturesAppliedColorAndPermalinkButExcludesEditableAndHiddenText() async throws {
        let (web, window, recorder) = try await fixture()
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<100 { if recorder.records.count >= 2 { break }; try await Task.sleep(for: .milliseconds(30)) }
        let json = try String(decoding: JSONSerialization.data(withJSONObject: recorder.records), as: UTF8.self)
        XCTAssertTrue(json.contains("First observed post"), json)
        XCTAssertTrue(recorder.records.contains { ($0["url"] as? String) == "https://fixture.test/post/first" })
        XCTAssertTrue(json.contains("orange"), json)
        XCTAssertFalse(json.contains("secret-"), json)
        _ = web
    }
    func testRecycledFeedTextSurvivesAndStopDisconnectsObservers() async throws {
        let (web, window, recorder) = try await fixture()
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<100 { if !recorder.records.isEmpty { break }; try await Task.sleep(for: .milliseconds(30)) }
        _ = try await web.evaluateJavaScript("document.getElementById('post').innerHTML='<p>Second observed post about gardening.</p><a rel=bookmark href=/post/second>Open post</a>'")
        for _ in 0..<100 {
            if recorder.records.contains(where: { ($0["text"] as? String)?.contains("Second observed") == true }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(recorder.records.contains { ($0["text"] as? String)?.contains("First observed") == true })
        XCTAssertTrue(recorder.records.contains { ($0["text"] as? String)?.contains("Second observed") == true })
        _ = try await run(web, "__bowserHistory.stop()")
        let count = recorder.records.count
        _ = try await web.evaluateJavaScript("document.getElementById('post').textContent='Must not be captured after pause'")
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(recorder.records.count, count)
    }
    func testInitialPictureWithoutAltTextCanBeCropped() async throws {
        let (web, window, recorder) = try await fixture()
        defer { window.orderOut(nil); window.contentView = nil }
        _ = try await run(web, "__bowserHistory.stop()")
        _ = try await run(web, """
        document.body.replaceChildren();
        const canvas=document.createElement('canvas');canvas.width=160;canvas.height=160;
        const ctx=canvas.getContext('2d');ctx.fillStyle='orange';ctx.fillRect(0,0,160,160);
        const image=new Image();image.src=canvas.toDataURL();await image.decode();document.body.append(image);
        """, world: .page)
        recorder.batches = []
        _ = try await run(web, "__bowserHistory.start('picture',true)")
        for _ in 0..<100 {
            if recorder.records.contains(where: { $0["image"] is [String: Any] }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let picture = try XCTUnwrap(recorder.records.first { $0["image"] is [String: Any] })
        XCTAssertEqual(picture["text"] as? String, "")
        let rect = try XCTUnwrap(picture["image"] as? [String: Any])
        let valid = try await run(web, HistoryCapture.validateImage, arguments: ["rect": rect, "src": rect["src"]!])
        XCTAssertEqual(valid, true)
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: rect["x"] as! Double, y: rect["y"] as! Double, width: rect["width"] as! Double, height: rect["height"] as! Double)
        configuration.snapshotWidth = 384
        let image = try await web.takeSnapshot(configuration: configuration)
        XCTAssertNotNil(image.tiffRepresentation)
    }
    func testPagePreviewSkipsEditableContentPasswordsVideoAndFrames() async throws {
        let (web, window, _) = try await fixture()
        defer { window.orderOut(nil); window.contentView = nil }
        let editable = try await run(web, "return " + HistoryCapture.validatePreview)
        XCTAssertEqual(editable, false)
        _ = try await web.evaluateJavaScript("document.body.innerHTML='<h1>Readable page</h1><input type=search>'")
        // Exercise visibility explicitly rather than depending on the frontmost app.
        _ = try await run(web, "Object.defineProperty(document,'visibilityState',{configurable:true,value:'hidden'})")
        let hidden = try await run(web, "return " + HistoryCapture.validatePreview)
        XCTAssertEqual(hidden, false)
        _ = try await run(web, "Object.defineProperty(document,'visibilityState',{configurable:true,value:'visible'})")
        let readable = try await run(web, "return " + HistoryCapture.validatePreview)
        XCTAssertEqual(readable, true)
        let configuration = HistoryCapture.previewConfiguration(bounds: web.bounds, scale: window.backingScaleFactor)
        let image = try await web.takeSnapshot(configuration: configuration)
        let pixels = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertLessThanOrEqual(pixels.width, 480, "The stored preview must stay bounded on Retina displays")
        for content in ["<input type=password style=display:none>", "<input value=private>", "<textarea>Draft</textarea>", "<video style=width:300px;height:200px></video>", "<iframe srcdoc=private></iframe>"] {
            _ = try await run(web, "document.body.innerHTML=content", arguments: ["content": content], world: .page)
            let allowed = try await run(web, "return " + HistoryCapture.validatePreview)
            XCTAssertEqual(allowed, false, content)
        }
    }

    private func feedFixture() async throws -> (WKWebView, NSWindow, HistoryRecorder) {
        _ = NSApplication.shared
        let recorder = HistoryRecorder(), config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(recorder, contentWorld: HistoryCapture.world, name: "bowserHistory")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 680, height: 540), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        // Keep WebKit rendering while XCTest is not the frontmost application.
        window.center()
        window.orderFrontRegardless()
        web.loadHTMLString("""
        <body style="height:2200px">
        <article data-testid="tweet" style="height:160px">
          <div data-testid="UserAvatar"><img width=40 height=40></div>
          <div data-testid="User-Name">Jane @jane</div>
          <a href="/jane/status/1?s=20"><time>Yesterday</time></a>
          <div data-testid="tweetText">Briefly visible</div><button>123 likes</button>
        </article>
        <article data-testid="tweet" style="margin-top:900px;height:180px">
          <a href="/test/status/3"><time>Today</time></a><div data-testid="tweetText">Below the fold</div>
        </article>
        <script>
        let c=document.createElement("canvas");c.width=40;c.height=40;
        c.getContext("2d").fillRect(0,0,40,40);document.querySelector("img").src=c.toDataURL();
        </script>
        """, baseURL: URL(string: "https://x.com/home"))
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(30)) }
        _ = try await run(web, HistoryCapture.script)
        // XCTest windows are not foreground browser windows. Simulate a visible main frame in the isolated world.
        _ = try await run(web, "Object.defineProperty(document, 'visibilityState', {value:'visible'})")
        return (web, window, recorder)
    }

    func testRecallRequiresDwellAndTracksRecycledPosts() async throws {
        let (web, window, recorder) = try await feedFixture()
        defer { window.orderOut(nil); window.contentView = nil }
        _ = try await run(web, "__bowserHistory.start('recall',true)")
        try await Task.sleep(for: .milliseconds(300))
        _ = try await web.evaluateJavaScript("""
        document.querySelector('a').href='/jane/status/2?t=tracking';
        document.querySelector('[data-testid=tweetText]').textContent='Physical devices';
        """)
        for _ in 0..<100 where recorder.records.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
        let post = try XCTUnwrap(recorder.records.first)
        XCTAssertEqual(post["url"] as? String, "https://x.com/jane/status/2")
        XCTAssertEqual(post["title"] as? String, "Jane @jane")
        XCTAssertEqual(post["text"] as? String, "Physical devices")
        XCTAssertEqual(post["appearance"] as? String, "X post")
        XCTAssertEqual((post["image"] as? [String: Any])?["width"] as? Int, 40)
        XCTAssertEqual(recorder.records.count, 1)
        let visible = try await web.evaluateJavaScript("""
        (() => {
          const next = document.querySelectorAll('article')[1];
          next.scrollIntoView({block:'center',behavior:'instant'});
          const rect = next.getBoundingClientRect();
          return rect.top >= 0 && rect.bottom <= innerHeight &&
            next.contains(document.elementFromPoint(innerWidth/2, rect.top + rect.height/2));
        })()
        """)
        XCTAssertEqual(visible as? Bool, true)
        for _ in 0..<100 where recorder.records.count < 2 { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(recorder.records.last?["url"] as? String, "https://x.com/test/status/3")
        _ = try await run(web, "__bowserHistory.stop()")
    }

    func testRecallSwitchesImageCaptureWithoutRestartingFeed() async throws {
        let (web, window, recorder) = try await feedFixture()
        defer { window.orderOut(nil); window.contentView = nil }
        _ = try await run(web, "__bowserHistory.start('recall',true)")
        for _ in 0..<100 where recorder.records.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(recorder.records.first?["url"] as? String, "https://x.com/jane/status/1")
        // A warning should switch off crops without stopping dwell on recycled rows.
        _ = try await run(web, "__bowserHistory.setImages(false)")
        _ = try await web.evaluateJavaScript("document.querySelector('a').href='/jane/status/4'")
        for _ in 0..<100 where recorder.records.count < 2 { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(recorder.records.last?["url"] as? String, "https://x.com/jane/status/4")
        XCTAssertTrue(recorder.records.last?["image"] is NSNull)
        _ = try await run(web, "__bowserHistory.setImages(true)")
        _ = try await web.evaluateJavaScript("document.querySelector('a').href='/jane/status/5'")
        for _ in 0..<100 where recorder.records.count < 3 { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(recorder.records.last?["url"] as? String, "https://x.com/jane/status/5")
        XCTAssertEqual((recorder.records.last?["image"] as? [String: Any])?["width"] as? Int, 40)
        _ = try await run(web, "__bowserHistory.stop()")
    }

    func testMailMetadataRequiresOptInAndExcludesBodies() async throws {
        _ = NSApplication.shared
        let recorder = HistoryRecorder(), config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(recorder, contentWorld: HistoryCapture.world, name: "bowserHistory")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 680, height: 540), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        web.loadHTMLString("""
        <table><tr class="zA"><td class="yW"><span email="private@example.test">Avery</span></td>
        <td><span class="bog" data-legacy-thread-id="abc123abc123abc1">Design review</span>
        <span>Confidential body</span></td></tr></table><p>Unrelated private content</p>
        """, baseURL: URL(string: "https://mail.google.com/mail/u/2/#inbox"))
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(30)) }
        _ = try await run(web, HistoryCapture.script)
        _ = try await run(web, "Object.defineProperty(document, 'visibilityState', {value:'visible'});__bowserHistory.start('off',true,false)")
        try await Task.sleep(for: .milliseconds(1250))
        XCTAssertTrue(recorder.records.isEmpty)
        _ = try await run(web, "__bowserHistory.start('on',true,true)")
        for _ in 0..<100 where recorder.records.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(recorder.records.count, 1)
        let thread = try XCTUnwrap(recorder.records.first)
        XCTAssertEqual(thread["url"] as? String, "https://mail.google.com/mail/u/2/#all/abc123abc123abc1")
        XCTAssertEqual(thread["title"] as? String, "Avery")
        XCTAssertEqual(thread["text"] as? String, "Design review")
        XCTAssertNil(thread["image"] as? [String: Any])
    }
}
