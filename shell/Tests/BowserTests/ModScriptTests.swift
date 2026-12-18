import XCTest
import WebKit
import Network
import CryptoKit
@testable import Bowser

private final class ScriptFixture: @unchecked Sendable {
    let listener: NWListener
    var port: UInt16 { listener.port!.rawValue }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                guard let self else { connection.cancel(); return }
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let body = "<html><head><script nonce=fixture>window.pageSecret=42;String.prototype.endsWith=function(){return true};</script></head><body><div id='target'>original</div></body></html>"
                let response: String
                if request.hasPrefix("GET /socket?"), let key = request.components(separatedBy: "\r\n").first(where: {
                    $0.lowercased().hasPrefix("sec-websocket-key:")
                })?.split(separator: " ").last {
                    let challenge = String(key) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                    let accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
                    let header = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    var frames = Data(header.utf8)
                    for _ in 0..<3 { frames.append(contentsOf: [0x81, 2, 79, 75]) }
                    connection.send(content: frames, completion: .contentProcessed { _ in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { connection.cancel() }
                    })
                    return
                } else if request.hasPrefix("GET /events ") {
                    let data = "event: build\ndata: private\n\n"
                    response = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n\(data)"
                } else if request.hasPrefix("GET /live ") {
                    let page = """
                    <script>
                    window.done = [];
                    const ws = new WebSocket('ws://' + location.host + '/socket?private=yes');
                    ws.onmessage = e => done.push(e.data);
                    const es = new EventSource('/events');
                    es.addEventListener('build', e => { done.push(e.data); es.close(); });
                    fetch('/jobs?private=yes').then(r => done.push(r.status));
                    fetch('/jobs-old');
                    const x = new XMLHttpRequest();
                    x.open('GET','/status'); x.onload = () => done.push(x.status); x.send();
                    </script>
                    """
                    response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                } else if request.hasPrefix("GET /redirect ") {
                    response = "HTTP/1.1 302 Found\r\nLocation: http://localhost:\(self.port)/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Security-Policy: default-src 'none'; script-src 'nonce-fixture'; style-src 'unsafe-inline'\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                }
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
    }
    deinit { listener.cancel() }
}

private struct ScriptEvaluation: @unchecked Sendable { let value: Any? }

@MainActor private final class SignalRecorder: NSObject, WKScriptMessageHandler {
    var messages = [[String: Any]]()
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let data = message.body as? [String: Any] { messages.append(data) }
    }
}

