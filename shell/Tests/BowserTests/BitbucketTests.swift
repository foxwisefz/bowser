import AppKit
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
        let repo = BitbucketReads("team/build")!
        XCTAssertEqual(BitbucketReads(grant: repo.grant(observe: true))?.repository, "team/build")
        XCTAssertEqual(BitbucketReads.suggestion("https://bitbucket.org/team/build/pull-requests/15"), "team/build")
        XCTAssertNil(BitbucketReads.suggestion("https://bitbucket.org.other.test/a/b"))
        XCTAssertNil(BitbucketReads("team/.."))
        XCTAssertNil(BitbucketReads("team/build?override"))
        var other = Profile.defaultProfile
        other.uuid = UUID().uuidString
        XCTAssertNotEqual(other.siteAccount, Profile.defaultProfile.siteAccount)
    }

    func testOnlyOpenAuthoredAcrossPages() async throws {
        let repo = BitbucketReads("team/build")!
        let connection = try SiteConnection(grant: repo.grant(observe: true), email: "owner", token: "fixture")
        let pulls = try await repo.mine(connection) { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/2.0/user" { return (Data(#"{"uuid":"me"}"#.utf8), 200) }
            XCTAssertEqual(url.path, repo.path)
            XCTAssertEqual(url.host, "api.bitbucket.org")
            let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(params.contains(.init(name: "state", value: "OPEN")))
            if params.contains(.init(name: "page", value: "2")) {
                return (Data(#"{"values":[{"id":4,"title":"My PR","state":"OPEN","author":{"uuid":"me"}}]}"#.utf8), 200)
            }
            return (Data("""
            {"next":"https://api.bitbucket.org/2.0/repositories/team/build/pullrequests?page=2","values":[
              {"id":1,"title":"Other","author":{"uuid":"other"},"state":"OPEN"},
              {"id":2,"title":"Draft","author":{"uuid":"me"},"state":"OPEN","draft":true},
              {"id":3,"title":"Done","author":{"uuid":"me"},"state":"MERGED"}]}
            """.utf8), 200)
        }
        XCTAssertEqual(pulls.map(\.id), [4])
        do {
            _ = try await repo.mine(connection) { _ in (Data(), 401) }
            XCTFail()
        } catch SiteActionError.credentials {}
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
            .init("All repository pull requests", "team/build  ·  Work", "Bitbucket", .repository("repo")),
            .init("Manage Bitbucket", "Change repository or disconnect", "Work", .manage)]
        state.refresh()
        XCTAssertEqual(state.results.compactMap(\.live), state.liveResults)
        XCTAssertEqual(state.results.count, 4)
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
