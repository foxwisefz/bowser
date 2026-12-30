import BowserSurfaceKit
import AppKit
import SwiftUI
import WebKit

/// One window owns live tabs. Mods can mount selected tabs together in a
/// nested layout tree; detached tabs retain their DOM and navigation state.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate {
    /// Every live window, in creation order. Strong: this is what owns them.
    let resourceID = UUID().uuidString
    private(set) static var all: [BrowserWindowController] = []

    /// The window holding a given webview, if any.
    static func host(of webviewId: UInt64) -> BrowserWindowController? {
        all.first { controller in controller.tabs.contains { $0.webviewId == webviewId } }
    }

    /// Every webview this window owns, in open order — mounted or not.
    private(set) var tabs: [EngineView] = []
    /// The focused tab; other panes may also be mounted. Closing the last tab closes the window.
    var learningHost: NSHostingView<LearningPanel>?
    var askHost: NSHostingView<AskPanel>?
    private(set) var activeTab: EngineView! {
        didSet {
            if oldValue !== activeTab {
                pendingLoadingIndicator?.cancel()
                pendingLoadingIndicator = nil
                oldValue?.cancelWebsiteDialog?()
                restoreAsk()
                if learningHost != nil { refreshLearning() }
            }
        }
    }
    private(set) var focusedTabIDs: [UInt64] = []
    private var lastFocusedTab: EngineView? {
        guard let previous = focusedTabIDs.first(where: { $0 != activeTab?.webviewId }) else { return nil }
        return tabs.first { $0.webviewId == previous }
    }
    var pendingTabLesson: UInt64?
    var pendingTabLessonPoint = NSPoint.zero
    private(set) var pageFindBar: PageFindBar?

    func showFindInPage() {
        if askHost != nil { dismissAsk() }
        guard let activeTab, let root = window?.contentView else { return }
        if activeTab.isHistoryPage {
            if pageFindBar?.isHidden == false { pageFindBar?.dismiss() }
            activeTab.focusHistorySearch()
            return
        }
        let page = activeTab.webView
        if pageFindBar == nil {
            let bar = PageFindBar(frame: .zero)
            bar.isHidden = true
            bar.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(bar, positioned: .above, relativeTo: nil)
            let width = bar.widthAnchor.constraint(equalToConstant: 420)
            width.priority = .defaultHigh
            NSLayoutConstraint.activate([width,
                bar.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
                bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
                bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 64),
                bar.heightAnchor.constraint(equalToConstant: 48)])
            bar.onClose = { [weak self] in self?.pageFindBar?.dismiss() }
            pageFindBar = bar
        }
        pageFindBar?.present(for: page)
    }

    func findNext(backwards: Bool = false) {
        if activeTab?.isHistoryPage == true || pageFindBar?.isHidden != false { showFindInPage() }
        else { pageFindBar?.search(backwards: backwards) }
    }

    /// The page area hosts one tab or a mod-defined website layout.
    let container = ToolbarContainerView()
    private(set) var websiteLayout: WebsiteLayout?
    private var paneFocusMonitor: Any?
    private var clusterHosting: NSHostingView<AnyView>?
    private var nativeToolbar: NativeModuleSlot?
    private var browserToolbar: BrowserToolbar?
    lazy var headerFit = HeaderFit(browser: self)
    var permitsHeaderFit: Bool {
        browserToolbar != nil && lastToolbarInputs?.capturing != true &&
        activeTab?.downloadableResource == nil
    }
    private struct ToolbarInputs: Equatable {
        let navigation: ToolbarNavigationState
        let modWidth: CGFloat
        let siteMods: [ChromeSurface.SiteMod]
        let buttons: [ChromeSurface.ModButton]
        let theme: ShellTheme
        let profileTint: String?
        let hasResource: Bool
        let capturing: Bool
    }
    private var lastToolbarInputs: ToolbarInputs?
    private var locationIcon: (path: String, modified: Date, image: NSImage)?
    private var controlsWidth: CGFloat = 202
    let loadingLine = ToolbarLoadingLine()
    private let profileIdentity = NSStackView()
    private(set) var isCaptureMode = false
    private var captureHiddenViews: [ObjectIdentifier: (view: NSView, hidden: Bool)] = [:]
    /// The profile every tab of this window belongs to. Set once, right
    /// after the window exists and before its first tab is born.
    private(set) var profile: Profile = .defaultProfile
    private let profileBadge = NSTextField(labelWithString: "")
    private let profilePortrait = NSImageView()

    /// Windows of different profiles remember their frames separately (the
    /// default keeps the pre-profiles key).
    static func frameKey(for profile: Profile) -> String {
        profile.id == "default" ? "BowserWindowFrame" : "BowserWindowFrame." + profile.id
    }

    convenience init(profile requested: Profile? = nil) {
        let profile = requested ?? Profile.main
        let isSiteApp = SiteAppConfiguration.current != nil
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        if let saved = UserDefaults.standard.string(forKey: Self.frameKey(for: profile)) {
            window.setFrame(NSRectFromString(saved), display: false)
        } else {
            window.center()
        }
        window.title = "Bowser"
        // The whole point: AppKit must never group our windows into tabs.
        // Without this, ⌘T/window-merge hands us a tab bar we then have to
        // fight — the whack-a-mole this bead exists to end.
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unifiedCompact
        // Native titlebar material spans the whole window. Content starts below
        // it, so website headers never compete with browser controls for clicks.
        window.titlebarAppearsTransparent = isSiteApp
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = isSiteApp ? .visible : .hidden
        self.init(window: window)
        self.profile = profile

        window.delegate = self
        container.autoresizingMask = [.width, .height]
        window.contentView = container

        if !isSiteApp {
            let fallback = NSHostingView(rootView: AnyView(clusterView()))
            let hosting = NativeModuleSlot(fallback: fallback)
            hosting.identifier = ToolbarWindowDragView.regionIdentifier
            hosting.interactionInProgress = { TabDragPreview.shared.source != nil }
            hosting.onAction = { [weak self] event in self?.nativeToolbarAction(event) }
            nativeToolbar = hosting
            clusterHosting = fallback
            profileBadge.font = .systemFont(ofSize: 12, weight: .medium)
            profileBadge.lineBreakMode = .byTruncatingTail
            profileBadge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            profilePortrait.imageScaling = .scaleProportionallyUpOrDown
            profileIdentity.orientation = .horizontal
            profileIdentity.alignment = .centerY
            profileIdentity.spacing = 6
            profileIdentity.addArrangedSubview(profilePortrait)
            profileIdentity.addArrangedSubview(profileBadge)
            NSLayoutConstraint.activate([
                profilePortrait.widthAnchor.constraint(equalToConstant: 22),
                profilePortrait.heightAnchor.constraint(equalToConstant: 22)])
            let toolbar = BrowserToolbar(controls: hosting, profile: profileIdentity, loading: loadingLine) { [weak self] in
                guard let self else { return }
                self.openLocationAction(nil)
            }
            browserToolbar = toolbar
            window.toolbar = toolbar.toolbar
            toolbar.trackTitlebar(in: window)
        }
        refreshProfileBadge()

        let isFirstWindow = Self.all.isEmpty
        Self.all.append(self)
        ChromeSurface.register(self)
        CaptureMode.shared.register(self)

        // A window is never tabless: it arrives with its first webview.
        openTab(opener: (NSApp.delegate as? AppDelegate)?.currentWebviewId)

        // Freeze-frame resurrection (bowser-browser-9qr): the first window
        // of a fresh instance wears the previous life's last frame until
        // the restored active tab paints — respawn looks like a blink.
        if isFirstWindow { installResurrectOverlay() }

    }

    // MARK: - Freeze-frame resurrection

    private var resurrectOverlay: ResurrectOverlayView?

    private func installResurrectOverlay() {
        guard let image = ResurrectFrame.loadImage() else { return }
        let overlay = ResurrectOverlayView(frame: container.bounds)
        overlay.image = image
        overlay.imageScaling = .scaleProportionallyUpOrDown
        overlay.imageAlignment = .alignCenter
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        overlay.autoresizingMask = [.width, .height]
        overlay.onDismiss = { [weak self] in self?.dismissResurrectOverlay() }
        container.addSubview(overlay, positioned: .above, relativeTo: nil)
        resurrectOverlay = overlay
        // The frame must never outstay its welcome: if the restore is slow
        // or the paint signal is missed, drop it anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.dismissResurrectOverlay()
        }
    }

    /// Which webview's paint releases the freeze-frame: set by the brain's
    /// restore_done. Dismissing on any earlier paint shows the mid-restore
    /// double-switch (first tab loads urls[0] before activation).
    private var pendingRestorePaint: UInt64?

    /// This launch is a resurrection: a restore is incoming and nothing
    /// should pop over the freeze-frame (bowser-browser-xl8).
    var isResurrecting: Bool { resurrectOverlay != nil }

    func restoreDidComplete(id: UInt64) {
        guard resurrectOverlay != nil else { return }
        guard let view = tabs.first(where: { $0.webviewId == id }) else {
            dismissResurrectOverlay()
            return
        }
        if view.webView.isLoading {
            pendingRestorePaint = id
        } else {
            dismissResurrectOverlay()
        }
    }

    private func dismissResurrectOverlay() {
        guard let overlay = resurrectOverlay else { return }
        resurrectOverlay = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            overlay.animator().alphaValue = 0
        }, completionHandler: {
            overlay.removeFromSuperview()
        })
    }

    /// A webview finished painting; if it's the restore's designated active
    /// tab, the past can yield to the present.
    func engineDidPaint(_ view: EngineView) {
        if view.webviewId == pendingRestorePaint {
            pendingRestorePaint = nil
            dismissResurrectOverlay()
        }
    }

    static var orderedTabIDs: [UInt64] { all.flatMap { $0.tabs.map(\.webviewId) } }

    // MARK: - Tabs

    /// Create a webview owned by this window. It starts DETACHED — the state
    /// exists, nothing is on screen — and is mounted only if `activate`.
    @discardableResult
    func openTab(
        configuration: WKWebViewConfiguration? = nil,
        opener: UInt64? = nil,
        activate shouldActivate: Bool = true,
        append: Bool = false,
        warmOpener: Bool = false
    ) -> EngineView {
        // Born at the mount size so a background tab lays out for the real
        // viewport instead of loading into a 0×0 window.
        let view = EngineView(frame: container.pageArea.bounds, configuration: configuration, profile: profile,
                              reuseProcessPool: opener == nil)
        if warmOpener && shouldActivate { view.pendingPreviewOpenerID = opener }
        view.autoresizingMask = [.width, .height]
        wire(view)
        let anchor = activeTab.flatMap { active in tabs.firstIndex { $0 === active } }
        let coordinate = activeTab != nil && BrainBridge.shared.resources.shouldCoordinate
        tabs.insert(view, at: coordinate || append ? tabs.count : anchor.map { $0 + 1 } ?? tabs.count)

        // Emit BEFORE it can be mounted: consumers must see tab_opened
        // before the first tab_activated for this webview.
        var opened: [String: Any] = [
            "op": "event", "event": "tab_opened", "webview": view.webviewId,
            "last_active_at": Int(view.lastVisibleAt.timeIntervalSince1970),
        ]
        if let opener { opened["opener"] = opener } else { opened["opener"] = NSNull() }
        opened["profile"] = profile.id
        opened["order"] = Self.orderedTabIDs
        BrainBridge.shared.send(opened)

        if coordinate {
            _ = BrainBridge.shared.resources.request(["action":"opened", "tab":view.webviewId,
                "anchor":activeTab?.webviewId ?? 0, "activate":shouldActivate, "append":append])
        } else if shouldActivate { activate(view) }
        return view
    }

    private let recordsActivationTimings = ProcessInfo.processInfo.environment["BOWSER_PERF"] == "1"
    @objc private(set) var lastActivationTimings: NSDictionary?
    private(set) var pendingTabPreviewCapture: DispatchWorkItem?

    /// Focus a visible pane, or mount a tab and leave the current arrangement.
    func activate(_ view: EngineView, focusPage: Bool = true) {
        lastActivationTimings = nil
        var phases: [String: Double] = [:]
        var phaseStart = recordsActivationTimings ? ProcessInfo.processInfo.systemUptime : 0
        func mark(_ name: String) {
            guard recordsActivationTimings else { return }
            let now = ProcessInfo.processInfo.systemUptime
            phases[name] = (now - phaseStart) * 1000
            phaseStart = now
        }
        defer { if recordsActivationTimings { lastActivationTimings = phases as NSDictionary } }
        guard tabs.contains(where: { $0 === view }) else { return }
        mark("lookup_ms")
        if BrainBridge.shared.resources.shouldCoordinate, activeTab != nil {
            _ = BrainBridge.shared.resources.request(["action":"activate", "tab":view.webviewId, "focus_page":focusPage]); return
        }
        // A scripted viewer may ask its opener to render on the next animation
        // frame. Detached WebKit views stop delivering frames. Consume this
        // once, at actual activation (which can arrive asynchronously).
        let previewOpener = view.pendingPreviewOpenerID
        view.pendingPreviewOpenerID = nil
        let warmPrevious = previewOpener != nil && previewOpener == activeTab?.webviewId
        view.markSelected()
        if activeTab !== view { headerFit.stop(); pageFindBar?.dismiss() }
        if let previous = activeTab, previous !== view {
            if pendingTabLesson == view.webviewId, let window {
                let lesson = TabShortcutLesson.lesson(order: tabs.map(\.webviewId), from: previous.webviewId,
                    to: view.webviewId, last: lastFocusedTab?.webviewId)
                if let lesson { TabShortcutLesson.show(lesson, in: window, from: pendingTabLessonPoint) }
            }
            pendingTabLesson = nil
        }
        if focusedTabIDs.first != view.webviewId {
            focusedTabIDs.removeAll { $0 == view.webviewId }
            focusedTabIDs.insert(view.webviewId, at: 0)
        }
        if let layout = websiteLayout, !layout.ids.contains(view.webviewId) {
            detachWebsiteLayout()
            activeTab = nil
        }
        if activeTab !== view {
            if websiteLayout == nil {
                activeTab?.removeFromSuperview()
                mark("detach_ms")
                view.frame = container.pageArea.bounds
                container.pageArea.addSubview(view)
                mark("mount_ms")
            }
            activeTab = view
            if warmPrevious, let previewOpener { warmTab(id: previewOpener, ms: 5000) }
            container.webview = view.webviewId
            adoptChrome(from: view)
            mark("chrome_ms")
            syncModButtons()
            mark("toolbar_ms")
            // Show the dock's reaction: collapsed edge surfaces slide out
            // for a beat so the active-icon bounce is visible.
            SurfaceManager.shared.pulseEdges()
            mark("surface_ms")
            // Refresh the resurrect frame soon after the switch paints, so
            // a death right after a tab change resurrects the right tab.
            pendingTabPreviewCapture?.cancel()
            let capture = DispatchWorkItem { [weak self, weak view] in
                guard let self else { return }
                self.pendingTabPreviewCapture = nil
                guard let view, view === self.activeTab,
                      self.resurrectOverlay == nil else { return }
                view.capturePreview()
            }
            pendingTabPreviewCapture = capture
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: capture)
        }
        // Also restore page focus when the selected tab was already active.
        if focusPage, !view.isHistoryPage { window?.makeFirstResponder(view.webView) }
        mark("responder_ms")
        BrainBridge.shared.send([
            "op": "event", "event": "tab_activated", "webview": view.webviewId,
            "last_active_at": Int(view.lastVisibleAt.timeIntervalSince1970),
        ])
        mark("notify_ms")
    }

    /// Commands act only on this window; no tab moves between profiles/windows.
    func applyWebsiteLayout(tree: [String: Any]) throws {
        let node = try WebsiteLayoutNode.parse(tree)
        let byID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.webviewId, $0) })
        guard node.ids.allSatisfy({ byID[$0] != nil }) else {
            throw layoutError("Layout leaves must reference tabs from this window")
        }
        headerFit.stop()
        let selected = node.ids.map { byID[$0]! }
        let focused = selected.first { $0 === activeTab } ?? selected[0]
        detachWebsiteLayout()
        activeTab?.removeFromSuperview()
        let layout = WebsiteLayout(frame: container.pageArea.bounds, node: node, views: byID)
        container.pageArea.addSubview(layout)
        websiteLayout = layout
        activeTab = nil
        activate(focused)
        paneFocusMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.window === self.window { self.focusPane(at: event.locationInWindow) }
            }
            return event
        }
    }

    func focusPane(at point: NSPoint) {
        guard let layout = websiteLayout, let root = window?.contentView,
              let hit = root.hitTest(root.convert(point, from: nil)),
              let view = layout.views.first(where: { hit === $0 || hit.isDescendant(of: $0) }),
              activeTab !== view else { return }
        activate(view, focusPage: false)
    }

    private func detachWebsiteLayout() {
        if let paneFocusMonitor { NSEvent.removeMonitor(paneFocusMonitor) }
        paneFocusMonitor = nil
        guard let layout = websiteLayout else { return }
        for view in layout.views { view.removeFromSuperview() }
        layout.removeFromSuperview()
        websiteLayout = nil
    }

    func resetWebsiteLayout() {
        guard websiteLayout != nil, let active = activeTab else { return }
        detachWebsiteLayout()
        activeTab = nil
        activate(active)
    }

    func websiteLayoutState() -> [String: Any] {
        ["tabs": tabs.map { ["webview": $0.webviewId, "url": $0.currentURLString ?? ""] },
         "panes": websiteLayout?.ids ?? activeTab.map { [$0.webviewId] } ?? [],
         "tree": websiteLayout?.tree ?? activeTab.map { ["type": "webview", "webview": $0.webviewId] } ?? [:],
         "active": activeTab?.webviewId ?? 0]
    }

    func websiteLayoutCommand(_ message: [String: Any]) throws -> [String: Any] {
        guard SiteAppConfiguration.current == nil, message["profile"] as? String == profile.id else {
            throw layoutError("Website layouts require a browser window in the requesting profile")
        }
        switch message["action"] as? String {
        case "get": break
        case "reset": resetWebsiteLayout()
        case "set":
            guard let tree = message["tree"] as? [String: Any] else { throw layoutError("Provide a layout tree") }
            try applyWebsiteLayout(tree: tree)
        case "create_tab":
            guard let value = message["url"] as? String, let url = URL(string: value),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                throw layoutError("Provide an http or https website URL")
            }
            let view = openTab(opener: activeTab?.webviewId, activate: false)
            view.load(urlString: value)
            var state = websiteLayoutState()
            state["created"] = view.webviewId
            return state
        default: throw layoutError("Unknown website layout action")
        }
        return websiteLayoutState()
    }

    private func layoutError(_ message: String) -> NSError {
        NSError(domain: "Bowser.WebsiteLayout", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Mount a background tab UNDER the active one for a short window, then
    /// unmount. Invisible to the user (the active tab fully covers it), but
    /// WebKit tracks view-in-window — not sibling occlusion — so the page
    /// gets rAF and media pipeline work. Enough for a media site to rebuild
    /// its stream after a respawn (bowser-browser-hj1); once audio plays,
    /// unmounting doesn't stop it.
    func warmTab(id: UInt64, ms: Int?) {
        guard let view = tabs.first(where: { $0.webviewId == id }),
              view !== activeTab, view.superview == nil
        else { return }
        view.warmingInBackground = true
        view.frame = container.pageArea.bounds
        if let active = activeTab, active.superview === container.pageArea {
            container.pageArea.addSubview(view, positioned: .below, relativeTo: active)
        } else {
            container.pageArea.addSubview(view, positioned: .below, relativeTo: websiteLayout)
        }
        let duration = Self.warmDuration(ms)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(duration)) {
            [weak self, weak view] in
            guard let self, let view, view !== self.activeTab,
                  self.websiteLayout?.ids.contains(view.webviewId) != true else { return }
            view.removeFromSuperview()
        }
    }

    /// Warm window in ms: clamped so a bad op can't pin a hidden webview to
    /// the hierarchy forever (rendering cost) or blink it uselessly.
    static func warmDuration(_ requested: Int?) -> Int {
        min(max(requested ?? 8000, 1000), 30000)
    }

    func activateLastFocusedTab() {
        guard let last = lastFocusedTab, tabs.contains(where: { $0 === last }), last !== activeTab else { return }
        activate(last)
    }

    /// ⌘⇧[/]: cycle the window's tab order, wrapping at the ends.
    func activateAdjacentTab(offset: Int) {
        if BrainBridge.shared.resources.shouldCoordinate, let active = activeTab {
            _ = BrainBridge.shared.resources.request(["action":"cycle", "tab":active.webviewId, "offset":offset]); return
        }
        guard tabs.count > 1, let active = activeTab,
              let index = tabs.firstIndex(where: { $0 === active })
        else { return }
        activate(tabs[Self.wrappedIndex(index + offset, count: tabs.count)])
    }

    static func wrappedIndex(_ index: Int, count: Int) -> Int {
        ((index % count) + count) % count
    }

    @discardableResult
    func activateTab(id: UInt64) -> Bool {
        guard let view = tabs.first(where: { $0.webviewId == id }) else { return false }
        activate(view)
        return true
    }

    /// Honor an explicit selection even when its window is minimized or on another display.
    func focusWindow() {
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Reorder without activating, reloading, or detaching any live page.
    @discardableResult
    func moveTab(id: UInt64, relativeTo target: UInt64, after: Bool) -> Bool {
        if BrainBridge.shared.resources.shouldCoordinate {
            guard id != target, tabs.contains(where: { $0.webviewId == id }), tabs.contains(where: { $0.webviewId == target }) else { return false }
            return BrainBridge.shared.resources.request(["action":"move", "tab":id, "target":target, "after":after])
        }
        guard id != target, let source = tabs.firstIndex(where: { $0.webviewId == id }),
              tabs.contains(where: { $0.webviewId == target }) else { return false }
        let view = tabs.remove(at: source)
        let destination = tabs.firstIndex(where: { $0.webviewId == target })!
        tabs.insert(view, at: destination + (after ? 1 : 0))
        BrainBridge.shared.send(["op": "event", "event": "tabs_reordered", "order": Self.orderedTabIDs])
        return true
    }

    /// Apply a validated controller decision without replacing any webview.
    func arrangeTabs(order: [UInt64], active: UInt64, focusPage: Bool) -> Bool {
        guard order.count == tabs.count,
              let selected = tabs.first(where: { $0.webviewId == active }) else { return false }
        if !tabs.elementsEqual(order, by: { $0.webviewId == $1 }) {
            var byID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.webviewId, $0) })
            var arranged: [EngineView] = []
            arranged.reserveCapacity(order.count)
            for id in order {
                guard let tab = byID.removeValue(forKey: id) else { return false }
                arranged.append(tab)
            }
            tabs = arranged
            BrainBridge.shared.send(["op":"event", "event":"tabs_reordered", "order":Self.orderedTabIDs])
        }
        // A command palette opened after a new-tab intent keeps its focus.
        activate(selected, focusPage: focusPage && !(window?.firstResponder is NSTextView && window?.firstResponder !== activeTab?.webView))
        return true
    }

    /// Close one tab. The window goes with the last one.
    func closeTab(_ view: EngineView, selecting preferred: UInt64? = nil, approved: Bool = false) {
        guard !view.isKept, tabs.contains(where: { $0 === view }) else { return }
        guard approved || BrainBridge.shared.resources.applying || view.canCloseImmediately() else { return }
        if BrainBridge.shared.resources.shouldCoordinate {
            var intent: [String: Any] = ["action":"close", "tab":view.webviewId]
            if let preferred { intent["selecting"] = preferred }
            _ = BrainBridge.shared.resources.request(intent); return
        }
        removeTab(view, selecting: preferred)
    }

    /// A background archive has no successor selection. Recheck host and document
    /// ownership after the WebKit probe, then save and remove in one main-actor turn.
    @discardableResult
    func archiveTabIfInactive(_ view: EngineView, now: Date, save: (URL, String, Profile) throws -> Void) async throws -> Bool {
        func eligibleURL() -> URL? {
            guard let interval = profile.tabArchiveInterval,
                  now.timeIntervalSince(view.lastVisibleAt) >= interval,
                  activeTab != nil, activeTab !== view, tabs.contains(where: { $0 === view }),
                  websiteLayout?.ids.contains(view.webviewId) != true,
                  (NSApp.delegate as? AppDelegate)?.isTerminating != true,
                  !BrainBridge.shared.resources.enabled || BrainBridge.shared.isConnected,
                  !BrainBridge.shared.resources.hasPendingIntents else { return nil }
            return view.archiveURL(for: profile)
        }
        guard let url = eligibleURL() else { return false }
        let page = view.webView
        let lastUse = view.lastVisibleAt
        if view.pendingRestoreURL == nil {
            guard await TabMemory.pageIsSafe(page, forArchive: true),
                  page === view.webView, view.lastVisibleAt == lastUse, eligibleURL() == url else { return false }
        }
        try save(url, view.currentTitle, profile)
        removeTab(view, selecting: nil, archived: true)
        return true
    }

    private func removeTab(_ view: EngineView, selecting preferred: UInt64?, archived: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0 === view }) else { return }
        defer { CommandBar.shared.tabRemoved(view.webviewId, from: self) }
        if !archived { ClosedTabs.shared.remember(view, at: index, in: self) }
        let wasActive = activeTab === view
        let recent = lastFocusedTab
        let wasPane = websiteLayout?.ids.contains(view.webviewId) == true
        let remainingTree = wasPane ? (try? WebsiteLayoutNode.parse(websiteLayout!.tree))?.removing(view.webviewId) : nil
        if wasPane { detachWebsiteLayout() }
        tabs.remove(at: index)
        focusedTabIDs.removeAll { $0 == view.webviewId }
        view.removeFromSuperview()
        view.tearDown(archived: archived)

        guard !tabs.isEmpty else {
            window?.close()
            return
        }
        if wasActive {
            if let preferred { activeTab = tabs.first(where: { $0.webviewId == preferred }) }
            else if !wasPane { activeTab = recent }
        }
        if let remainingTree {
            // The remaining IDs still belong to this window. Recompose without
            // reloading their pages, retaining dragged sizes from the snapshot.
            do { try applyWebsiteLayout(tree: remainingTree.json); return }
            catch { NSLog("Bowser: layout recomposition failed: %@", error.localizedDescription) }
        }
        if wasActive || wasPane || activeTab == nil || activeTab === view {
            let selected = activeTab.flatMap { active in tabs.first { $0 === active } } ?? tabs[min(index, tabs.count - 1)]
            activeTab = nil
            activate(selected)
        }
    }

    func closeTab(id: UInt64, selecting: UInt64? = nil) {
        guard let view = tabs.first(where: { $0.webviewId == id }) else { return }
        closeTab(view, selecting: selecting)
    }

    /// Window chrome follows the mounted tab only — background tabs are free
    /// to retitle and repaint themselves without touching what's on screen.
    private func wire(_ view: EngineView) {
        view.onNavigationChange = { [weak self, weak view] in
            guard let self, let view, self.activeTab === view else { return }
            self.refreshToolbarLoading(for: view)
            if self.navigationState != self.lastToolbarInputs?.navigation { self.syncModButtons() }
            self.headerFit.refresh()
        }
        view.onTitleChange = { [weak self, weak view] title in
            guard let self, let view, self.activeTab === view else { return }
            self.applyTitle(title)
        }
        view.onURLChange = { [weak self, weak view] url in
            if let view, let session = view.ask, URL(string: url)?.host != session.host {
                session.stopLocal()
                view.ask = nil
                if self?.activeTab === view { self?.restoreAsk() }
            }
            guard let self, self.activeTab === view else { return }
            self.refreshToolbarFavicon()
            self.syncModButtons()
            self.headerFit.refresh()
        }
        view.onFaviconChange = { [weak self, weak view] in
            guard let self, self.activeTab === view else { return }
            self.locationIcon = nil
            self.refreshToolbarFavicon()
        }
        view.onThemeColor = { [weak self, weak view] color in
            guard let self, let view, self.activeTab === view else { return }
            self.applyThemeColor(color)
        }
    }

    private func refreshProfileBadge() {
        // A single unconfigured Default window needs no badge. A named
        // profile is useful context even before a second profile is added.
        let plainDefault = profile.id == "default" && profile.name == "Default" &&
            profile.icon == nil && profile.tint == nil && (profile.character == nil || profile.character == "bowser")
        let hidden = (Profile.all.count <= 1 && plainDefault) || SiteAppConfiguration.current != nil
        profileIdentity.isHidden = hidden || isCaptureMode
        if isCaptureMode { captureHiddenViews[ObjectIdentifier(profileIdentity)] = (profileIdentity, hidden) }
        profileBadge.stringValue = profile.name
        profileBadge.textColor = .labelColor
        profileBadge.isHidden = (window?.frame.width ?? 0) < 600
        profilePortrait.image = profile.avatar?.image ?? profile.toolbarMark
        let identity = "\(profile.name) profile"
        profileIdentity.toolTip = identity
        profilePortrait.setAccessibilityLabel(identity)
        browserToolbar?.setProfileVisible(!hidden)
    }

    /// The brain changed the profile list (edited in Settings): re-read our
    /// profile and repaint badge, title and tint without a new window.
    func profileDidChange() {
        headerFit.stop()
        profile = Profile.find(profile.id)
        refreshProfileBadge()
        syncModButtons()
        headerFit.refresh()
        applyTitle(activeTab?.currentTitle ?? "")
        applyThemeColor(activeTab?.themeColor)
    }

    /// Capture mode keeps the page geometry and native titlebar height stable.
    var captureChromeViews: [NSView] {
        [browserToolbar?.location, profileIdentity, nativeToolbar].compactMap { $0 } +
            [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
    }

    func setCaptureMode(_ enabled: Bool) {
        guard SiteAppConfiguration.current == nil else { return }
        isCaptureMode = enabled
        if enabled { headerFit.stop() }
        if enabled {
            for view in captureChromeViews {
                let id = ObjectIdentifier(view)
                if captureHiddenViews[id] == nil { captureHiddenViews[id] = (view, view.isHidden) }
                view.isHidden = true
            }
        } else {
            for entry in captureHiddenViews.values { entry.view.isHidden = entry.hidden }
            captureHiddenViews.removeAll()
            headerFit.refresh()
        }
    }

    private func adoptChrome(from view: EngineView) {
        // An inactive tab may have received a replacement file at the same path.
        locationIcon = nil
        let loading = view.webView.isLoading
        if loadingLine.loading != loading { loadingLine.loading = loading }
        applyTitle(view.currentTitle)
        // Keep the current tint until the freshly painted page reports its own.
        // Resetting to the system appearance here would restyle the whole window twice.
        if !view.awaitingPageTint { applyThemeColor(view.themeColor) }
        headerFit.refresh()
    }

    private func refreshToolbarFavicon() {
        guard let browserToolbar else { return }
        if let path = activeTab?.faviconPath, !path.isEmpty,
           let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let modified = attributes[.modificationDate] as? Date {
            if path != locationIcon?.path || modified != locationIcon?.modified {
                locationIcon = NSImage(contentsOfFile: path).map { (path, modified, $0) }
            }
        } else {
            locationIcon = nil
        }
        browserToolbar.updateLocation(url: activeTab?.currentURLString, title: activeTab?.currentTitle ?? "", icon: locationIcon?.image)
    }

    // Avoid flashing Stop and animating the line for brief navigations.
    // Keep address, permissions and back/forward updates synchronous.
    private var pendingLoadingIndicator: Task<Void, Never>?
    private func refreshToolbarLoading(for view: EngineView) {
        guard view.webView.isLoading else {
            pendingLoadingIndicator?.cancel()
            pendingLoadingIndicator = nil
            if loadingLine.loading { loadingLine.loading = false }
            return
        }
        guard !loadingLine.loading, pendingLoadingIndicator == nil else { return }
        pendingLoadingIndicator = Task { [weak self, weak view] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let view, self.activeTab === view else { return }
            self.pendingLoadingIndicator = nil
            guard view.webView.isLoading else { return }
            self.loadingLine.loading = true
            self.syncModButtons()
        }
    }

    private func applyTitle(_ title: String) {
        let shown = title.isEmpty ? "Bowser" : title
        let caption = profile.icon.map { "\($0) \(shown)" } ?? shown
        if window?.title != caption { window?.title = caption }
        refreshToolbarFavicon()
    }

    private func applyThemeColor(_ pageColor: NSColor?) {
        guard let window else { return }
        // Native material follows the page appearance; profile tint remains
        // on its identity and command button.
        let color = ChromeSurface.theme(for: profile.id).color("background") ?? pageColor
        let background = color ?? .windowBackgroundColor
        if window.backgroundColor != background { window.backgroundColor = background }
        let appearance: NSAppearance.Name?
        if let color, let rgb = color.usingColorSpace(.sRGB) {
            let luminance =
                0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            appearance = luminance < 0.5 ? .darkAqua : .aqua
        } else {
            appearance = nil
        }
        if window.appearance?.name != appearance {
            window.appearance = appearance.flatMap { NSAppearance(named: $0) }
        }
        headerFit.updateAppearance()
    }

    // MARK: - Chrome

    private var navigationState: ToolbarNavigationState {
        let page = activeTab?.isHistoryPage == false ? activeTab?.webView : nil
        return ToolbarNavigationState(canGoBack: page?.canGoBack == true,
                                      canGoForward: page?.canGoForward == true,
                                      canReload: activeTab?.currentURLString != nil,
                                      isLoading: page?.isLoading == true && loadingLine.loading)
    }

    private func clusterView() -> some View {
        CmdCluster(
            profileID: profile.id,
            theme: ChromeSurface.theme(for: profile.id),
            siteMods: currentSiteMods,
            navigation: navigationState,
            modWidth: max(0, controlsWidth - 202 - (activeTab?.downloadableResource == nil ? 0 : 27)),
            tint: profile.color.map { Color(nsColor: $0) },
            openBar: { [weak self] in
                guard let self else { return }
                CommandBar.shared.show(for: self)
            },
            goBack: { [weak self] in self?.activeTab?.goBack(nil) },
            goForward: { [weak self] in self?.activeTab?.goForward(nil) },
            reload: { [weak self] in self?.activeTab?.reloadPage() },
            stop: { [weak self] in self?.activeTab?.webView.stopLoading() },
            downloadResource: activeTab?.downloadableResource == nil ? nil : { [weak self] in self?.activeTab?.saveResource() },
            modClick: { [weak self] id in self?.nativeToolbarAction("mod:" + id) }
        )
    }

    func windowDidResize(_ notification: Notification) {
        layoutAsk()
        layoutLearning()
        if let window {
            profileBadge.isHidden = window.frame.width < 600
            if window.toolbar != nil { browserToolbar?.trackTitlebar(in: window) }
        }
        syncModButtons()
    }

    func focusOmnibar() {
        CommandBar.shared.show(for: self)
    }

    @objc func focusOmnibarAction(_ sender: Any?) {
        focusOmnibar()
    }

    @objc func openLocationAction(_ sender: Any?) {
        CommandBar.shared.show(for: self, invocation: .location)
    }

    func loadURL(_ url: String) {
        activeTab?.load(urlString: url)
    }

    var currentSiteMods: [ChromeSurface.SiteMod] {
        ChromeSurface.siteMods(for: profile.id, url: activeTab?.currentURLString)
    }
    /// Site mods are listed in a persistent toolbar dropdown.
    func syncModButtons() {
        guard let browserToolbar else { return }
        if isCaptureMode { setCaptureMode(true) }
        let navigation = navigationState
        let hasResource = activeTab?.downloadableResource != nil
        let buttons = ChromeSurface.buttons(for: profile.id)
        let modWidth = min(CGFloat(buttons.count) * 27, min(135, max(0, (window?.frame.width ?? 800) - 640)))
        let theme = ChromeSurface.theme(for: profile.id)
        let siteMods = currentSiteMods
        let inputs = ToolbarInputs(navigation: navigation, modWidth: modWidth, siteMods: siteMods, buttons: buttons,
                                   theme: theme, profileTint: profile.tint, hasResource: hasResource,
                                   capturing: tabs.contains { $0.webView.cameraCaptureState != .none || $0.webView.microphoneCaptureState != .none })
        guard inputs != lastToolbarInputs else { return }
        controlsWidth = 202 + modWidth + (hasResource ? 27 : 0)
        browserToolbar.setControlsWidth(controlsWidth)
        browserToolbar.setCapturing(inputs.capturing)
        let tint = profile.color?.usingColorSpace(.sRGB)
        let payload: [String: Any] = [
            "revealed": true, "modWidth": modWidth, "colors": theme.colors,
            "navigation": navigation.snapshot,
            "siteMods": siteMods.prefix(128).map { ["id": $0.id, "title": $0.title, "on": $0.on] as [String: Any] },
            "tint": tint.map { [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent] } as Any? ?? NSNull(),
            "buttonStyle": theme.buttonStyle, "cornerRadius": theme.cornerRadius,
            "showNavigation": theme.showNavigation,
            "permissionsAvailable": true,
            "resourceAvailable": hasResource,
            "capturing": inputs.capturing,
            "buttons": buttons.prefix(128).map { ["id": $0.id, "title": $0.title, "symbol": $0.symbol as Any? ?? NSNull()] }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        lastToolbarInputs = inputs
        if inputs.capturing || hasResource { headerFit.stop() }
        clusterHosting?.rootView = AnyView(clusterView())
        nativeToolbar?.setSnapshot(data)
    }

    func nativeToolbarAction(_ event: String) {
        switch event {
        case "permissions":
            let capturing = tabs.first { $0.webView.cameraCaptureState != .none || $0.webView.microphoneCaptureState != .none }
            SitePermissionsWindow.shared.open(engine: capturing ?? activeTab)
        case "command": focusOmnibar()
        case "back": activeTab?.goBack(nil)
        case "forward": activeTab?.goForward(nil)
        case "reload": activeTab?.reloadPage()
        case "stop": activeTab?.webView.stopLoading()
        case "download-resource": activeTab?.saveResource()
        default:
            guard event.hasPrefix("mod:") else { return }
            let id = String(event.dropFirst(4))
            if id.hasPrefix("site-mod:"),
               let mod = currentSiteMods.first(where: { $0.id == String(id.dropFirst(9)) }) {
                ChromeSurface.emit(["op": "event", "event": "surface", "surface": "mods",
                    "id": "toggle", "value": ["payload": mod.id, "on": !mod.on],
                    "webview": activeTab?.webviewId ?? 0, "profile": profile.id])
                return
            }
            guard ["mods", "global_mods"].contains(id) || ChromeSurface.buttons(for: profile.id).contains(where: { $0.id == id }) else { return }
            var message: [String: Any] = ["op": "event", "event": "chrome_click", "id": id]
            if ["mods", "global_mods"].contains(id) {
                message["webview"] = activeTab?.webviewId ?? 0
                message["profile"] = profile.id
            }
            ChromeSurface.emit(message)
        }
    }

    func syncToolbars() {
        container.setBars(ChromeSurface.toolbars(for: profile.id))
        headerFit.refresh()
    }

    func syncShellTheme() {
        let theme = ChromeSurface.theme(for: profile.id)
        container.theme = theme
        browserToolbar?.apply(theme)
        // Let the window color show through the titlebar only for explicit mod backgrounds.
        window?.titlebarAppearsTransparent = theme.color("background") != nil
        applyThemeColor(activeTab?.themeColor)
        syncModButtons()
    }

    // Bare words search; things that look like URLs get https://.
    static func normalize(_ input: String, searchEngine: SearchEngine = .selected()) -> String {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let file = EngineView.localFileURL(input) { return file.absoluteString }
        if input.contains("://") { return input }
        if input.contains(".") && !input.contains(" ") { return "https://\(input)" }
        return searchEngine.searchURL(input)
    }

    // MARK: - NSWindowDelegate

    /// The traffic light (and performClose:) means Close Tab, just like ⌘W.
    /// Explicit Close Window and application teardown call close() directly.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if activeTab?.isKept == true { SurfaceManager.shared.pulseDock(); return false }
        guard let active = activeTab else { return true }
        if tabs.count == 1 { return active.canCloseImmediately() }
        closeTab(active)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        dismissLearning()
        pendingTabPreviewCapture?.cancel()
        pendingTabPreviewCapture = nil
        headerFit.stop()
        browserToolbar?.stopTracking()
        nativeToolbar?.retire()
        container.releaseLocalState()
        detachWebsiteLayout()
        ChromeSurface.unregister(self)
        Self.all.removeAll { $0 === self }
        CaptureMode.shared.refreshSharing()
        for tab in tabs { tab.tearDown() }
        tabs = []
        focusedTabIDs.removeAll()
        activeTab = nil
    }

    func windowDidResignKey(_ notification: Notification) { browserToolbar?.setPointerInside(false) }

    func windowDidBecomeKey(_ notification: Notification) {
        CommandBar.shared.prepareWhenIdle(for: self)
        headerFit.refresh()
        if let window, window.toolbar != nil { browserToolbar?.trackTitlebar(in: window) }
        (NSApp.delegate as? AppDelegate)?.rebuildModMenuItems()
        // Panels ride with the focused browser window (bowser-browser-fwz).
        if let window { SurfaceManager.shared.orderAllFront(parent: window) }
        // Same reveal as a tab switch: the dock slides out for a beat so the
        // switch to this window/profile shows its tabs.
        SurfaceManager.shared.pulseEdges()
        guard let view = activeTab else { return }
        view.markSelected()
        BrainBridge.shared.send([
            "op": "event", "event": "tab_activated", "webview": view.webviewId,
            "last_active_at": Int(view.lastVisibleAt.timeIntervalSince1970),
        ])
    }

    private func persistWindowState() {
        guard let window else { return }
        if !window.styleMask.contains(.fullScreen) {
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameKey(for: profile))
        }
    }

    func windowDidMove(_ notification: Notification) { persistWindowState() }
    func windowDidEndLiveResize(_ notification: Notification) {
        persistWindowState()
        headerFit.refresh()
    }
    func windowWillEnterFullScreen(_ notification: Notification) { headerFit.stop() }

    static func fullscreenKey(for profile: Profile) -> String { frameKey(for: profile) + ".fullscreen" }

    func restoreFullscreen() {
        let key = Self.fullscreenKey(for: profile)
        let saved = UserDefaults.standard.object(forKey: key) as? Bool
            ?? (profile.id == "default" && UserDefaults.standard.bool(forKey: "BowserWasFullscreen"))
        guard saved else { return }
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window, !window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { NativeModuleRuntime.toolbar.clearTransition(window); NativeModuleRuntime.surfaces.clearTransition(window) }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { NativeModuleRuntime.toolbar.clearTransition(window); NativeModuleRuntime.surfaces.clearTransition(window) }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let window, window.toolbar != nil { browserToolbar?.trackTitlebar(in: window) }
        if isCaptureMode { setCaptureMode(true) }
        UserDefaults.standard.set(true, forKey: Self.fullscreenKey(for: profile))
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        headerFit.refresh()
        if let window, window.toolbar != nil { browserToolbar?.trackTitlebar(in: window) }
        if isCaptureMode { setCaptureMode(true) }
        guard (NSApp.delegate as? AppDelegate)?.isTerminating != true else { return }
        UserDefaults.standard.set(false, forKey: Self.fullscreenKey(for: profile))
    }
}

