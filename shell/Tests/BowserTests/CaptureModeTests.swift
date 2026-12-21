import AppKit
import XCTest
@testable import Bowser

final class CaptureModeTests: XCTestCase {
    @MainActor func testProfileChromeFollowsProfileCountIncludingDuringCapture() throws {
        _ = NSApplication.shared
        let original = Profile.all
        defer { Profile.all = original }
        Profile.all = [.defaultProfile]
        let browser = BrowserWindowController(profile: .defaultProfile)
        defer { browser.window?.close() }
        let indicator = browser.captureChromeViews[1]
        XCTAssertTrue(indicator.isHidden)
        XCTAssertTrue(indicator.isHidden)
        Profile.all.append(Profile(id: "work", name: "Work", tint: nil, icon: nil, uuid: UUID().uuidString))
        browser.profileDidChange()
        XCTAssertFalse(indicator.isHidden)
        browser.setCaptureMode(true)
        Profile.all = [.defaultProfile]
        browser.profileDidChange()
        browser.setCaptureMode(false)
        XCTAssertTrue(indicator.isHidden)
    }

    func testManualModeSurvivesSharingEnding() {
        var state = CaptureModeState()
        XCTAssertFalse(state.isEnabled)
        state.toggle()
        state.updateSharing(true)
        state.updateSharing(false)
        XCTAssertTrue(state.isEnabled)
        state.toggle()
        XCTAssertFalse(state.isEnabled)
    }

    func testSharingLeavesChromeVisibleByDefaultAndStillPausesHistory() {
        var state = CaptureModeState()
        state.updateSharing(true)
        XCTAssertFalse(state.isEnabled)
        XCTAssertTrue(state.pausesHistoryCapture)
        state.automatic = true
        XCTAssertTrue(state.isEnabled)
        state.automatic = false
        XCTAssertFalse(state.isEnabled)
        state.updateSharing(false)
        XCTAssertFalse(state.pausesHistoryCapture)
        state.toggle()
        XCTAssertTrue(state.pausesHistoryCapture)
    }

    @MainActor func testOptInPersistsAndCanBeRemoved() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let item = NSMenuItem(title: "", action: #selector(CaptureMode.toggleAutomaticCaptureMode(_:)), keyEquivalent: "")
        for expected: NSControl.StateValue in [.off, .on, .off] {
            let mode = CaptureMode(defaults: defaults)
            XCTAssertTrue(mode.validateMenuItem(item))
            XCTAssertEqual(item.state, expected)
            mode.toggleAutomaticCaptureMode()
        }
    }

    func testAutomaticSharingRestoresChromeAndCanBeOverridden() {
        var state = CaptureModeState()
        state.automatic = true
        state.updateSharing(true)
        XCTAssertTrue(state.isEnabled)
        state.updateSharing(false)
        XCTAssertFalse(state.isEnabled)
        state.updateSharing(true)
        state.toggle()
        XCTAssertFalse(state.isEnabled)
        state.updateSharing(true)
        XCTAssertFalse(state.isEnabled) // Don't fight an explicit exit.
        state.updateSharing(false)
        state.updateSharing(true)
        XCTAssertTrue(state.isEnabled) // A new sharing session can auto-enter.
    }

    @MainActor func testChromeStaysHiddenAcrossRefreshAndRestoresExactly() throws {
        _ = NSApplication.shared
        let browser = BrowserWindowController(profile: .defaultProfile)
        defer { browser.window?.close() }
        let window = try XCTUnwrap(browser.window)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let tab = try XCTUnwrap(browser.activeTab)
        let web = tab.webView
        let frame = web.frame
        let controls = browser.captureChromeViews
        XCTAssertEqual(controls.count, 6)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        zoom.isHidden = true // Existing visibility must survive the round trip.
        let previous = controls.map(\.isHidden)
        browser.setCaptureMode(true)
        XCTAssertTrue(controls.allSatisfy(\.isHidden))
        browser.syncModButtons()
        browser.profileDidChange()
        XCTAssertTrue(controls.allSatisfy(\.isHidden))
        XCTAssertTrue(browser.activeTab === tab)
        XCTAssertTrue(browser.activeTab.webView === web)
        XCTAssertEqual(web.frame, frame)
        browser.setCaptureMode(false)
        XCTAssertEqual(controls.map(\.isHidden), previous)
        XCTAssertFalse(browser.isCaptureMode)
        XCTAssertFalse(controls[0].isHidden)
    }

    @MainActor func testMenuTogglesAllWindowsIncludingNewOnes() throws {
        _ = NSApplication.shared
        let mode = CaptureMode.shared
        if mode.isEnabled { mode.toggleCaptureMode() }
        let first = BrowserWindowController(profile: .defaultProfile)
        var second: BrowserWindowController?
        defer {
            if mode.isEnabled { mode.toggleCaptureMode() }
            second?.window?.close(); first.window?.close()
        }
        let menus = NativeUIPresentation.menus(NativeMenuContext(target: NSObject(), siteHost: nil,
            targets: ["capture": mode], siteActions: []))
        let viewMenu = try XCTUnwrap(menus.main.items.first { $0.submenu?.title == "View" }?.submenu)
        let item = try XCTUnwrap(viewMenu.items.first { $0.action == #selector(CaptureMode.toggleCaptureMode(_:)) })
        XCTAssertTrue(item.target === mode)
        XCTAssertTrue(viewMenu.items.contains { $0.action == #selector(CaptureMode.toggleAutomaticCaptureMode(_:)) && $0.target === mode })
        XCTAssertEqual(item.keyEquivalent, "h")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertTrue(mode.validateMenuItem(item))
        XCTAssertEqual(item.state, .off)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertTrue(first.isCaptureMode)
        second = BrowserWindowController(profile: .defaultProfile)
        XCTAssertTrue(try XCTUnwrap(second).captureChromeViews.allSatisfy(\.isHidden))
        XCTAssertTrue(mode.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
        mode.toggleCaptureMode()
        XCTAssertFalse(first.isCaptureMode)
        XCTAssertFalse(try XCTUnwrap(second).isCaptureMode)
    }
}
