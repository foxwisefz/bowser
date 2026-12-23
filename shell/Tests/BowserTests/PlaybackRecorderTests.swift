import JavaScriptCore
import XCTest
import WebKit
@testable import Bowser

final class PlaybackRecorderTests: XCTestCase {
    private func events(_ scenario: String) -> [String] {
        let js = JSContext()!
        js.evaluateScript("""
        const handlers={}, reports=[], window={webkit:{messageHandlers:{bowserPlayback:{
          postMessage:m=>reports.push(m.kind)
        }}}}, document={visibilityState:'visible',addEventListener:(k,f)=>handlers[k]=f};
        let now=0,total=100,dropped=3,innerWidth=800,innerHeight=600;
        const performance={now:()=>now};
        class HTMLVideoElement {
          getBoundingClientRect(){return {width:500,height:300,left:0,top:0,right:500,bottom:300}}
          getVideoPlaybackQuality(){return {totalVideoFrames:total,droppedVideoFrames:dropped}}
        }
        const v=Object.assign(new HTMLVideoElement(),{isConnected:true,readyState:4,videoWidth:1920,
          videoHeight:800,playbackRate:1,currentTime:20});
        function emit(type){handlers[type]({type,target:v})}
        function run(n,lost=1){
          for(let i=0;i<n;i++){now+=1000;total++;dropped+=lost;v.currentTime++;emit('timeupdate')}
        }
        \(PlaybackMonitor.script)
        \(scenario)
        """)
        XCTAssertNil(js.exception, js.exception?.toString() ?? "")
        return js.evaluateScript("reports").toArray() as? [String] ?? []
    }

    func testSustainedLossAfterHealthyPlaybackOncePerEpisode() {
        XCTAssertTrue(events("emit('playing');total+=7;dropped+=7;for(let i=0;i<6;i++){now+=1000;v.currentTime++;emit('timeupdate')}").contains("allDropped"))
        XCTAssertEqual(events("emit('playing');run(10,0);run(4)").filter { $0 == "allDropped" }.count, 0)
        XCTAssertEqual(events("run(10,0);run(22);run(1,0);run(6)").filter { $0 == "allDropped" }.count, 2)
        XCTAssertEqual(events("run(7,0);v.error={code:3};emit('error')").last, "decodeError")
        XCTAssertFalse(events("v.error={code:2};emit('error')").contains("decodeError"))
    }

    func testPiPTracksHiddenPlaybackAndDeduplicatesPresentationEvents() {
        let reports = events("""
            document.visibilityState='hidden';
            v.webkitPresentationMode='picture-in-picture';emit('webkitpresentationmodechanged');
            document.pictureInPictureElement=v;emit('enterpictureinpicture');
            run(7);v.error={code:3};emit('error');
            v.webkitPresentationMode='inline';document.pictureInPictureElement=null;
            emit('leavepictureinpicture');emit('webkitpresentationmodechanged');run(7);
            """)
        XCTAssertEqual(reports, ["pipEnter","pipQuality","pipAllDropped","pipDecodeError","pipExit"])
        XCTAssertTrue(PlaybackTrace.Kind.pipAllDropped.savesIncident)
        XCTAssertTrue(PlaybackTrace.Kind.pipDecodeError.savesIncident)
        XCTAssertFalse(PlaybackTrace.Kind.pipEnter.savesIncident)
    }

    func testSwitchingModesResetsFrameBaselineAndCannotForgeMCP() {
        let reports = events("""
            run(4);document.pictureInPictureElement=v;run(4);
            document.pictureInPictureElement=null;run(4)
            """)
        XCTAssertEqual(reports, ["quality","pipEnter","pipQuality","pipExit","quality"])
        for kind in [PlaybackTrace.Kind.mcpPageText, .mcpActivateTab, .mcpListTabs, .mcpOpenOrFocus] {
            XCTAssertFalse(kind.mediaEvent)
            XCTAssertFalse(kind.savesIncident)
        }
    }

