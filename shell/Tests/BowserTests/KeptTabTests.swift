import AppKit
import BowserSurfaceKit
import XCTest
@testable import Bowser

@MainActor final class KeptTabTests: XCTestCase {
    func testKeepProtectsOnlyTargetUntilReleased() throws {
        _ = NSApplication.shared
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let first = try XCTUnwrap(host.activeTab)
        let target = host.openTab(activate: false)
        let drag = TabAppDragView()
        drag.webviewID = target.webviewId
        drag.isAuthorized = { false }
        drag.toggleKeepFromMenu()
        XCTAssertFalse(target.isKept)
        drag.isAuthorized = { true }
        drag.toggleKeepFromMenu()
        XCTAssertTrue(target.isKept)
        XCTAssertFalse(first.isKept)
        XCTAssertFalse(SurfaceServices.shared.closeTab(target.webviewId))
        drag.closeFromMenu()
        host.closeTab(target)
        XCTAssertEqual(host.tabs.count, 2)
        XCTAssertTrue(host.activeTab === first)
        host.closeTab(first)
        XCTAssertEqual(host.tabs.count, 1)
        XCTAssertFalse(host.windowShouldClose(try XCTUnwrap(host.window)))
        drag.toggleKeepFromMenu()
        XCTAssertFalse(target.isKept)
        XCTAssertTrue(host.windowShouldClose(try XCTUnwrap(host.window)))
    }
}