struct CmdCluster: View {
    let profileID: String
    var theme = ShellTheme.native
    var siteMods: [ChromeSurface.SiteMod] = []
    var navigation = ToolbarNavigationState(canGoBack: false, canGoForward: false, canReload: false, isLoading: false)
    var modWidth: CGFloat = 135
    /// The window's profile tint — painted on the ⌘K keycap only (the
    /// owner's call: not the whole bar, not the command palette).
    let tint: Color?
    let openBar: () -> Void
    let goBack: () -> Void
    let goForward: () -> Void
    let reload: () -> Void
    var stop: () -> Void = {}
    var downloadResource: (() -> Void)? = nil
    let modClick: (String) -> Void

    var body: some View {
        HStack(spacing: 3) {
            Button(action: openBar) {
                Text("⌘K")
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color(nsColor: theme.color("button_foreground") ?? .labelColor))
                    .frame(width: 50, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: theme.cornerRadius)
                            .fill(theme.color("button_background").map { Color(nsColor: $0) }
                                  ?? tint?.opacity(0.22) ?? Color(nsColor: .quaternaryLabelColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: theme.cornerRadius)
                            .strokeBorder(
                                Color(nsColor: theme.color("accent") ?? .separatorColor),
                                lineWidth: 1.2
                            )
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Command bar (⌘K)")
            .accessibilityLabel("Command bar")
            Menu {
                if siteMods.isEmpty {
                    Text("No mods for this site")
                } else {
                    ForEach(siteMods) { mod in
                        Toggle(mod.title, isOn: Binding(
                            get: { mod.on },
                            set: { on in
                                if on != mod.on { modClick("site-mod:" + mod.id) }
                            }
                        ))
                    }
                }
                Divider()
                Button("Show global mods") { modClick("global_mods") }
            } label: {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 26)
            .help("Mods for this site")
            .accessibilityLabel("Mods for this site")
            Group {
                clusterButton("chevron.left", width: 28, action: goBack)
                    .disabled(!navigation.canGoBack)
                    .help("Back (⌘[)")
                    .accessibilityLabel("Back")
                clusterButton("chevron.right", width: 28, action: goForward)
                    .disabled(!navigation.canGoForward)
                    .help("Forward (⌘])")
                    .accessibilityLabel("Forward")
                clusterButton(navigation.isLoading ? "xmark" : "arrow.clockwise", width: 28,
                              action: navigation.isLoading ? stop : reload)
                    .disabled(!navigation.isLoading && !navigation.canReload)
                    .help(navigation.isLoading ? "Stop loading" : "Reload this tab (⌘R)")
                    .accessibilityLabel(navigation.isLoading ? "Stop loading" : "Reload this tab")
                if let downloadResource {
                    clusterButton("arrow.down.to.line", action: downloadResource)
                        .help("Download file")
                        .accessibilityLabel("Download file")
                }
                if !ChromeSurface.buttons(for: profileID).isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 3) {
                ForEach(ChromeSurface.buttons(for: profileID), id: \.id) { button in
                    clusterButton(button.symbol ?? "puzzlepiece.extension") {
                        modClick(button.id)
                    }
                    .help(button.title)
                    .accessibilityLabel(button.title)
                }
                        }
                    }.scrollIndicators(.hidden)
                        .frame(width: modWidth, height: 26)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ToolbarWindowDragHandle())
    }

