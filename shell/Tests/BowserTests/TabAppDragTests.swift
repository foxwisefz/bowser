import AppKit
import XCTest
import IconRendering
@testable import Bowser

final class TabAppDragTests: XCTestCase {
    /// Keep native dragging out of the test runner while exercising the same
    /// mouse events and pasteboard writer that AppKit receives in the browser.
    @MainActor private final class DragHarness: TabAppDragView {
        var overDock = false
        var items: [NSDraggingItem] = []
        var initiatingEvent: NSEvent?
        let session = NSDraggingSession()
        override func systemDockContains(_ point: NSPoint) -> Bool { overDock }
        override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent,
                                           source: any NSDraggingSource) -> NSDraggingSession {
            self.items = items
            initiatingEvent = event
            return session
        }
    }

    @MainActor func testOrdinaryDragOntoSystemDockExportsAppAndNeverClosesOnCompletion() async throws {
        SurfaceHostServices.configure()
        let services = SurfaceServices.shared
        let oldSnapshot = services.tabSnapshot, oldExport = services.exportTab
        defer { services.tabSnapshot = oldSnapshot; services.exportTab = oldExport }
        let host = BrowserWindowController(profile: .defaultProfile)
        let tab = host.openTab(activate: false)
        let panel = NSPanel(contentRect: NSRect(x: 100, y: 100, width: 48, height: 200),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let view = DragHarness(frame: NSRect(x: 0, y: 0, width: 48, height: 200))
        view.webviewID = tab.webviewId
        panel.contentView = view
        defer { panel.close(); host.window?.close() }
        services.tabSnapshot = { _ in SurfaceTabSnapshot(icon: nil, canExport: true) }
        var exports = 0
        var failExport = false
        let app = URL(fileURLWithPath: "/tmp/Dock drag fixture.app")
        services.exportTab = { id in
            XCTAssertEqual(id, tab.webviewId)
            exports += 1
            if failExport { throw CocoaError(.fileWriteUnknown) }
            return app
        }
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 80),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for outcome in ["accepted", "rejected", "escape", "exportFailed", "autoHidden"] {
            view.overDock = false
            view.items = []
            exports = 0
            failExport = outcome == "exportFailed"
            view.mouseDown(with: try event(.leftMouseDown, x: 24))
            view.mouseDragged(with: try event(.leftMouseDragged, x: 180))
            XCTAssertTrue(view.items.isEmpty, "Dragging across another app must remain a local close gesture")
            view.overDock = true
            if outcome == "autoHidden" {
                // Dock appears without another mouseDragged event.
                try await Task.sleep(for: .milliseconds(250))
            } else { view.mouseDragged(with: try event(.leftMouseDragged, x: 300)) }
            let dragX: CGFloat = outcome == "autoHidden" ? 180 : 300
            XCTAssertEqual(view.items.count, 1, "No modifier is required to drag into the macOS Dock")
            XCTAssertEqual(view.initiatingEvent?.locationInWindow.x, dragX)
            XCTAssertEqual(view.items.first?.draggingFrame.midX, dragX)
            XCTAssertNil(TabDragPreview.shared.target)
            XCTAssertTrue(services.hasInteractions, "The source renderer stays alive through native dragging")
            XCTAssertEqual(exports, 0, "Preparing the drag does not build or sign an app")
            let item = try XCTUnwrap(view.items.first?.item as? NSPasteboardItem)
            XCTAssertEqual(item.string(forType: TabAppDragView.tabType), String(tab.webviewId))
            XCTAssertTrue(item.types.contains(.fileURL))
            if outcome == "accepted" || failExport {
                // Use a real pasteboard to request the delayed representation.
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                board.writeObjects([item])
                XCTAssertEqual(board.string(forType: .fileURL), failExport ? nil : app.absoluteString)
                XCTAssertEqual(exports, 1)
            }
            if outcome == "escape" { view.cancelOperation(nil) }
            view.draggingSession(view.session, endedAt: NSPoint(x: 400, y: 180),
                operation: outcome == "accepted" ? .copy : [])
            view.mouseUp(with: try event(.leftMouseUp, x: 300))
            XCTAssertTrue(host.tabs.contains { $0 === tab }, "\(outcome) must keep the original tab")
            XCTAssertNil(TabDragPreview.shared.source)
            XCTAssertFalse(services.hasInteractions)
        }
    }

    @MainActor func testDockAppearingAtReleaseOrUnsupportedTabDoesNotClose() throws {
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        let tab = host.openTab(activate: false)
        let panel = NSPanel(contentRect: NSRect(x: 100, y: 100, width: 48, height: 200),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let view = DragHarness(frame: NSRect(x: 0, y: 0, width: 48, height: 200))
        view.webviewID = tab.webviewId
        panel.contentView = view
        defer { panel.close(); host.window?.close() }
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 80),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for dockAppearsAtRelease in [true, false] {
            view.overDock = false
            view.mouseDown(with: try event(.leftMouseDown, x: 24))
            view.mouseDragged(with: try event(.leftMouseDragged, x: 180))
            view.overDock = true
            if !dockAppearsAtRelease { view.mouseDragged(with: try event(.leftMouseDragged, x: 300)) }
            view.mouseUp(with: try event(.leftMouseUp, x: 300))
            XCTAssertTrue(view.items.isEmpty, "A blank tab has no saved-app representation")
            XCTAssertTrue(host.tabs.contains { $0 === tab })
            XCTAssertFalse(SurfaceServices.shared.hasInteractions)
        }
    }

    @MainActor func testOrdinaryDragReordersBothWaysAndEscapeCancels() throws {
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        let first = try XCTUnwrap(host.activeTab)
        let second = host.openTab(activate: false)
        let panel = NSPanel(contentRect: NSRect(x: 100, y: 100, width: 48, height: 200),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 48, height: 200))
        panel.contentView = root
        let source = TabAppDragView(frame: NSRect(x: 0, y: 140, width: 48, height: 40))
        let target = TabAppDragView(frame: NSRect(x: 0, y: 60, width: 48, height: 40))
        source.webviewID = first.webviewId; target.webviewID = second.webviewId
        root.addSubview(source); root.addSubview(target)
        defer { panel.close(); host.window?.close() }
        func drag(to y: CGFloat, x: CGFloat = 24, cancel: Bool = false) throws {
            func event(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: type == .leftMouseDown ? 24 : x, y: y),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            source.mouseDown(with: try event(.leftMouseDown, source.frame.midY))
            source.mouseDragged(with: try event(.leftMouseDragged, y))
            XCTAssertEqual(TabDragPreview.shared.target, second.webviewId)
            if cancel { source.cancelOperation(nil) }
            source.mouseUp(with: try event(.leftMouseUp, y))
            XCTAssertNil(TabDragPreview.shared.source)
        }
        try drag(to: 65)
        XCTAssertEqual(host.tabs.map(\.webviewId), [second.webviewId, first.webviewId])
        source.frame.origin.y = 60
        target.frame.origin.y = 140
        try drag(to: 155, cancel: true)
        XCTAssertEqual(host.tabs.map(\.webviewId), [second.webviewId, first.webviewId])
        try drag(to: 155, x: 80)
        XCTAssertEqual(host.tabs.map(\.webviewId), [first.webviewId, second.webviewId],
            "A small sideways drift must still reorder, without a dead zone before the close threshold")
    }

    @MainActor func testContextMenuClosesOnlyTargetAndRejectsRetiredRenderer() throws {
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        defer { host.window?.close() }
        let target = host.openTab(activate: false)
        let view = TabAppDragView()
        view.webviewID = target.webviewId
        let menu = try XCTUnwrap(view.closeMenu())
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertTrue(item.target === view)
        view.isAuthorized = { false }
        view.closeFromMenu()
        XCTAssertTrue(host.tabs.contains { $0 === target })
        view.isAuthorized = { true }
        view.closeFromMenu()
        XCTAssertFalse(host.tabs.contains { $0 === target })
    }
    @MainActor func testNormalDragClosesWithoutPublishingPasteboardAndEscapeCancels() throws {
        SurfaceHostServices.configure()
        let host = BrowserWindowController(profile: .defaultProfile)
        let target = host.openTab(activate: false)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 100, width: 48, height: 300),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let view = TabAppDragView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        panel.contentView = view
        defer { panel.close(); host.window?.close() }
        view.webviewID = target.webviewId
        let pasteboard = NSPasteboard(name: .drag)
        let changeCount = pasteboard.changeCount
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 16),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.toggleKeepFromMenu()
        view.mouseDown(with: try event(.leftMouseDown, x: 16))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 180))
        view.mouseUp(with: try event(.leftMouseUp, x: 180))
        XCTAssertTrue(host.tabs.contains { $0 === target })
        view.toggleKeepFromMenu()
        view.mouseDown(with: try event(.leftMouseDown, x: 16))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 180))
        XCTAssertEqual(pasteboard.changeCount, changeCount)
        view.cancelOperation(nil)
        view.mouseUp(with: try event(.leftMouseUp, x: 180))
        XCTAssertTrue(host.tabs.contains { $0 === target })
        view.mouseDown(with: try event(.leftMouseDown, x: 16))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 180))
        view.mouseUp(with: try event(.leftMouseUp, x: 180))
        XCTAssertFalse(host.tabs.contains { $0 === target })
        XCTAssertEqual(pasteboard.changeCount, changeCount)
    }

    @MainActor func testMouseGestureDefersReplacementUntilReleaseAndRejectsRetiredInput() throws {
        let view = TabAppDragView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        let slot = NativeModuleSlot(fallback: NSView(), kind: .surfaces)
        slot.setSnapshot(Data("{}".utf8))
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var selections = 0
        view.select = { selections += 1 }
        view.mouseDown(with: event)
        XCTAssertTrue(SurfaceServices.shared.hasInteractions)
        XCTAssertFalse(slot.canReplace)
        view.mouseUp(with: event)
        XCTAssertFalse(SurfaceServices.shared.hasInteractions)
        XCTAssertEqual(selections, 1)
        view.isAuthorized = { false }
        view.mouseDown(with: event); view.mouseUp(with: event)
        XCTAssertFalse(SurfaceServices.shared.hasInteractions)
        XCTAssertEqual(selections, 1)
    }

    @MainActor func testInsertionPreviewReservesOneFullSlotAndClearsOnlyItsTarget() {
        let preview = TabDragPreview()
        preview.source = 1
        preview.target = 3
        preview.after = false
        XCTAssertEqual(preview.gap(for: 3, after: false, size: 40), 40)
        XCTAssertEqual(preview.gap(for: 3, after: true, size: 40), 0)
        preview.clear(target: 2)
        XCTAssertEqual(preview.target, 3)
        preview.finish()
        XCTAssertNil(preview.source)
        XCTAssertEqual(preview.gap(for: 3, after: false, size: 40), 0)
    }

    @MainActor func testDragOutRequiresUnacceptedMouseReleaseFarFromDock() {
        let dock = NSRect(x: 0, y: 20, width: 48, height: 900)
        let outside = NSPoint(x: 220, y: 450)
        func removes(_ operation: NSDragOperation = [], cancelled: Bool = false, buttons: Int = 0,
                     failed: Bool = false, point: NSPoint? = nil, closing: Bool = true) -> Bool {
            TabAppDragView.shouldRemove(closing: closing, operation: operation, cancelled: cancelled, mouseButtons: buttons,
                exportFailed: failed, point: point ?? outside, dock: dock)
        }
        XCTAssertTrue(removes())
        XCTAssertFalse(removes(closing: false))
        for accepted: NSDragOperation in [.move, .copy, .link, .generic] { XCTAssertFalse(removes(accepted)) }
        XCTAssertFalse(removes(cancelled: true))
        XCTAssertFalse(removes(buttons: 1))
        XCTAssertFalse(removes(failed: true))
        XCTAssertFalse(removes(point: NSPoint(x: 75, y: 450)))
        XCTAssertFalse(removes(point: NSPoint(x: 24, y: 450)))
        XCTAssertFalse(TabAppDragView.shouldRemove(closing: true, operation: [], cancelled: false, mouseButtons: 0,
            exportFailed: false, point: outside, dock: nil))
    }

    @MainActor func testDustRespectsReducedMotion() {
        for reduced in [false, true] {
            let layer = CALayer()
            TabDustEffect.populate(layer, size: NSSize(width: 180, height: 160), reducedMotion: reduced, duration: 0.5)
            XCTAssertEqual(layer.sublayers?.count, 24)
            let animation = layer.sublayers?.first?.animation(forKey: "dust") as? CAAnimationGroup
            let keys = animation?.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath }
            XCTAssertEqual(keys?.contains("position"), !reduced)
            XCTAssertEqual(keys?.contains("opacity"), true)
        }
    }

    @MainActor func testSavedAppIsGeneratedOnlyWhenFileRepresentationIsRequested() {
        var creations = 0
        let url = URL(fileURLWithPath: "/tmp/test-saved-app.app")
        let provider = TabAppPasteboardProvider { creations += 1; return url }
        let item = NSPasteboardItem()
        item.setString("42", forType: TabAppDragView.tabType)
        item.setDataProvider(provider, forTypes: [.fileURL])
        XCTAssertEqual(item.string(forType: TabAppDragView.tabType), "42")
        XCTAssertEqual(creations, 0)
        provider.pasteboard(nil, item: item, provideDataForType: .fileURL)
        XCTAssertEqual(item.string(forType: .fileURL), url.absoluteString)
        provider.pasteboard(nil, item: item, provideDataForType: .fileURL)
        XCTAssertEqual(creations, 1)
    }

    @MainActor
    func testCreatesReusableApplicationWithSafeLauncherAndIcon() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = URL(string: "https://example.com/dashboard?q=hello&value=$(touch%20bad)")!
        let browser = root.appendingPathComponent("Bowser's App.app")
        let source = browser.appendingPathComponent("Contents/MacOS/Bowser")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test executable".utf8).write(to: source)
        let kit = browser.appendingPathComponent("Contents/Frameworks/libBowserSurfaceKit.dylib")
        try FileManager.default.createDirectory(at: kit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("state library".utf8).write(to: kit)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let icon = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)!
        let start = ProcessInfo.processInfo.systemUptime
        let registry = SavedAppRegistry(directory: root, bowser: browser, icons: root.appendingPathComponent("icons"), sign: { _ in })
        let bundle = try registry.create(url: page, profile: "work", iconData: IconRenderer.icns(icon.tiffRepresentation!))
        print("Tab app preparation: \((ProcessInfo.processInfo.systemUptime - start) * 1000)ms")
        XCTAssertEqual(bundle.pathExtension, "app")
        XCTAssertEqual(try Data(contentsOf: bundle.appendingPathComponent("Contents/Frameworks/libBowserSurfaceKit.dylib")), try Data(contentsOf: kit))
        let app = try XCTUnwrap(Bundle(url: bundle))
        XCTAssertEqual(app.infoDictionary?["CFBundlePackageType"] as? String, "APPL")
        XCTAssertEqual(app.infoDictionary?["BowserSavedURL"] as? String, page.absoluteString)
        XCTAssertEqual(app.infoDictionary?["BowserProfile"] as? String, "work")
        let executable = try XCTUnwrap(app.executableURL)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))
        XCTAssertEqual(try Data(contentsOf: executable), try Data(contentsOf: source))
        XCTAssertEqual(SiteAppConfiguration.parse(app.infoDictionary ?? [:])?.url, page)
        XCTAssertNotNil(NSImage(contentsOf: bundle.appendingPathComponent("Contents/Resources/SiteIcon.icns")))
        let again = try registry.create(url: page, profile: "work", iconData: nil)
        XCTAssertEqual(bundle, again)
        // An already-pinned v1 launcher is upgraded at exactly the same path.
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        var oldInfo = app.infoDictionary!
        oldInfo.removeValue(forKey: "BowserAppVersion")
        try PropertyListSerialization.data(fromPropertyList: oldInfo, format: .xml, options: 0).write(to: plist)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        registry.request(.bundle(bundle))
        await registry.flush()
        XCTAssertEqual(try Data(contentsOf: executable), try Data(contentsOf: source))
        let updated = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! [String: Any]
        XCTAssertEqual(updated["BowserAppVersion"] as? Int, 2)
        XCTAssertNotNil(updated["NSCameraUsageDescription"] as? String)
        XCTAssertNotNil(updated["NSMicrophoneUsageDescription"] as? String)
        let other = try registry.create(url: page, profile: "personal", iconData: nil)
        XCTAssertNotEqual(bundle, other)
    }

    @MainActor
    func testRejectsNonWebLaunchTargets() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let registry = SavedAppRegistry(directory: root, bowser: root, icons: root)
        XCTAssertThrowsError(try registry.export(url: URL(string: "file:///tmp/test")!, profile: "default"))
    }
}