@MainActor final class ModScriptTests: XCTestCase {
    func testNetworkWatchesObserveRealStreamsAtDocumentStart() async throws {
        let server = try ScriptFixture()
        for _ in 0..<100 where (server.listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        defer { withExtendedLifetime(server) {} }
        let host = "127.0.0.1"
        let port = try XCTUnwrap(server.listener.port)
        XCTAssertNotEqual(port.rawValue, 0)
        let base = "\(host):\(port.rawValue)"
        let rules = [("websocket","socket"), ("sse","events"), ("fetch","jobs"), ("xhr","status"), ("fetch","ignored")]
        let descriptors = rules.map { kind, path in
            ["world":"page", "source":"", "host":path == "ignored" ? "different.test" : host, "owner":"Fixture",
             "network":["id":path, "transport":kind, "event":kind == "sse" ? "build" : "message",
                        "endpoint":"\(kind == "websocket" ? "wss" : "https")://\(base)/\(path == "ignored" ? "jobs" : path)"]] as [String: Any]
        }
        let scripts = try XCTUnwrap(ModScript.parseList(descriptors))
        XCTAssertEqual(ModScript.parseList(scripts.map(\.wire)), scripts)
        let watches = scripts.compactMap(\.network)
        XCTAssertEqual(watches.count, 5)
        XCTAssertNil(NetworkWatch.source([]))
        // The loopback fixture has no TLS certificate. Only relax schemes in this test.
        let observer = try XCTUnwrap(NetworkWatch.source(watches))
            .replacingOccurrences(of: "https:", with: "http:")
            .replacingOccurrences(of: "wss:", with: "ws:")
            .replacingOccurrences(of: " || location.port", with: "")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let recorder = SignalRecorder()
        config.userContentController.add(recorder, name: "bowserNetwork")
        config.userContentController.addUserScript(WKUserScript(source: observer, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: NSRect(x: 0,y: 0,width: 400,height: 300), configuration: config)
        let navigation = view.load(URLRequest(url: URL(string: "http://\(base)/live")!))
        defer { withExtendedLifetime(navigation) {} }
        for _ in 0..<100 where recorder.messages.count < 4 { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recorder.messages.count, 4)
        XCTAssertEqual(Set(recorder.messages.compactMap { $0["token"] as? String }), Set(watches.prefix(4).map(\.token)))
        XCTAssertEqual(recorder.messages.compactMap { $0["status"] as? Int }, [200, 200])
        XCTAssertTrue(recorder.messages.allSatisfy { Set($0.keys) == ["token","status"] })
        let received = try await view.evaluateJavaScript("window.done.length") as? Int
        XCTAssertEqual(received, 6)
    }

    func testRunawayObserverIsPausedAndPageAndOtherObserversKeepWorking() async throws {
        let server = try ScriptFixture()
        for _ in 0..<100 where (server.listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        for world in ["isolated", "page"] {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let engine = EngineView(frame: .zero, configuration: config)
            defer { engine.tearDown() }
            let looping = ModScript(source: """
                globalThis.loopCalls = 0;
                globalThis.timerRan = false;
                setTimeout(() => { globalThis.timerRan = true; }, 0);
                const target = document.getElementById('target');
                new MutationObserver(() => {
                  globalThis.loopCalls++;
                  target.textContent = 'replacement ' + globalThis.loopCalls;
                }).observe(target, {childList:true});
                target.textContent = 'start';
                """, world: world, host: "127.0.0.1", owner: "LoopFixture")
            let healthy = ModScript(source: """
                globalThis.healthyCalls = 0;
                new MutationObserver(() => { globalThis.healthyCalls++; })
                  .observe(document.body, {attributes:true});
                """, world: world, host: "127.0.0.1", owner: "HealthyFixture")
            engine.applyUserContent(scripts: [looping, healthy], styles: [], reload: false)
            engine.load(urlString: "http://127.0.0.1:\(server.port)/loop")
            for _ in 0..<150 where engine.pausedScripts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            // Fail without evaluating into a starved JS queue if protection regresses.
            _ = try XCTUnwrap(engine.pausedScripts.first)
            XCTAssertEqual(engine.pausedScripts, [looping.identity])
            func eval(_ source: String) async throws -> Any? {
                let result: ScriptEvaluation = try await withCheckedThrowingContinuation { continuation in
                    engine.webView.evaluateJavaScript(source, in: nil, in: looping.contentWorld) {
                        continuation.resume(with: $0.map { ScriptEvaluation(value: $0) })
                    }
                }
                return result.value
            }
            try await Task.sleep(for: .milliseconds(100))
            let observedCount = try await eval("loopCalls")
            let count = try XCTUnwrap(observedCount as? Int)
            XCTAssertGreaterThan(count, 0)
            XCTAssertLessThanOrEqual(count, 100)
            let timer = try await eval("timerRan") as? Bool
            XCTAssertEqual(timer, true)
            _ = try await eval("globalThis.nativeCalls=0; globalThis.siteObserver=new window.MutationObserver(()=>globalThis.nativeCalls++); siteObserver.observe(document.body,{attributes:true}); document.body.setAttribute('data-test','1');")
            try await Task.sleep(for: .milliseconds(50))
            let healthyCount = try await eval("healthyCalls") as? Int
            let nativeCount = try await eval("nativeCalls") as? Int
            XCTAssertEqual(healthyCount, 1)
            XCTAssertEqual(nativeCount, 1)
            let finalCount = try await eval("loopCalls") as? Int
            XCTAssertEqual(finalCount, count)
        }
    }

    func testReinstallDisconnectsPreviousObserversAndNormalCallbacksCanYield() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.loadHTMLString("<body>fixture</body>", baseURL: nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let source = try XCTUnwrap(ModScript.guardedSource("""
            globalThis.calls = globalThis.calls || 0;
            new MutationObserver(() => { globalThis.calls++; }).observe(document.body,{attributes:true});
            """))
        for _ in 0..<2 {
            let _: ScriptEvaluation = try await withCheckedThrowingContinuation { continuation in
                web.callAsyncJavaScript(source, arguments: ["expectedURL": "about:blank", "scriptKey": "same-script", "scriptToken": "fixture"], in: nil, in: .page) {
                    continuation.resume(with: $0.map { ScriptEvaluation(value: $0) })
                }
            }
        }
        let result: ScriptEvaluation = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript("const channel=new MessageChannel(); for(let i=0;i<120;i++){document.body.setAttribute('data-test',String(i));await new Promise(r=>{channel.port1.onmessage=r;channel.port2.postMessage(0);});} channel.port1.close();channel.port2.close();return globalThis.calls;", arguments: [:], in: nil, in: .page) {
                continuation.resume(with: $0.map { ScriptEvaluation(value: $0) })
            }
        }
        XCTAssertEqual(result.value as? Int, 120)
    }

    func testDescriptorsFailClosedAndMatchNativeOrigins() {
        XCTAssertEqual(ModScript.parseList(["x"])?.first?.world, "isolated")
        XCTAssertNil(ModScript.guardedSource("}); globalThis.escaped=true; (function(){"))
        XCTAssertNotNil(ModScript.guardedSource("var location = 'local'; return location;"))
        XCTAssertEqual(ModScript.parseList([["source": "x", "world": "unknown"]]), [])
        let scoped = ModScript(source: "private", host: "bank.example")
        XCTAssertTrue(scoped.matches(URL(string: "https://a.bank.example")!))
        XCTAssertFalse(scoped.matches(URL(string: "https://notbank.example")!))
        XCTAssertFalse(scoped.matches(URL(string: "https://bank.example.evil")!))
        XCTAssertFalse(scoped.matches(URL(string: "file:///bank.example")!))
        XCTAssertEqual(ModScript.declaredWorld("// bowser-profile: work\n// bowser-world: page\ncode"), "page")
        XCTAssertEqual(ModScript.declaredWorld("code\n// bowser-world: page"), "isolated")
    }

    func testIsolationCapabilityNativeTargetingAndRedirectRace() async throws {
        let server = try ScriptFixture()
        for _ in 0..<100 where (server.listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let engine = EngineView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        defer { engine.tearDown() }
        let isolated = ModScript(source: "globalThis.modSecret=123;document.getElementById('target').textContent='isolated';globalThis.pageWasHidden=(typeof pageSecret==='undefined');", host: "127.0.0.1")
        let page = ModScript(source: "globalThis.explicitPageResult=pageSecret+1;", world: "page", host: "127.0.0.1")
        let foreign = ModScript(source: "globalThis.foreignPayloadRan=true;", host: "bank.example")
        engine.applyUserContent(scripts: [isolated, page, foreign], styles: [], reload: false)
        XCTAssertFalse(engine.webView.configuration.userContentController.userScripts.contains { $0.source.contains("modSecret") || $0.source.contains("foreignPayloadRan") })
        func call(_ source: String, arguments: [String: Any], world: WKContentWorld) async throws -> Any? {
            let result: ScriptEvaluation = try await withCheckedThrowingContinuation { continuation in
                engine.webView.callAsyncJavaScript(source, arguments: arguments, in: nil, in: world) { result in
                    continuation.resume(with: result.map { ScriptEvaluation(value: $0) })
                }
            }
            return result.value
        }
        func eval(_ source: String, world: WKContentWorld = .page) async throws -> Any? {
            let result: ScriptEvaluation = try await withCheckedThrowingContinuation { continuation in
                engine.webView.evaluateJavaScript(source, in: nil, in: world) { result in
                    continuation.resume(with: result.map { ScriptEvaluation(value: $0) })
                }
            }
            return result.value
        }
        func wait(_ condition: String) async throws {
            for _ in 0..<100 {
                if (try? await eval(condition)) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Timed out: \(condition)")
        }
        engine.load(urlString: "http://127.0.0.1:\(server.port)/allowed")
        try await wait("globalThis.explicitPageResult===43")
        let hidden = try await eval("typeof modSecret==='undefined' && typeof foreignPayloadRan==='undefined'")
        XCTAssertEqual(hidden as? Bool, true)
        let privateState = try await eval("modSecret===123 && pageWasHidden", world: ModScript.isolatedWorld)
        XCTAssertEqual(privateState as? Bool, true)
        let dom = try await eval("document.getElementById('target').textContent")
        XCTAssertEqual(dom as? String, "isolated")
        engine.load(urlString: "http://127.0.0.1:\(server.port)/redirect")
        try await wait("location.hostname==='localhost' && document.readyState==='complete'")
        try await Task.sleep(for: .milliseconds(150))
        let denied = try await eval("typeof explicitPageResult==='undefined' && document.getElementById('target').textContent==='original'")
        XCTAssertEqual(denied as? Bool, true)
        let late = try await call(try XCTUnwrap(ModScript.guardedSource("globalThis.latePayload=true")),
            arguments: ["expectedURL": "http://127.0.0.1:\(server.port)/allowed"], world: .page)
        XCTAssertEqual(late as? Bool, false)
        let lateMissing = try await eval("typeof latePayload==='undefined'")
        XCTAssertEqual(lateMissing as? Bool, true)
    }
}