    private func clusterButton(_ symbol: String, width: CGFloat = 24, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.color("button_foreground").map { Color(nsColor: $0) } ?? .primary)
                .frame(width: width, height: 26)
                .background {
                    RoundedRectangle(cornerRadius: theme.cornerRadius)
                        .fill(theme.color("button_background").map { Color(nsColor: $0) } ?? .clear)
                }
                .overlay {
                    if theme.buttonStyle == "beveled" {
                        RoundedRectangle(cornerRadius: theme.cornerRadius)
                            .strokeBorder(LinearGradient(colors: [.white, Color(nsColor: theme.color("border") ?? .darkGray)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Translucent adaptive wash over the page top; fully click-through so the
/// page under it stays interactive. Alpha is the transparency dial.
final class BandScrimView: NSView {
    var theme: ShellTheme = .native { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }


    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateLayer() {
        layer?.backgroundColor =
            (theme.color("background") ?? NSColor.windowBackgroundColor.withAlphaComponent(0.42)).cgColor
        layer?.borderColor = theme.color("border")?.cgColor
        layer?.borderWidth = theme.color("border") == nil ? 0 : 1
    }

    // Page content is transform-shifted below the band, so nothing
    // interactive lives under it — the band can own its clicks and act
    // as the window's drag handle. Edge margins stay free for the
    // window's resize zones (grabbing them here made the shell
    // unresizable from the top).
    override var mouseDownCanMoveWindow: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let margin: CGFloat = 7
        if local.y >= bounds.height - margin
            || local.x <= margin
            || local.x >= bounds.width - margin {
            return nil // let AppKit's edge-resize zones have it
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
