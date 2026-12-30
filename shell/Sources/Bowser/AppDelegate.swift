import AppKit
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var siteTerminationObserver: NSObjectProtocol?
    private var didFinishLaunching = false
    private(set) var admissionRequired = false
    private var browserStarted = false
    private var browserStarting = false
    private(set) var isTerminating = false
    private var pendingExternalURLs: [URL] = []
    private let whatsNew = WhatsNewWindow()
    @objc private func showChanges(_ sender: Any?) { whatsNew.show() }
    private let archivedTabsWindow = ArchivedTabsWindow()
    private lazy var externalProfilePicker = ExternalProfilePicker { [weak self] urls, profile in
        guard let self else { return }
        for url in urls {
            let tab = self.openTab(url: url.absoluteString, profile: profile)
            let window = BrowserWindowController.host(of: tab.webviewId)?.window
            window?.deminiaturize(nil)
            window?.makeKeyAndOrderFront(nil)
        }
        CommandBar.shared.hide()
    }

    private var pendingModDestinations: [ModDestination] = []
    private var modDestinationsReady = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" { SiteAppNotifications.shared.start() }
    }

    func openModDestination(_ destination: ModDestination) {
        guard SiteAppConfiguration.current == nil, !isTerminating else { return }
        if modDestinationsReady { destination.open(in: self) }
        else if !pendingModDestinations.contains(destination) { pendingModDestinations.append(destination) }
    }

    func finishModDestinationRestore() {
        guard browserStarted, !isTerminating, !modDestinationsReady else { return }
        modDestinationsReady = true
        let pending = pendingModDestinations
        pendingModDestinations.removeAll()
        for destination in pending { destination.open(in: self) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Decide before the first window/backend can persist a new session.
        admissionRequired = !SourceBuildPolicy.community && OnboardingStartup.needsSetup(home: BowserPaths.home)
        if Bundle.main.infoDictionary?["BowserChannel"] as? String == "staging" {
            NSApp.dockTile.badgeLabel = "STG"
        }
        SurfaceHostServices.configure()
        didFinishLaunching = true
        Task {
            let receipt = try? RegistrationStore(directory: BowserPaths.home).load()
            await Telemetry.shared.start(token: receipt?.telemetryToken)
            AppUsage.shared.start(activated: receipt != nil)
        }
        buildMenu()
        if !SourceBuildPolicy.community { AppUpdates.shared.start() }
        if admissionRequired { showAdmission(); return }
        startBrowser()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppUsage.shared.becameActive()
    }

    private func showAdmission() {
        OnboardingWindow.shared.show { [weak self] in
            guard let self, !OnboardingStartup.needsSetup(home: BowserPaths.home) else { return }
            admissionRequired = false
            startBrowser()
        }
    }

    private func startBrowser() {
        guard !admissionRequired, !browserStarted, !browserStarting else { return }
        browserStarting = true
        if SiteAppConfiguration.current != nil || !FileManager.default.fileExists(atPath: SessionCookies.file.path) {
            finishStartingBrowser()
            return
        }
        Task {
            if SiteAppConfiguration.current == nil {
                do { try await SessionCookies.restore() }
                catch { NSLog("Session cookie restoration failed (%@)", String(describing: type(of: error))) }
            }
            if isTerminating {
                try? await SessionCookies.save()
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            finishStartingBrowser()
        }
    }

    private func finishStartingBrowser() {
        browserStarting = false
        browserStarted = true
        let restoringTabs = SiteAppConfiguration.current == nil && Self.hasSavedTabs(in: BowserPaths.home)
        buildMenu()
        TabMemory.shared.start { await SavedLibrary.checkDueProfiles() }
        // Before any webview exists: embedded players need real third-party
        // cookies (bowser-browser-yll).
        EngineView.disableTrackingPrevention()
        WatchCenter.shared.start()
        BrainBridge.shared.start()
        BackendLifecycle.shared.start()
        if let configuration = SiteAppConfiguration.current {
            let controller = BrowserWindowController(profile: Profile.find(configuration.profile))
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            controller.restoreFullscreen()
            SiteAppRuntime.shared.start(configuration, controller: controller)
        } else if pendingExternalURLs.isEmpty {
            openWindow(showBlankPrompt: !restoringTabs && pendingModDestinations.isEmpty)
        } else {
            let urls = pendingExternalURLs
            pendingExternalURLs.removeAll()
            openExternalURLs(urls)
        }
        if SiteAppConfiguration.current == nil {
            if restoringTabs {
                // Give the session a chance to supply an existing tab even on
                // cold notification launches. Bound the wait if restore fails.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.finishModDestinationRestore()
                }
            } else {
                finishModDestinationRestore()
            }
            MCPConnections.shared.start()
            whatsNew.didLaunch()
            SiteAppHub.shared.start()
            TabAppBundle.upgradeSavedApps()
            siteTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
            ) { notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier?.hasPrefix("com.foxwiseai.bowser.site.") == true,
                      let url = app.bundleURL else { return }
                MainActor.assumeIsolated { TabAppBundle.upgradeSavedApps(.bundle(url)) }
            }
        }
        NSApp.activate()
        if SiteAppConfiguration.current == nil {
            NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
                MainActor.assumeIsolated { ListSuggestions.shared.gesture(event) }
                return event
            }
        }

        // WKWebView (as first responder) claims ⌘-key equivalents before the
        // menu ever sees them — intercept ours ahead of window dispatch.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleShortcut(event)
        }
    }

    func handleShortcut(_ event: NSEvent) -> NSEvent? {
        if CommandBar.shared.handleCloseShortcut(event) { return nil }
        let controller = Self.browserController(eventWindow: event.window, keyWindow: NSApp.keyWindow,
                                                mainWindow: NSApp.mainWindow)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53, flags.isEmpty, let controller, event.window === controller.window, controller.askHost != nil {
            controller.dismissAsk()
            return nil
        }
        if event.keyCode == 53, flags.isEmpty, controller?.pageFindBar?.isHidden == false {
            controller?.pageFindBar?.dismiss()
            return nil
        }
        if flags == .control, event.keyCode == 48, let controller {
            controller.activateLastFocusedTab()
            return nil
        }
        // ⌘` / ⌘⇧` by PHYSICAL key (kVK_ANSI_Grave): the typed character
        // for that key varies by layout, and a miss here beeps.
        if event.keyCode == 50 || event.keyCode == 10, flags == .command || flags == [.command, .shift] {
            self.cycleWindows(forward: flags == .command)
            return nil
        }
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z",
           SiteAppConfiguration.current == nil, !CommandBar.shared.isVisible {
            let window = event.window ?? NSApp.keyWindow
            guard window === controller?.window, window?.attachedSheet == nil,
                  !(window?.firstResponder is NSText), controller?.activeTab?.editorFocused != true,
                  controller?.askHost == nil, controller?.pageFindBar?.isHidden != false,
                  window?.firstResponder?.undoManager?.canUndo != true else { return event }
            if event.isARepeat { return nil }
            if ClosedTabs.shared.undo(in: controller) { return nil }
        }
        if controller == nil, flags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() != "," { return event }
        // ⌘⇧[ / ⌘⇧] cycle tabs (Safari muscle memory; arrows would
        // collide with select-to-line-edge in text fields).
        if flags == [.command, .shift] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "[":
                controller?.activateAdjacentTab(offset: -1)
                return nil
            case "]":
                controller?.activateAdjacentTab(offset: 1)
                return nil
            case "r":
                if !event.isARepeat { controller?.activeTab?.reloadPage(fromOrigin: true) }
                return nil
            case "g":
                controller?.findNext(backwards: true)
                return nil
            case "c":
                self.copyURL(from: controller)
                return nil
            case "`", "~":
                self.cycleWindows(forward: false)
                return nil
            default:
                return event
            }
        }
        guard flags == .command,
              let key = event.charactersIgnoringModifiers?.lowercased()
        else { return event }
        switch key {
        case "k", "l":
            guard SiteAppConfiguration.current == nil else { return event }
            if let controller {
                if key == "k" {
                    guard !event.isARepeat else { return nil }
                    if CommandBar.shared.handShortcutToPage(event, for: controller) { return nil }
                }
                CommandBar.shared.show(for: controller, invocation: key == "l" ? .location : .commands)
            }
            return nil
        case "j":
            if !event.isARepeat { controller?.showAsk() }
            return nil
        case "f":
            controller?.showFindInPage()
            return nil
        case "g":
            controller?.findNext()
            return nil
        case "r":
            controller?.activeTab?.reloadPage()
            return nil
        case "p":
            guard let controller, event.window === controller.window, controller.window?.attachedSheet == nil else { return event }
            if !event.isARepeat { controller.activeTab?.printPage() }
            return nil
        case "s":
            guard controller?.activeTab?.downloadableResource != nil else { return event }
            controller?.activeTab?.saveResource(destination: .saveAs)
            return nil
        case ",":
            self.openSettings(nil)
            return nil
        case "`":
            self.cycleWindows(forward: true)
            return nil
        case "=", "+":
            controller?.activeTab?.zoom(direction: 1)
            return nil
        case "-":
            controller?.activeTab?.zoom(direction: -1)
            return nil
        case "0":
            controller?.activeTab?.zoom(direction: 0)
            return nil
        default:
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        SiteAppConfiguration.current != nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        if browserStarting { return .terminateLater }
        return browserStarted ? BackendLifecycle.shared.quit() : .terminateNow
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let urls = Self.webURLs(from: urls)
        guard !urls.isEmpty else { return }
        guard didFinishLaunching else {
            pendingExternalURLs.append(contentsOf: urls)
            return
        }
        openExternalURLs(urls)
        application.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if admissionRequired { showAdmission(); return false }
        if browserStarting { return false }
        guard SiteAppConfiguration.current != nil else {
            if BrowserWindowController.all.isEmpty && externalProfilePicker.model.linkCount == 0 { openWindow() }
            return true
        }
        let controller = currentController ?? BrowserWindowController.all.last
        controller?.window?.deminiaturize(nil)
        controller?.window?.makeKeyAndOrderFront(nil)
        return false
    }

    nonisolated static func webURLs(from urls: [URL]) -> [URL] {
        urls.filter { url in
            guard let scheme = url.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https" || url.isFileURL
        }
    }

    @objc func openFile(_ sender: Any?) {
        if admissionRequired { showAdmission(); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            self?.openExternalURLs(panel.urls)
        }
    }

    private func openExternalURLs(_ urls: [URL]) {
        if admissionRequired { pendingExternalURLs.append(contentsOf: urls); showAdmission(); return }
        if browserStarting { pendingExternalURLs.append(contentsOf: urls); return }
        if SiteAppConfiguration.current == nil {
            externalProfilePicker.receive(urls)
            return
        }
        for url in urls {
            openTab(url: url.absoluteString)
        }
    }

    /// Keyboard events carry their receiving window, including during focus transitions.
    /// A key utility window must never fall through to a browser behind it.
    var currentController: BrowserWindowController? {
        let event = NSApp.currentEvent
        let receiver = event?.type == .keyDown ? event?.window : nil
        return Self.browserController(eventWindow: receiver, keyWindow: NSApp.keyWindow,
                                      mainWindow: NSApp.mainWindow)
    }

    static func browserController(eventWindow: NSWindow?, keyWindow: NSWindow?,
                                  mainWindow: NSWindow?) -> BrowserWindowController? {
        guard let window = eventWindow ?? keyWindow ?? mainWindow else { return nil }
        if let controller = window.windowController as? BrowserWindowController { return controller }
        if let owned = window as? BrowserOwnedPanel { return owned.browserOwner }
        if let parent = window.parent, let controller = parent.windowController as? BrowserWindowController {
            return controller
        }
        return nil
    }

    /// The webview the user is looking at — the opener for anything they open.
    var currentWebviewId: UInt64? { currentController?.activeTab?.webviewId }

    // Only the initial window can be filled by Session.rebuild. Avoid building
    // and focusing the command palette just to tear it down at first commit.
    static func hasSavedTabs(in home: URL) -> Bool {
        let file = home.appendingPathComponent("session.json")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 2_000_000, let data = try? Data(contentsOf: file),
              let session = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tabs = session["tabs"] as? [[String: Any]] else { return false }
        return tabs.contains { tab in
            guard let url = tab["url"] as? String else { return false }
            return url.hasPrefix("https://") || url.hasPrefix("http://") || url.hasPrefix("file:")
        }
    }

    @discardableResult
    func openWindow(profile requested: Profile? = nil, showBlankPrompt: Bool = true) -> BrowserWindowController {
        let profile = SiteAppConfiguration.current.map { Profile.find($0.profile) } ?? requested ?? Profile.main
        let isFirstWindowForProfile = !BrowserWindowController.all.contains { $0.profile.id == profile.id }
        // The controller brings its own first tab and emits tab_opened.
        let controller = BrowserWindowController(profile: profile)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        // The omnibar greets a COLD start (blank tab, nothing to show); a
        // resurrecting window is about to display the restored session and
        // the palette popping over the freeze-frame breaks the illusion
        // (bowser-browser-xl8).
        if showBlankPrompt, !controller.isResurrecting, let tab = controller.activeTab {
            CommandBar.shared.show(for: controller, invocation: .newTab(tab))
        }
        if isFirstWindowForProfile { controller.restoreFullscreen() }
        return controller
    }

    /// Open a tab in the current window, creating a window if there is none.
    /// `activate: false` leaves it detached in memory — nothing on screen
    /// moves, and the dock picks it up from the tab_opened event.
    @discardableResult
    func openTab(
        url: String? = nil,
        activate: Bool = true,
        configuration: WKWebViewConfiguration? = nil,
        opener explicitOpener: UInt64? = nil,
        profile requestedProfile: String? = nil,
        append: Bool = false
    ) -> EngineView {
        if let site = SiteAppConfiguration.current {
            // App popups get visible windows, never hidden tabs with no strip.
            let controller = openWindow(profile: Profile.find(site.profile))
            if let url { controller.loadURL(url) }
            return controller.activeTab
        }
        // A profile was named (the brain's open_tab / a restore): the tab goes
        // to that profile's window, creating one — its first tab takes the
        // URL, so exactly one tab_opened is emitted — if there is none.
        if let requestedProfile, explicitOpener == nil {
            let target = Profile.find(requestedProfile)
            if let controller = BrowserWindowController.all.last(where: { $0.profile.id == target.id }) {
                let view = controller.openTab(configuration: configuration, opener: nil, activate: activate, append: append)
                if let url { view.load(urlString: url) }
                return view
            }
            let controller = openWindow(profile: target)
            if let url { controller.loadURL(url) }
            return controller.activeTab
        }
        let opener = explicitOpener ?? currentWebviewId
        // Popups and link-opened tabs stay in their opener's window — same
        // profile, same data store.
        let host = explicitOpener.flatMap { BrowserWindowController.host(of: $0) }
        guard let controller = host ?? currentController else {
            let controller = openWindow()
            if let url { controller.loadURL(url) }
            return controller.activeTab
        }
        let view = controller.openTab(
            configuration: configuration, opener: opener, activate: activate, append: append
        )
        if let url { view.load(urlString: url) }
        return view
    }

    /// ⌘T: a new webview, switched to at once, omnibar up. No tab group is
    /// created and no tab bar appears — there is no native tabbing left.
    @objc func newTab(_ sender: Any?) {
        if admissionRequired { showAdmission(); return }
        if SiteAppConfiguration.current != nil { return }
        guard let controller = currentController else {
            openWindow()
            return
        }
        let tab = controller.openTab(opener: controller.activeTab?.webviewId, activate: true)
        CommandBar.shared.show(for: controller, invocation: .newTab(tab))
    }

    /// ⌘N: another window of the CURRENT profile.
    /// ⌘` / ⌘⇧`: cycle browser windows (one per profile, typically) the way
    /// macOS does — the front window goes to the back, so repeated presses
    /// visit every window instead of ping-ponging between two.
    @objc func cycleWindowsForward(_ sender: Any?) { cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { cycleWindows(forward: false) }

    func cycleWindows(forward: Bool) {
        let windows = NSApp.orderedWindows.filter { $0.windowController is BrowserWindowController && $0.isVisible }
        guard windows.count > 1 else { return }
        let front = windows[0]
        let next = windows[Self.nextWindowIndex(count: windows.count, forward: forward)]
        next.makeKeyAndOrderFront(nil)
        if forward { front.orderBack(nil) }
    }

    /// Index (in front-to-back order) of the window to bring forward:
    /// forward = the one right behind the front window; backward = the
    /// back-most. Pure — tested.
    nonisolated static func nextWindowIndex(count: Int, forward: Bool) -> Int {
        guard count > 1 else { return 0 }
        return forward ? 1 : count - 1
    }

    /// ⌘,: the conventional Settings window.
    @objc func openSettings(_ sender: Any?) {
        if admissionRequired { showAdmission(); return }
        guard SiteAppConfiguration.current == nil else { return }
        SettingsWindow.shared.show()
    }

    @objc func newWindow(_ sender: Any?) {
        if admissionRequired { showAdmission(); return }
        if SiteAppConfiguration.current != nil { currentController?.window?.makeKeyAndOrderFront(nil); return }
        openWindow(profile: currentController?.profile ?? Profile.main)
    }

    @objc func newWindowInProfile(_ sender: NSMenuItem) {
        if admissionRequired { showAdmission(); return }
        guard SiteAppConfiguration.current == nil else { return }
        guard let id = sender.representedObject as? String else { return }
        openWindow(profile: Profile.find(id))
    }

    private var profileMenu: NSMenu?

    @objc func openSaved(_ sender: Any?) {
        guard let owner = currentController, owner.activeTab?.usesPersistentDataStore == true else { return }
        SavedLibrary.show(owner.profile)
    }

    @objc func openWatch(_ sender: Any?) {
        WatchCenter.shared.show(profile: currentController?.profile ?? Profile.main,
                                suggested: currentController?.activeTab?.currentURLString)
    }

    /// File → New Window In ▸ one item per profile; rebuilt when the brain
    /// pushes a changed list.
    func rebuildProfileMenu() {
        WatchCenter.shared.start()
        archivedTabsWindow.profilesDidChange()
        guard let profileMenu else { return }
        let entries: [[String: Any]] = Profile.all.map { profile in
            ["id": profile.id, "label": profile.label,
             "portrait": profile.avatar?.image as Any, "color": profile.color as Any]
        }
        NativeUIHost.shared.state.profileMenu?(profileMenu, entries)
    }

    @objc func showProfiles() {
        if admissionRequired { showAdmission(); return }
        let model = ProfileSettingsModel.shared
        guard model.confirmDiscardChanges() else { return }
        SettingsWindow.shared.show(select: "profiles")
        model.clearError()
        model.isPresentingCreate = true
    }

    /// ⌘W closes the TAB now; the window goes with the last one. When the
    /// key window is not a browser window (Settings, a panel), ⌘W closes
    /// THAT — not a tab in some browser window behind it.
    @objc func toggleKeepTab(_ sender: Any?) {
        guard let tab = currentController?.activeTab else { return }
        tab.setKept(!tab.isKept)
        SurfaceManager.shared.pulseDock()
    }

    @objc func closeTab(_ sender: Any?) {
        if CommandBar.shared.isKey { return }
        if let key = NSApp.keyWindow, !(key.windowController is BrowserWindowController),
           !(key is NSPanel) || key.styleMask.contains(.closable) {
            key.performClose(nil)
            return
        }
        guard let controller = currentController, let view = controller.activeTab else { return }
        guard !view.isKept else { SurfaceManager.shared.pulseDock(); return }
        controller.closeTab(view)
    }

    @objc func closeWindow(_ sender: Any?) {
        guard currentController?.tabs.contains(where: { $0.isKept }) != true else { SurfaceManager.shared.pulseDock(); return }
        currentController?.window?.close()
    }

    @objc func reloadPage(_ sender: Any?) {
        currentController?.activeTab?.reloadPage()
    }

    @objc func hardReloadPage(_ sender: Any?) {
        currentController?.activeTab?.reloadPage(fromOrigin: true)
    }

    @objc func browserPasswords(_ sender: Any?) {
        if let controller = currentController { BrowserSignIn.show(controller) }
    }

    @objc func printPage(_ sender: Any?) { currentController?.activeTab?.printPage() }

    @objc func saveResource(_ sender: Any?) {
        currentController?.activeTab?.saveResource(destination: .saveAs)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openSaved(_:)) { return currentController?.activeTab?.usesPersistentDataStore == true }
        if menuItem.action == #selector(toggleKeepTab(_:)) {
            let tab = currentController?.activeTab
            menuItem.title = tab?.isKept == true ? "Unkeep Tab" : "Keep Tab"
            return tab != nil
        }
        if menuItem.action == #selector(closeWindow(_:)) {
            return currentController?.tabs.contains(where: { $0.isKept }) != true
        }
        if menuItem.action == #selector(saveResource(_:)) { return currentController?.activeTab?.downloadableResource != nil }
        return true
    }

    @objc func copyCurrentURL(_ sender: Any?) {
        copyURL(from: currentController)
    }

    private func copyURL(from controller: BrowserWindowController?) {
        guard let url = controller?.activeTab?.currentURLString else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url, forType: .string)
    }

    @objc func askBowser(_ sender: Any?) { currentController?.showAsk() }
    @objc func findInPage(_ sender: Any?) { currentController?.showFindInPage() }
    @objc func findNextMatch(_ sender: Any?) { currentController?.findNext() }
    @objc func findPreviousMatch(_ sender: Any?) { currentController?.findNext(backwards: true) }
    @objc func lastFocusedTab(_ sender: Any?) { currentController?.activateLastFocusedTab() }
    @objc func previousTab(_ sender: Any?) { currentController?.activateAdjacentTab(offset: -1) }
    @objc func nextTabInOrder(_ sender: Any?) { currentController?.activateAdjacentTab(offset: 1) }

    @objc func togglePictureInPicture(_ sender: Any?) {
        guard let engine = currentController?.activeTab else { return }
        PictureInPicture.toggle(engine)
    }

    @objc func zoomIn(_ sender: Any?) { currentController?.activeTab?.zoom(direction: 1) }
    @objc func zoomOut(_ sender: Any?) { currentController?.activeTab?.zoom(direction: -1) }
    @objc func actualSize(_ sender: Any?) { currentController?.activeTab?.zoom(direction: 0) }

    @objc private func modMenuClick(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        ChromeSurface.emit(["op": "event", "event": "chrome_click", "id": id])
    }

    private var viewMenu: NSMenu?
    func rebuildModMenuItems() {
        guard let viewMenu else { return }
        let entries: [[String: Any]] = ChromeSurface.menus(for: currentController?.profile.id ?? "default").map {
            ["id": $0.id, "title": $0.title, "key": $0.key ?? "", "checked": $0.checked as Any]
        }
        NativeUIHost.shared.state.modMenu?(viewMenu, entries)
    }

    @objc func showAbout(_ sender: Any?) {
        let info = Bundle.main.infoDictionary ?? [:]
        let staging = info["BowserChannel"] as? String == "staging"
        let preserved = info["BowserPreservedProduction"] as? Bool == true
        let channel = staging ? "Staging" : "Production"
        let source: String
        if staging {
            source = "Updates: local development checkout"
        } else if preserved {
            source = "Updates: disabled (preserved production build)"
        } else if info["BowserUpdatePublicKey"] is String {
            source = "Updates: assets.bowser.app (stable)"
        } else {
            source = "Updates: unavailable for this build"
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let details = NSAttributedString(string: "Channel: \(channel)\n\(source)\n\n\(Bundle.main.bundlePath)",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                         .paragraphStyle: style])
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: info["CFBundleDisplayName"] as? String ?? "Bowser",
            .applicationVersion: info["CFBundleShortVersionString"] as? String ?? "Development",
            .version: info["CFBundleVersion"] as? String ?? "Unpackaged",
            .credits: details
        ])
    }

    @objc func openHistory(_ sender: Any?) {
        showHistory(in: currentController)
    }

    @objc func openArchivedTabs(_ sender: Any?) {
        guard !admissionRequired, SiteAppConfiguration.current == nil else { return }
        let profile = currentController?.profile ?? archivedTabsWindow.profile ?? Profile.main
        archivedTabsWindow.show(profile: profile) { [weak self] url, profile in
            guard let self else { throw CocoaError(.userCancelled) }
            try self.reopenArchivedTab(url, in: profile)
        }
    }

    func reopenArchivedTab(_ url: URL, in profile: Profile) throws {
        let key = TabArchiveStore.profileKey(profile)
        guard let current = Profile.all.first(where: { $0.id == profile.id && TabArchiveStore.profileKey($0) == key })
        else { throw CocoaError(.userCancelled) }
        let tab: EngineView
        if let host = BrowserWindowController.all.last(where: { $0.profile.id == profile.id && TabArchiveStore.profileKey($0.profile) == key }) {
            tab = host.openTab()
        } else {
            tab = openWindow(profile: current).activeTab
        }
        tab.load(urlString: url.absoluteString)
        revealTab(tab)
    }

    func openHistory(forProfile profile: String) {
        let candidates = BrowserWindowController.all.filter { $0.profile.id == profile }
        let owner = candidates.last { $0.tabs.contains { $0.currentURLString == EngineView.historyURL } } ?? candidates.last
        showHistory(in: owner, profile: profile)
    }

    func showRecall(in owner: BrowserWindowController, query: String = "") {
        showHistory(in: owner, profile: owner.profile.id, recalling: true, query: query)
    }

    private func showHistory(in owner: BrowserWindowController?, profile: String? = nil, recalling: Bool = false, query: String = "") {
        let tab: EngineView
        if let owner, let existing = owner.tabs.first(where: { $0.currentURLString == EngineView.historyURL }) {
            if let profile {
                existing.historyTab?.selectedProfile = profile
                existing.historyTab?.allProfiles = false
            }
            owner.activate(existing, focusPage: false)
            tab = existing
        } else if let owner {
            tab = owner.openTab()
            tab.load(urlString: EngineView.historyURL)
        } else {
            tab = openTab(url: EngineView.historyURL, profile: profile)
        }
        if let model = tab.historyTab, recalling || model.recalling != recalling {
            model.nearby = nil
            model.query = query
            model.siteFilter = ""
            model.dateFilter = "all"
            model.recalling = recalling
        }
        revealTab(tab)
        tab.focusHistorySearch()
    }

    func reopenHistoryPage(_ url: String, profile: String) {
        revealTab(openTab(url: url, profile: profile))
    }

    private func revealTab(_ tab: EngineView) {
        let window = BrowserWindowController.host(of: tab.webviewId)?.window
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        CommandBar.shared.hide()
    }

    @objc func openWelcome(_ sender: Any?) {
        if admissionRequired { showAdmission() }
    }
    @objc func openFirstModGuide(_ sender: Any?) {
        if admissionRequired { showAdmission(); return }
        let url = BowserAPI.guide.absoluteString
        let existing = BrowserWindowController.all.lazy.flatMap(\.tabs).first {
            $0.currentURLString?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == url
        }
        let tab = existing ?? openTab(url: url)
        if let controller = BrowserWindowController.host(of: tab.webviewId) {
            controller.window?.deminiaturize(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            controller.activate(tab)
        }
        CommandBar.shared.hide()
        NSApp.activate()
    }

    private func buildMenu() {
        if admissionRequired {
            let main = NSMenu(), app = NSMenu(), edit = NSMenu(title: "Edit")
            let appItem = NSMenuItem(); appItem.submenu = app; main.addItem(appItem)
            let welcome = NSMenuItem(title: "Welcome to Bowser…", action: #selector(openWelcome(_:)), keyEquivalent: "")
            welcome.target = self; app.addItem(welcome)
            app.addItem(.separator())
            app.addItem(withTitle: "Quit Bowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
                edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
                if action == "paste:" {
                    let pasteMatchingStyle = edit.addItem(withTitle: "Paste and Match Style", action: NSSelectorFromString("pasteAsPlainText:"), keyEquivalent: "v")
                    pasteMatchingStyle.keyEquivalentModifierMask = [.command, .option, .shift]
                }
            }
            let editItem = NSMenuItem(); editItem.submenu = edit; main.addItem(editItem)
            NSApp.mainMenu = main
            return
        }
        let state = NativeUIHost.shared.state
        state.changed = { [weak self] in self?.buildMenu() }
        let context = NativeMenuContext(target: self, siteHost: SiteAppConfiguration.current?.url.host,
            targets: ["permissions": SitePermissionsWindow.shared, "updates": AppUpdates.shared, "notifications": SiteAppNotifications.shared,
                      "modsmith": ModSmithWindow.shared, "siteCommands": SiteAppCommands.shared, "capture": CaptureMode.shared],
            siteActions: [SiteAppCommands.Action.back, .forward, .openInBowser, .createMod].map(\.rawValue))
        guard let menus = state.menus?(context) else { return }
        profileMenu = menus.profiles; viewMenu = menus.mods
        rebuildProfileMenu(); rebuildModMenuItems()
        if SiteAppConfiguration.current == nil, let menu = menus.main.items.first?.submenu {
            let notes = NSMenuItem(title: "What’s New in Bowser…", action: #selector(showChanges(_:)), keyEquivalent: "")
            notes.target = self
            menu.insertItem(notes, at: min(2, menu.items.count))
            let guide = NSMenuItem(title: "Your First Mod…", action: #selector(openFirstModGuide(_:)), keyEquivalent: "")
            guide.target = self; menu.insertItem(guide, at: min(3, menu.items.count))
        }
        NSApp.windowsMenu = menus.windows; NSApp.mainMenu = menus.main
    }
}