    func testIgnoresInactiveAndInterruptedSamples() {
        for condition in ["v.paused=true", "v.seeking=true", "v.readyState=2", "v.videoWidth=0",
                          "document.visibilityState='hidden'", "document.pictureInPictureElement=v",
                          "v.checkVisibility=()=>false", "v.srcObject={}", "v.playbackRate=4",
                          "emit('waiting')", "emit('seeking')", "now+=10000", "emit('visibilitychange')"] {
            XCTAssertFalse(events("run(4);\(condition);run(4)").contains("allDropped"), condition)
        }
        XCTAssertFalse(events("run(4);total=0;dropped=0;run(4)").contains("allDropped"))
    }

    func testIncidentSurvivesFreshTraceAndRotatesOnlyItsOwnFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var trace = PlaybackTrace()
        for i in 0..<1250 {
            trace.append(.init(time: Date(), kind: .open, tab: UInt64(i), total: nil, dropped: nil))
        }
        XCTAssertLessThanOrEqual(trace.events.count, 1024)
        trace.samples = [.init(time: Date(), candidates: [
            PlaybackGPU(pid: 10, surfaceRegions: 16700, mappedBytes: 100000, partial: false)
        ])]
        for i in 1...6 {
            trace.append(.init(time: Date(), kind: .allDropped, tab: 2, total: UInt32(i), dropped: UInt32(i)))
            try trace.save(in: dir)
        }
        let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(urls.count, 4)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let saved = try urls.map { try decoder.decode(PlaybackTrace.self, from: Data(contentsOf: $0)) }
        XCTAssertEqual(saved.compactMap { $0.events.last?.total }.sorted(), [3,4,5,6])
        XCTAssertEqual(saved.first?.samples.first?.candidates.first?.surfaceRegions, 16700)
    }

    @MainActor func testIsolatedWebKitIncident() async throws {
        guard let home = ProcessInfo.processInfo.environment["BOWSER_HOME"], home.hasPrefix("/tmp/bowser-nav-") else {
            throw XCTSkip("Requires an isolated /tmp/bowser-nav-* BOWSER_HOME")
        }
        _ = NSApplication.shared
        let engine = EngineView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        defer { engine.tearDown() }
        let web = engine.webView
        web.loadHTMLString("<video></video>", baseURL: URL(string: "https://example.test/private-marker"))
        for _ in 0..<150 {
            if !web.isLoading, (try? await web.evaluateJavaScript("!!document.querySelector('video')") as? Bool) == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let exposed = try await web.evaluateJavaScript("!!window.webkit?.messageHandlers?.bowserPlayback")
        XCTAssertEqual(exposed as? Bool, false)
        let script = """
            const video = document.querySelector('video');
            Object.defineProperty(document,'visibilityState',{value:'visible'});
            Object.defineProperty(video,'error',{value:{code:3}});
            video.getBoundingClientRect=()=>({width:300,height:200,right:300,bottom:200,left:0,top:0});
            video.checkVisibility=()=>true;
            video.dispatchEvent(new Event('error'));
            video.dispatchEvent(new Event('error'));
            true
            """
        let fired: Bool = try await withCheckedThrowingContinuation { reply in
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                reply.resume(with: result.map { $0 as? Bool == true })
            }
        }
        XCTAssertTrue(fired)
        let dir = BowserPaths.home.appendingPathComponent("diagnostics/playback")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        for _ in 0..<150 {
            let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in urls {
                let data = try Data(contentsOf: url)
                let trace = try decoder.decode(PlaybackTrace.self, from: data)
                guard trace.browserPID == getpid(), trace.events.last?.tab == engine.webviewId else { continue }
                XCTAssertEqual(trace.events.last?.kind, .decodeError)
                XCTAssertFalse(trace.samples.isEmpty)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-marker"))
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("No incident from isolated WebKit monitor")
    }
}
