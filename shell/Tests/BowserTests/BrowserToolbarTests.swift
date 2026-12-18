import AppKit
import XCTest
@testable import Bowser

@MainActor final class BrowserToolbarTests: XCTestCase {
    func testModOwnsPinnedControlsAndAddressUntilReset() async throws {
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        let toolbar = try XCTUnwrap(window.toolbar)
        let bar = try XCTUnwrap(toolbar.delegate as? BrowserToolbar)
        window.makeKeyAndOrderFront(nil)
        defer {
            ChromeSurface.handle(["chrome": "set_theme", "theme": [:]])
            window.close()
        }
        let controls = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == BrowserToolbar.controlsID }?.view)
        let skin: [String: Any] = ["show_navigation": true, "controls_side": "right",
                                   "background": "#123456", "address_background": "#ffffff",
                                   "address_foreground": "#112233", "corner_radius": 2]
        ChromeSurface.handle(["chrome": "set_theme", "theme": skin])
        bar.setProfileVisible(true)
        bar.setPointerInside(false)
        bar.updateLocation(url: "https://example.org", title: "Example", icon: nil)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(bar.revealed)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(controls.alphaValue, 1)
        XCTAssertGreaterThan(controls.convert(controls.bounds, to: nil).midX, bar.location.convert(bar.location.bounds, to: nil).midX)
        XCTAssertEqual(bar.location.contentTintColor, bar.location.theme.color("address_foreground"))
        XCTAssertEqual(toolbar.items.last?.itemIdentifier, BrowserToolbar.profileID)
        ChromeSurface.handle(["chrome": "set_theme", "theme": [:]])
        bar.setPointerInside(false)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertTrue(toolbar.items.first?.view === controls)
        XCTAssertEqual(bar.location.theme, .native)
        if !NSApp.isFullKeyboardAccessEnabled && !NSWorkspace.shared.isVoiceOverEnabled {
            XCTAssertFalse(bar.revealed)
        }
    }

    func testNativeToolbarReservesPageSpaceAndKeepsControlsStable() async throws {
        let browser = BrowserWindowController(profile: .defaultProfile)
        let window = try XCTUnwrap(browser.window)
        defer { window.close() }
        let toolbar = try XCTUnwrap(window.toolbar)
        let presentation = try XCTUnwrap(toolbar.delegate as? BrowserToolbar)
        XCTAssertEqual(window.toolbarStyle, .unifiedCompact)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(window.titlebarAppearsTransparent, "AppKit must draw its translucent titlebar material")
        window.makeKeyAndOrderFront(nil)
        for width: CGFloat in [1200, 640, 900] {
            window.setContentSize(NSSize(width: width, height: 500))
            try await Task.sleep(for: .milliseconds(120))
            let root = try XCTUnwrap(window.contentView?.superview)
            root.layoutSubtreeIfNeeded()
            let page = try XCTUnwrap(browser.activeTab)
            let pageFrame = page.convert(page.bounds, to: nil)
            let addressFrame = presentation.location.convert(presentation.location.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(addressFrame.minY, pageFrame.maxY)
            XCTAssertGreaterThan(presentation.location.bounds.width, 100)
            XCTAssertTrue(toolbar.visibleItems?.contains { $0.itemIdentifier == BrowserToolbar.locationID } == true)
            XCTAssertTrue(toolbar.visibleItems?.contains { $0.itemIdentifier == BrowserToolbar.controlsID } == true)
            XCTAssertTrue(root.hitTest(root.convert(NSPoint(x: pageFrame.midX, y: pageFrame.maxY - 2), from: nil))?.isDescendant(of: page) == true,
                          "The website owns clicks at its top edge")
            let area = try XCTUnwrap(root.trackingAreas.first { $0.owner === presentation })
            let tracked = root.convert(area.rect, to: nil)
            XCTAssertGreaterThanOrEqual(tracked.minY, pageFrame.maxY)
            XCTAssertTrue(tracked.contains(NSPoint(x: addressFrame.midX, y: addressFrame.midY)))
            if width >= 900 { XCTAssertEqual(addressFrame.midX, pageFrame.midX, accuracy: 3) }
            let controls = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == BrowserToolbar.controlsID }?.view)
            presentation.setPointerInside(true)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(controls.alphaValue, 1)
            XCTAssertEqual(page.convert(page.bounds, to: nil), pageFrame)
            presentation.setPointerInside(false)
            presentation.setPointerInside(true)
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertTrue(presentation.revealed)
            presentation.setPointerInside(false)
            let lights = [.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0)?.frame }
            for point in [NSPoint(x: 5, y: window.frame.height - 1), NSPoint(x: 400, y: 100)] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 0, pressure: 0)))
            }
            try await Task.sleep(for: .milliseconds(650))
            if !NSApp.isFullKeyboardAccessEnabled && !NSWorkspace.shared.isVoiceOverEnabled {
                XCTAssertFalse(presentation.revealed)
                XCTAssertEqual(controls.alphaValue, 0)
            }
            XCTAssertEqual(page.convert(page.bounds, to: nil), pageFrame)
            XCTAssertEqual(presentation.location.convert(presentation.location.bounds, to: nil), addressFrame)
            XCTAssertEqual([.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0)?.frame }, lights)
        }
        if ProcessInfo.processInfo.environment["BOWSER_TOOLBAR_PREVIEWS"] == "1" {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let dark = name == "dark"
                let background = dark ? "#303030" : "#fafafa"
                let web = try XCTUnwrap(browser.activeTab?.webView)
                web.loadHTMLString("""
                    <meta name="theme-color" content="\(background)">
                    <style>body{margin:0;font:14px system-ui;background:\(dark ? "#222" : "white");color:\(dark ? "white" : "black")}header{background:\(background);padding:18px 22px;display:flex;gap:42px}b{margin-right:auto}</style>
                    <header><strong>Studio</strong><b>Projects</b><span>Search</span><span>Account</span></header>
                    """, baseURL: URL(string: "https://studio.example/projects"))
                for _ in 0..<40 where web.isLoading { try await Task.sleep(for: .milliseconds(50)) }
                try await Task.sleep(for: .milliseconds(200))
                window.appearance = NSAppearance(named: appearance)
                presentation.updateLocation(url: "https://studio.example/projects", title: "Projects", icon: nil)
                for show in [false, true] {
                    presentation.setPointerInside(show)
                    try await Task.sleep(for: .milliseconds(650))
                    try await writeWindowPreview(window, to: URL(fileURLWithPath: "/tmp/bowser-toolbar-\(name)-\(show).png"))
                }
            }
        }
    }

    func testProfileRemainsVisibleWhenControlsFadeAndWindowNarrows() async throws {
        let previous = Profile.all
        defer { Profile.all = previous }
        let work = Profile(id: "default", name: "Work", tint: "#3388FF", icon: nil, uuid: nil)
        let personal = Profile(id: "personal", name: "Personal", tint: "#C64D88", icon: "🌿", uuid: UUID().uuidString)
        Profile.all = [work, personal]
        for profile in Profile.all {
            let browser = BrowserWindowController(profile: profile)
            let window = try XCTUnwrap(browser.window)
            defer { window.close() }
            let toolbar = try XCTUnwrap(window.toolbar)
            let presentation = try XCTUnwrap(toolbar.delegate as? BrowserToolbar)
            window.makeKeyAndOrderFront(nil)
            presentation.updateLocation(url: "https://studio.example/projects", title: "Projects", icon: nil)
            for width: CGFloat in [900, 520] {
                window.setContentSize(NSSize(width: width, height: 320))
                presentation.setPointerInside(true)
                try await Task.sleep(for: .milliseconds(200))
                let item = try XCTUnwrap(toolbar.visibleItems?.first { $0.itemIdentifier == BrowserToolbar.profileID })
                XCTAssertTrue(item.isEnabled)
                let identity = try XCTUnwrap(item.view)
                let icon = try XCTUnwrap(identity.subviews.compactMap { $0 as? NSImageView }.first)
                XCTAssertNotNil(icon.image)
                XCTAssertEqual(icon.accessibilityLabel(), "\(profile.name) profile")
                let frame = icon.convert(icon.bounds, to: nil)
                presentation.setPointerInside(false)
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(identity.alphaValue, 1)
                XCTAssertFalse(icon.isHiddenOrHasHiddenAncestor)
                XCTAssertEqual(frame, icon.convert(icon.bounds, to: nil))
                XCTAssertGreaterThanOrEqual(frame.minY, window.contentLayoutRect.maxY)
                if ProcessInfo.processInfo.environment["BOWSER_TOOLBAR_PREVIEWS"] == "1" {
                    try await writeWindowPreview(window, to: URL(fileURLWithPath: "/tmp/bowser-\(profile.name)-\(Int(width)).png"))
                }
            }
        }
    }

    func testLocationUpdatesAndProfileItemReturnsWithoutRebuildingControls() throws {
        let controls = NSView()
        var clicks = 0
        let presentation = BrowserToolbar(controls: controls, profile: NSView(), loading: ToolbarLoadingLine()) { clicks += 1 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbarStyle = .unifiedCompact
        window.toolbar = presentation.toolbar
        let initialControls = try XCTUnwrap(presentation.toolbar.items.first { $0.itemIdentifier == BrowserToolbar.controlsID }?.view)
        presentation.updateLocation(url: "https://example.com/a?b=2", title: "An example", icon: nil)
        XCTAssertEqual(presentation.location.title, "example.com")
        XCTAssertEqual(presentation.location.accessibilityValue() as? String, "https://example.com/a?b=2")
        let globe = try XCTUnwrap(presentation.location.image)
        presentation.updateLocation(url: "https://example.com/next", title: "Next", icon: nil)
        XCTAssertTrue(presentation.location.image === globe)
        XCTAssertEqual(presentation.location.toolTip, "Next\nhttps://example.com/next")
        XCTAssertEqual(presentation.location.accessibilityValue() as? String, "https://example.com/next")
        presentation.location.performClick(nil)
        XCTAssertEqual(clicks, 1)
        for (address, expected) in [
            ("https://example.com:8443/path", "example.com:8443"),
            ("http://localhost:4000/path", "http://localhost:4000"),
            ("file:///tmp/Field%20Notes.pdf", "Field Notes.pdf"),
            (EngineView.historyURL, "History"),
            ("data:text/plain,hello", "Data URL"),
            ("about:blank", "Search or enter an address")
        ] {
            presentation.updateLocation(url: address, title: "Page", icon: nil)
            XCTAssertEqual(presentation.location.title, expected)
            XCTAssertEqual(presentation.location.accessibilityValue() as? String, address == "about:blank" ? "" : address)
        }
        for visible in [true, false, true, true, false] {
            presentation.setProfileVisible(visible)
            XCTAssertEqual(presentation.toolbar.items.filter { $0.itemIdentifier == BrowserToolbar.profileID }.count, visible ? 1 : 0)
            XCTAssertTrue(presentation.toolbar.items.first { $0.itemIdentifier == BrowserToolbar.controlsID }?.view === initialControls)
        }
    }
}
