import AppKit
import WebKit
import XCTest
@testable import Bowser

@MainActor final class WebsiteDialogTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<160 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw WaitFailure.timeout
    }
    enum WaitFailure: Error { case timeout }

    private func fixture() async throws -> BrowserWindowController {
        _ = NSApplication.shared
        let owner = BrowserWindowController(profile: .defaultProfile)
        owner.window?.makeKeyAndOrderFront(nil)
        let web = try XCTUnwrap(owner.activeTab?.webView)
        web.loadHTMLString("<title>Sign in</title><input autocomplete=username><input type=password autocomplete=current-password>",
                           baseURL: URL(string:"https://signin.test/"))
        try await wait { web.title == "Sign in" && !web.isLoading }
        return owner
    }

    private func fields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { fields($0) }
    }

    func testDialogsThroughWebKit() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let window = try XCTUnwrap(owner.window)
        let web = try XCTUnwrap(owner.activeTab?.webView)
        for (script, accept, expected) in [
            ("alert('hello'); 'resumed'", true, "resumed"),
            ("String(confirm('continue?'))", false, "false"),
            ("String(confirm('continue?'))", true, "true"),
            ("String(prompt('label','default'))", true, "reply"),
            ("String(prompt('label','default'))", false, "null")
        ] {
            var value: String?
            web.evaluateJavaScript(script) { result, _ in value = result as? String }
            try await wait { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            let inputs = fields(try XCTUnwrap(sheet.contentView))
            XCTAssertTrue(inputs.contains { $0.stringValue.contains("signin.test") })
            if script.contains("prompt") {
                let field = try XCTUnwrap(inputs.first { $0.isEditable })
                XCTAssertEqual(field.stringValue, "default")
                field.stringValue = "reply"
            }
            window.endSheet(sheet, returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            try await wait { value != nil && window.attachedSheet == nil }
            XCTAssertEqual(value, expected)
        }
    }

    func testSwitchCancelsAndBackgroundCannotPrompt() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let web = try XCTUnwrap(owner.activeTab?.webView)
        var answer: Bool?
        web.evaluateJavaScript("confirm('approve?')") { value, _ in answer = value as? Bool }
        try await wait { owner.window?.attachedSheet != nil }
        _ = owner.openTab()
        try await wait { answer != nil && owner.window?.attachedSheet == nil }
        XCTAssertEqual(answer,false)
        var hidden: String?
        web.evaluateJavaScript("String(prompt('hidden'))") { value, _ in hidden = value as? String }
        try await wait { hidden != nil }
        XCTAssertEqual(hidden,"null")
        XCTAssertNil(owner.window?.attachedSheet)
    }

    func testPasswordSetup() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let window = try XCTUnwrap(owner.window)
        let web = try XCTUnwrap(owner.activeTab?.webView)
        let status = await BrowserSignIn.availability(web)
        XCTAssertTrue(status?.contains("signin.test") == true)
        BrowserSignIn.show(owner)
        try await wait { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(sheet.frame.width, 400)
        if let path = ProcessInfo.processInfo.environment["BOWSER_SIGNIN_PREVIEW"] {
            let view = try XCTUnwrap(sheet.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        window.endSheet(sheet)
    }

    func testEditedTabCanCloseWhenWebsiteDoesNotObject() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let edited = try XCTUnwrap(owner.activeTab)
        edited.noteUserEdit()
        owner.closeTab(edited)
        try await wait { !owner.tabs.contains { $0 === edited } }
    }

    func testSiteCanCancelDeparture() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let tab = try XCTUnwrap(owner.activeTab)
        let web = tab.webView
        let window = try XCTUnwrap(owner.window)
        _ = try await web.evaluateJavaScript("window.onbeforeunload = e => {e.preventDefault(); e.returnValue = true}; true")
        let point = web.convert(CGPoint(x: 50, y: 14), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with:type,location:point,modifierFlags:[], timestamp:ProcessInfo.processInfo.systemUptime,
                windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1))
            window.sendEvent(event)
        }
        try await Task.sleep(for:.milliseconds(150))
        tab.noteUserEdit()
        owner.closeTab(tab)
        try await wait { window.attachedSheet != nil || owner.tabs.isEmpty }
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode:.alertSecondButtonReturn)
        try await wait { window.attachedSheet == nil && tab.cancelWebsiteDialog == nil }
        XCTAssertTrue(owner.activeTab === tab)
        _ = try await web.evaluateJavaScript("document.title = 'Still open'")
        owner.closeTab(tab)
        try await wait { window.attachedSheet != nil || owner.tabs.isEmpty }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode:.alertFirstButtonReturn) }
        try await wait { owner.tabs.isEmpty }
    }

    func testPrintMenuAndDelegate() async throws {
        let owner = try await fixture()
        defer { owner.window?.close() }
        let tab = try XCTUnwrap(owner.activeTab)
        XCTAssertTrue(tab.responds(to: NSSelectorFromString("_webView:printFrame:")))
        XCTAssertTrue(tab.responds(to: NSSelectorFromString("_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:")))
        XCTAssertTrue(tab.responds(to: NSSelectorFromString("webView:didReceiveAuthenticationChallenge:completionHandler:")))
        let operation = tab.webView.printOperation(with: NSPrintInfo.shared.copy() as! NSPrintInfo)
        XCTAssertTrue(operation.showsPrintPanel)
    }

    func testHTTPAuthenticationScope() {
        let space = URLProtectionSpace(host: "signin.test", port: 443, protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        XCTAssertTrue(EngineView.mayPromptForHTTP(space, page: URL(string: "https://signin.test"), failures: 0))
        for page in ["http://signin.test", "https://other.test", "https://signin.test:8443"] {
            XCTAssertFalse(EngineView.mayPromptForHTTP(space, page: URL(string: page), failures: 0))
        }
        XCTAssertFalse(EngineView.mayPromptForHTTP(space, page: URL(string: "https://signin.test"), failures: 3))
    }
}
