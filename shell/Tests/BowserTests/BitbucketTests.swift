import AppKit
import WebKit
import BowserSurfaceKit
import XCTest
@testable import Bowser

@MainActor final class BitbucketTests: XCTestCase {
    func testRequestsAndProfileScope() {
        for request in ["Show my open PRs", "prs", ":prs", "List my pull requests", "show me my PRs"] {
            XCTAssertTrue(BitbucketReads.matches(request))
        }
        for request in ["PRs waiting for review", "open prs.com", "ask prs", "close my prs"] {
            XCTAssertFalse(BitbucketReads.matches(request))
        }
        XCTAssertEqual(BitbucketReads.dashboardURL("https://bitbucket.org/team/project/pull-requests/2").absoluteString,
                       "https://bitbucket.org/team/workspace/overview/")
        XCTAssertEqual(BitbucketReads.dashboardURL("https://bitbucket.org.other.test/a/b"), BitbucketReads.dashboard)
        XCTAssertEqual(BitbucketReads.dashboardURL("https://bitbucket.org/dashboard/overview"), BitbucketReads.dashboard)
    }

    func testReadsOnlyAuthoredTable() async throws {
        _ = NSApplication.shared
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
        view.loadHTMLString("""
            <title>PR fixture</title>
            <table><thead><tr><th>Reviewing</th></tr></thead>
            <tbody><tr><td><a href="/team/build/pull-requests/7">Other</a></td></tr></tbody></table>
            <table><thead><tr><th>Your pull requests</th><th>Created</th></tr></thead>
            <tbody><tr><td><a href="/team/build/pull-requests/3">First</a>
            <a href="/team/build/pull-requests/3">Duplicate</a></td></tr>
            <tr><td><a href="https://other.test/team/build/pull-requests/6">Foreign</a></td></tr>
            <tr><td>Draft</td><td><a href="/team/build/pull-requests/9">Draft PR</a></td></tr>
            <tr><td><a href="/team/second/pull-requests/3">Second</a></td></tr></tbody></table>
            <table><thead><tr><th>Recently closed pull requests</th></tr></thead>
            <tbody><tr><td><a href="/team/build/pull-requests/4">Merged</a></td></tr></tbody></table>
            """, baseURL: BitbucketReads.dashboard)
        for _ in 0..<100 {
            if view.title == "PR fixture" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let raw = try await view.evaluateJavaScript(BitbucketReads.script)
        let json = try XCTUnwrap(raw as? String)
        let pulls = try JSONDecoder().decode([BitbucketReads.Pull].self, from: Data(json.utf8))
        XCTAssertEqual(pulls.map(\.title), ["First", "Second"])
        _ = try await view.evaluateJavaScript("document.querySelectorAll('table')[1].remove()")
        let missing = try await view.evaluateJavaScript(BitbucketReads.script)
        XCTAssertTrue(missing is NSNull)
    }

    func testSignedOutSessionOpensDashboard() async throws {
        guard ProcessInfo.processInfo.environment["BOWSER_TEST_BITBUCKET_SIGNOUT"] == "1" else {
            throw XCTSkip("Optional live Bitbucket redirect check")
        }
        let results = await BitbucketReads.results(.defaultProfile, store: .nonPersistent(), dashboard: BitbucketReads.dashboard)
        XCTAssertEqual(results.first?.title, "Sign in to Bitbucket")
    }

    func testLiveRowsReplaceWebAndCommandReturnOpensRepository() async throws {
        _ = NSApplication.shared
        let state = CommandPaletteState()
        state.query = "Show my open PRs"
        state.liveResults = [.init("Checking open PRs…", "Bitbucket · Work", "Live", .waiting)]
        let view = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        state.resize = { [weak window] height in window?.setContentSize(NSSize(width: 640, height: height)) }
        var chosen: CommandPaletteState.Live.Action?
        state.choose = { chosen = $0.live?.action }
        view.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        XCTAssertEqual(state.results.first?.live?.action, .waiting)
        state.liveResults = [
            .init("#379  Pin every Python package", "team/build  ·  Work", "Open", .open("one")),
            .init("#380  Reuse test image dependencies", "team/build  ·  Work", "Open", .open("two")),
            .init("Your pull requests", "Bitbucket dashboard  ·  Work", "Bitbucket", .repository("repo"))]
        state.refresh()
        XCTAssertEqual(state.results.compactMap(\.live), state.liveResults)
        XCTAssertEqual(state.results.count, 3)
        XCTAssertEqual(state.results[state.selected].live?.action, .open("one"))
        let direct = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(window.performKeyEquivalent(with: direct))
        XCTAssertEqual(chosen, .repository("repo"))
        if let path = ProcessInfo.processInfo.environment["BOWSER_PR_PREVIEW"] {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
