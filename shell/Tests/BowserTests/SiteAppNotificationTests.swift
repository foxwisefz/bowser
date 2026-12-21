import AppKit
import JavaScriptCore
import XCTest
@testable import Bowser

final class SiteAppNotificationTests: XCTestCase {
    @MainActor func testModLinkBindsToProfileStoreAndRejectsInvalidURLs() throws {
        let saved = Profile.all
        defer { Profile.all = saved }
        var work = Profile(id: "work", name: "Work", tint: nil, icon: nil, uuid: UUID().uuidString)
        Profile.all = [.defaultProfile, work]
        let url = "https://build.example/run/42?attempt=2#step"
        let link = try XCTUnwrap(ModDestination(url: url, profile: work.id))
        XCTAssertEqual(ModDestination(userInfo: link.userInfo), link)
        XCTAssertNil(ModDestination(url: url, profile: nil))
        for invalid in ["javascript:alert(1)", "file:///tmp/file", "//host", "https://user:pw@host", "https://"] {
            XCTAssertNil(ModDestination(url: invalid, profile: work.id))
        }
        Profile.all = [.defaultProfile]
        XCTAssertNil(ModDestination(userInfo: link.userInfo))
        work.uuid = UUID().uuidString
        Profile.all.append(work)
        XCTAssertNil(ModDestination(userInfo: link.userInfo))
    }

    @MainActor func testModLinkReusesOnlyExactProfileTabAndOpensMissingURL() async throws {
        _ = NSApplication.shared
        let saved = Profile.all
        let work = Profile(id: "work", name: "Work", tint: nil, icon: nil, uuid: UUID().uuidString)
        Profile.all = [.defaultProfile, work]
        let personal = BrowserWindowController(profile: .defaultProfile)
        let owner = BrowserWindowController(profile: work)
        defer { owner.window?.close(); personal.window?.close(); Profile.all = saved }
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        for _ in 0..<100 where server.origin == nil { try await Task.sleep(for: .milliseconds(20)) }
        let url = try XCTUnwrap(server.origin) + "/run?attempt=2#step"
        let app = AppDelegate()
        let target = try XCTUnwrap(ModDestination(url: url, profile: work.id))
        let other = personal.openTab(activate: false)
        other.restore(urlString: url)
        let original = owner.activeTab
        target.open(in: app)
        XCTAssertEqual(owner.tabs.count, 2)
        XCTAssertEqual(personal.tabs.count, 2)
        XCTAssertFalse(personal.activeTab === other)
        let opened = try XCTUnwrap(owner.activeTab)
        XCTAssertEqual(opened.currentURLString, url)
        owner.activate(try XCTUnwrap(original))
        target.open(in: app)
        XCTAssertTrue(owner.activeTab === opened)
        XCTAssertEqual(owner.tabs.count, 2)
        try XCTUnwrap(ModDestination(url: url + "2", profile: work.id)).open(in: app)
        XCTAssertEqual(owner.tabs.count, 3)
    }

    @MainActor func testSecureOriginSeparatesPortsAndRejectsInsecurePages() {
        XCTAssertEqual(SiteAppNotifications.origin(URL(string: "https://example.com:443/path")), "https://example.com")
        XCTAssertEqual(SiteAppNotifications.origin(URL(string: "https://example.com:8443/path")), "https://example.com:8443")
        XCTAssertNil(SiteAppNotifications.origin(URL(string: "http://example.com")))
        XCTAssertNil(SiteAppNotifications.origin(URL(string: "file:///tmp/page.html")))
    }

    @MainActor func testNotificationBridgePermissionDeliveryClickAndClose() throws {
        let context = JSContext()!
        context.evaluateScript("""
        var window=globalThis; window.top=window;
        var location={protocol:'https:'}, crypto={randomUUID:()=> 'document-1'};
        var Event=class { constructor(type){this.type=type;} };
        var EventTarget=class { dispatchEvent(e) {} };
        var DOMException=Error;
        window.addEventListener=()=>{};
        var calls=[], allowed='default';
        function result(value) {return {then:fn=>{fn(value);return result(value);},catch:()=>{}};}
        window.webkit={messageHandlers:{bowserNotifications:{postMessage:body=>{
          calls.push(body);
          if(body.op==='request') allowed='granted';
          return result(body.op==='show'?'native-id':allowed);
        }}}};
        """)
        context.evaluateScript(SiteAppNotifications.script)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("Notification.permission")?.toString(), "default")
        context.evaluateScript("var refused=false; try {new Notification('too soon');} catch(e){refused=true;}")
        XCTAssertEqual(context.evaluateScript("refused")?.toBool(), true)
        context.evaluateScript("Notification.requestPermission(); var n=new Notification('Title',{body:'Body',tag:'thread'}); var clicks=0;n.onclick=()=>clicks++;")
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("calls.find(c=>c.op==='show').body")?.toString(), "Body")
        XCTAssertEqual(context.evaluateScript("__bowserNotificationClick('different-document','1')")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("__bowserNotificationClick('document-1','1')")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("clicks")?.toInt32(), 1)
        context.evaluateScript("n.close()")
        XCTAssertEqual(context.evaluateScript("calls.find(c=>c.op==='close').identifier")?.toString(), "native-id")
        XCTAssertEqual(context.evaluateScript("__bowserNotificationClick('document-1','1')")?.toBool(), false)
        XCTAssertNil(context.exception)
    }
}
