import AppKit
import BowserSurfaceKit
import SwiftUI
import WebKit

/// Relays page messages (console.* taps and window.bowser.emit) to the brain.
/// Separate object so the user content controller never retains EngineView.
private final class PageRelay: NSObject, WKScriptMessageHandler {
    weak var view: EngineView?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let name = message.name
        let body = message.body
        let sender = message.webView
        MainActor.assumeIsolated {
            // Attribute by the message's own webView: when a popup shares
            // the opener's content controller, only ONE relay is registered
            // and it must credit whichever tab actually sent the message.
            guard let sender else { return }
            let engine: EngineView
            if let view, view.webView === sender, EngineView.live[view.webviewId] === view {
                engine = view
            } else if let sibling = EngineView.live.values.first(where: { $0.webView === sender }) {
                engine = sibling
            } else { return }
            let id = engine.webviewId
            switch name {
            case "bowserKeptNavigation":
                guard message.frameInfo.isMainFrame else { return }
                engine.keptPage.explain(in: engine, search: body as? String == "search")
            case "bowserHeaderInvalid":
                guard message.frameInfo.isMainFrame, let token = body as? String else { return }
                BrowserWindowController.host(of: id)?.headerFit.invalidated(token)
            case "bowserEdited":
                if let focus = body as? String, focus == "editor-in" || focus == "editor-out" {
                    engine.editorFocused = focus == "editor-in"
                    return
                }
                // Embedded editors can change their own state on a key or pointer
                // event without exposing a form value to the main document.
                engine.noteUserEdit(changedDocument: body as? String != "gesture" || !message.frameInfo.isMainFrame)
            case "bowserScriptsReady":
                guard message.frameInfo.isMainFrame,
                      let expected = body as? String, let url = message.frameInfo.request.url,
                      url.absoluteString == expected else { return }
                engine.dispatchModScripts(frame: message.frameInfo, url: url)
            case "bowserConsole":
                guard let dict = body as? [String: Any] else { return }
                BrainBridge.shared.send([
                    "op": "event", "event": "console", "webview": id,
                    "level": dict["level"] as? String ?? "log",
                    "message": dict["message"] as? String ?? "",
                ])
            case "bowserScriptFault":
                guard message.frameInfo.isMainFrame, let dict = body as? [String: Any],
                      let token = dict["token"] as? String else { return }
                engine.recordScriptFault(token: token)
            case "bowserPlayback":
                guard engine.usesPersistentDataStore, message.frameInfo.isMainFrame,
                      let data = body as? [String: Any], let name = data["kind"] as? String,
                      let kind = PlaybackTrace.Kind(rawValue: name),
                      kind.mediaEvent,
                      let total = data["total"] as? UInt32, let dropped = data["dropped"] as? UInt32
                else { return }
                PlaybackRecorder.shared.record(kind, tab: id, total: total, dropped: dropped)
            case "bowserMediaWarm":
                guard message.frameInfo.isMainFrame,
                      let dict = body as? [String: Any],
                      dict["runtime"] as? String == MediaRecovery.runtime,
                      !engine.didWarmMediaRecovery
                else { return }
                engine.didWarmMediaRecovery = true
                BrowserWindowController.host(of: id)?.warmTab(id: id, ms: 10_000)
            case "bowserNetwork":
                let origin = message.frameInfo.securityOrigin
                guard message.frameInfo.isMainFrame, origin.protocol == "https",
                      origin.port == 0 || origin.port == 443,
                      engine.usesPersistentDataStore, SiteAppConfiguration.current == nil,
                      let data = body as? [String: Any], let token = data["token"] as? String,
                      let watch = engine.watches[token], watch.host == origin.host.lowercased(),
                      engine.webView.url?.host?.lowercased() == watch.host else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - (engine.lastSignal[token] ?? -1) >= 0.08 else { return }
                engine.lastSignal[token] = now
                var event: [String: Any] = ["op": "mod_network", "webview": id, "profile": engine.profileId,
                    "host": watch.host, "owner": watch.owner, "id": watch.rule["id"]!]
                if let status = data["status"] as? Int { event["status"] = status }
                BrainBridge.shared.send(event)
            case "bowserEmit":
                // The page->brain duplex channel: whatever the page emits,
                // mods receive as {"event": "page", "payload": ...}.
                BrainBridge.shared.send(BrainBridge.pageEvent(body, webview: id))
            default:
                break
            }
        }
    }
}

/// The engine surface (ADR 0008): a WKWebView per tab. WebKit owns input,
/// rendering, and process isolation; this class owns identity, user content,
/// and event flow to the brain.
@MainActor
final class EngineView: NSView, WKNavigationDelegate, WKUIDelegate {
    private var navigationDiagnosticTrace = NavigationDiagnosticTrace()
    private var navigationDiagnosticWatchdog: Task<Void, Never>?
    var navigationStallDelay: Duration = .seconds(10)
    private var recoveryCandidate: (navigation: WKNavigation, request: URLRequest)?
    private var retryNavigation: (navigation: WKNavigation, original: UUID)?
    private var scriptExecutions: [String: ModScript] = [:]
    private(set) var pausedScripts: Set<String> = []

    fileprivate func recordScriptFault(token: String) {
        guard let script = scriptExecutions.removeValue(forKey: token) else { return }
        pausedScripts.insert(script.identity)
        BrainBridge.shared.send(["op": "event", "event": "mod_script_fault", "webview": webviewId,
                                 "mod": script.owner ?? "Page payload", "reason": "observer_loop"])
    }
    private let navigationNetwork = NavigationNetworkMonitor.shared
    private(set) static var live: [UInt64: EngineView] = [:]
    private static var nextId: UInt64 = 1

    var onTitleChange: ((String) -> Void)?
    var ask: AskSession?
    var onURLChange: ((String) -> Void)?
    var onNavigationChange: (() -> Void)?
    var onThemeColor: ((NSColor?) -> Void)?

    private(set) var webviewId: UInt64 = 0
    var onFaviconChange: (() -> Void)?
    private(set) var faviconPath: String?
    private var pendingPageMetadata: Task<Void, Never>?
    private var faviconGeneration = UUID()
    private var iconCandidates: [[String: Any]] = []
    private(set) var faviconICNSPath: String?
    /// Last sampled page tint. Cached because a tab can be mounted long
    /// after it loaded, and the chrome has to catch up on the spot.
    private(set) var themeColor: NSColor?
    private(set) var webView: WKWebView
    private let userContentController: WKUserContentController
    let usesPersistentDataStore: Bool
    private let dataStoreIdentifier: UUID?
    private let historyController: HistoryController
    private(set) var historyNavigationCommitted = false
    static let historyURL = "bowser://history"
    private var historyPage: NSView?
    private(set) var historyTab: HistoryTabModel?
    private weak var historyScreenContext: BrowserScreenContext?
    var isHistoryPage: Bool { historyPage != nil }

    func focusHistorySearch() {
        historyScreenContext?.focusSearchRequests.send()
    }

    private let pageRelay = PageRelay()
    fileprivate var didWarmMediaRecovery = false
    private var urlObservation: NSKeyValueObservation?
    private var appearanceObservation: NSKeyValueObservation?
    private var mediaObservations: [NSKeyValueObservation] = []
    private var audioObservation: TabAudioObservation?
    private var titleObservation: NSKeyValueObservation?
    private var loadingCover: PageLoadingView?
    private(set) var hasRenderedContent = false
    private let recordsNavigationTimings = ProcessInfo.processInfo.environment["BOWSER_PERF"] == "1"
    private var performanceNavigationStart: TimeInterval?
    @objc private(set) var navigationTimings: NSDictionary?

    private func startNavigationTiming() {
        guard recordsNavigationTimings else { return }
        performanceNavigationStart = ProcessInfo.processInfo.systemUptime
        navigationTimings = [:]
    }

    private func markNavigationTiming(_ stage: String) {
        guard let start = performanceNavigationStart else { return }
        var values = navigationTimings as? [String: Double] ?? [:]
        if values[stage] == nil {
            values[stage] = (ProcessInfo.processInfo.systemUptime - start) * 1000
            navigationTimings = values as NSDictionary
        }
    }

    private(set) var observesRenderingProgress = false
    var isShowingLoadingCover: Bool { loadingCover != nil }
    fileprivate var watches = [String: NetworkWatch]()
    fileprivate var lastSignal = [String: TimeInterval]()
    private var currentScripts: [ModScript] = []
    private var currentStyles: [String] = []

    // The brain's last-pushed user content. set_user_content only reaches
    // webviews alive at push time — a tab opened later was born UNMODDED
    // (no site payloads, no mod scripts) until the next push
    // (bowser-browser-1af). New views seed from here instead.
    private(set) static var sharedScripts: [ModScript] = []
    private(set) static var sharedStyles: [String] = []
    private static var profileScripts: [String: [ModScript]] = [:]
    private static var profileStyles: [String: [String]] = [:]
    static func content(for profile: String) -> (scripts: [ModScript], styles: [String]) {
        (sharedScripts + (profileScripts[profile] ?? []), sharedStyles + (profileStyles[profile] ?? []))
    }

    /// Same nil/[] semantics as applyUserContent: nil leaves that kind
    /// untouched, [] clears it.
    static func rememberUserContent(scripts: [ModScript]?, styles: [String]?, profile: String? = nil) {
        if let profile {
            if let scripts { profileScripts[profile] = scripts }
            if let styles { profileStyles[profile] = styles }
            return
        }
        if let scripts { sharedScripts = scripts }
        if let styles { sharedStyles = styles }
    }

    static let consoleHook = """
    (function () {
      ["log", "warn", "error", "info"].forEach(function (level) {
        var original = console[level];
        console[level] = function () {
          try {
            window.webkit.messageHandlers.bowserConsole.postMessage({
              level: level,
              message: Array.prototype.map.call(arguments, String).join(" ")
            });
          } catch (e) {}
          return original.apply(console, arguments);
        };
      });
      window.bowser = {
        emit: function (payload) {
          return window.webkit.messageHandlers.bowserEmit.postMessage(payload);
        }
      };
    })();
    """

    /// AppKit reserves the native toolbar above the content view; WebKit needs no extra inset.
    static let pageTopInset: CGFloat = 0

    /// Invoke an ObjC setter taking a primitive (no KVC, no NSInvocation).
    private static func callPrivateSetter(_ target: NSObject, _ name: String, bool value: Bool) {
        let sel = Selector((name))
        guard target.responds(to: sel), let imp = target.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Fn.self)(target, sel, ObjCBool(value))
    }

    override func layout() {
        super.layout()
        historyPage?.frame = bounds
        // Element fullscreen reparents the web view into WebKit's own window.
        // Only size it while this container owns it; otherwise a background
        // layout pass overwrites the fullscreen viewport with the inline size.
        guard webView.superview === self, webView.frame != bounds else { return }
        webView.frame = bounds
    }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, configuration: nil)
    }

    /// Popups (target=_blank) must be created with the configuration WebKit
    /// hands us in createWebViewWith — hence the injectable configuration.
    /// Which profile this webview belongs to (its window's). Popups arrive
    /// with WebKit's configuration — the opener's store — and their window
    /// is the opener's, so the id still matches the store.
    let profileId: String

    // WebKit still performs synchronous pool initialization for a fresh
    // configuration. Ordinary tabs can reuse this bookkeeping object; their
    // separate website data stores continue to own cookies and local storage.
    private static let tabProcessPool = WKProcessPool()

    init(frame frameRect: NSRect, configuration external: WKWebViewConfiguration?, profile: Profile = .defaultProfile,
         reuseProcessPool: Bool = false, historyController: HistoryController = .shared) {
        profileId = profile.id
        self.historyController = historyController
        let configuration = external ?? {
            let c = WKWebViewConfiguration()
            // The profile's own cookies/logins/storage (default profile =
            // the default store, so pre-profile logins stay put).
            c.websiteDataStore = profile.dataStore
            return c
        }()
        if external == nil || reuseProcessPool { configuration.processPool = Self.tabProcessPool }
        // Media resume after a respawn needs programmatic play().
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // WKWebView disables HTML element fullscreen by default; Safari
        // enables it. Without this, a video's fullscreen button does nothing
        // (bowser-browser-cgt). Public API on macOS 12.3+.
        configuration.preferences.isElementFullscreenEnabled = true
        // macOS exposes PiP through WebKit's preferences SPI (not the iOS
        // configuration property). Guard the selector and avoid unsafe KVC.
        Self.callPrivateSetter(configuration.preferences, "_setAllowsPictureInPictureMediaPlayback:", bool: true)
        userContentController = configuration.userContentController
        usesPersistentDataStore = configuration.websiteDataStore.isPersistent
        dataStoreIdentifier = configuration.websiteDataStore.identifier
        webView = WKWebView(frame: .zero, configuration: configuration)

        super.init(frame: frameRect)

        webviewId = Self.nextId
        Self.nextId += 1
        Self.live[webviewId] = self
        recordPlayback(.open)

        pageRelay.view = self
        registerRelay()
        (currentScripts, currentStyles) = Self.content(for: profileId)
        rebuildUserScripts()
        bindWebView()
    }

    private func recordPlayback(_ kind: PlaybackTrace.Kind) {
        if usesPersistentDataStore { PlaybackRecorder.shared.record(kind, tab: webviewId) }
    }

    private func bindWebView() {
        audioObservation = TabAudioObservation(webView, id: webviewId)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // Full Safari impersonation: WKWebView's default UA lacks the
        // "Version/x Safari/x" suffix and sites like YouTube Music sniff it.
        webView.customUserAgent = SafariUserAgent.current
        // Chrome follows the page's theme color, but web content must follow
        // the application appearance. Otherwise moving into WebKit's fullscreen
        // window changes prefers-color-scheme and can tear down a site's player.
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak webView] application, _ in
            MainActor.assumeIsolated { webView?.appearance = application.effectiveAppearance }
        }
        webView.frame = bounds
        addSubview(webView)
        hasRenderedContent = false
        showLoadingCover(loading: false)
        // WebKit's first visually nonempty layout is earlier than didFinish:
        // a slow image must not hide an otherwise usable page. Guard this SPI
        // and use didFinish as the fallback; never call primitive setters via KVC.
        let selector = NSSelectorFromString("_setObservedRenderingProgressEvents:")
        if webView.responds(to: selector), let implementation = webView.method(for: selector) {
            typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
            unsafeBitCast(implementation, to: Setter.self)(webView, selector, 1 << 1)
            observesRenderingProgress = true
        }

        urlObservation = webView.observe(\.url) { [weak self] view, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHistoryPage, self.pendingRestoreURL == nil, let url = self.failedNavigationURL ?? view.url?.absoluteString else { return }
                self.historyController.urlChanged(self)
                self.onURLChange?(url)
                BrainBridge.shared.send([
                    "op": "event", "event": "url_changed",
                    "webview": self.webviewId, "url": url,
                ])
            }
        }
        let navigationKeys = [\WKWebView.isLoading, \.canGoBack, \.canGoForward]
        mediaObservations = navigationKeys.map { key in
            webView.observe(key) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.onNavigationChange?() }
            }
        } + [webView.observe(\.cameraCaptureState) { [weak self] _, _ in
            Task { @MainActor in if let self { BrowserWindowController.host(of: self.webviewId)?.syncModButtons() }; self?.historyController.refresh() }
        }, webView.observe(\.microphoneCaptureState) { [weak self] _, _ in
            Task { @MainActor in if let self { BrowserWindowController.host(of: self.webviewId)?.syncModButtons() }; self?.historyController.refresh() }
        }]
        titleObservation = webView.observe(\.title) { [weak self] view, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHistoryPage, self.pendingRestoreURL == nil else { return }
                self.historyController.recordVisit(self)
                let title = view.title ?? ""
                SiteAppBadge.shared.updateTitle(title, id: self.webviewId, url: view.url)
                self.onTitleChange?(title)
                BrainBridge.shared.send([
                    "op": "event", "event": "title_changed",
                    "webview": self.webviewId, "title": title,
                ])
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private let externalNavigation = ExternalNavigationConsent()

    private(set) var pendingRestoreURL: String?
    fileprivate(set) var editorFocused = false
    var closedInteraction: Any? {
        if let sleepingInteractionState { return sleepingInteractionState }
        guard !isHistoryPage, pendingRestoreURL == nil, failedNavigationURL == nil,
              webView.backForwardList.currentItem != nil else { return nil }
        return webView.interactionState
    }
    private var sleepingInteractionState: Any?
    private var sleepingTitle: String?
    private(set) var lastVisibleAt = Date()
    private(set) var hasUnsavedInteraction = false
    private var hasDocumentEdit = false

    // WebKit owns the beforeunload decision. A deferred approval comes
    // back through webViewDidClose, which must not request it a second time.
    func canCloseImmediately() -> Bool {
        guard hasDocumentEdit, !isSleeping else { return true }
        let selector = NSSelectorFromString("_tryClose")
        guard webView.responds(to: selector), let implementation = webView.method(for: selector) else { return true }
        typealias TryClose = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(implementation, to: TryClose.self)(webView, selector)
    }
    private var wasMounted = false
    var warmingInBackground = false
    var pendingPreviewOpenerID: UInt64?
    private var hasSubmittedForm = false
    var isSleeping: Bool { sleepingInteractionState != nil }
    var currentTitle: String { isHistoryPage ? "History" : sleepingTitle ?? webView.title ?? "" }
    private var requestedURL: String?
    private var pendingDownloadableResource: ResourceDownload?
    private var resourceNavigation = UUID()
    private var uncommittedPopup = false
    private weak var popupOpener: EngineView?
    private(set) var downloadableResource: ResourceDownload? {
        didSet {
            if (oldValue == nil) != (downloadableResource == nil) {
                BrowserWindowController.host(of: webviewId)?.syncModButtons()
            }
        }
    }
    func saveResource(destination: NativeDownloads.Destination = .downloads) {
        guard let downloadableResource else { return }
        NativeDownloads.shared.startResource(downloadableResource, in: webView, tab: webviewId,
                                        profile: profileId, destination: destination)
    }
    private var failedNavigationURL: String?
    var currentURLString: String? { isHistoryPage ? Self.historyURL : pendingRestoreURL ?? failedNavigationURL ?? webView.url?.absoluteString ?? requestedURL }

    /// Restored background pages keep their identity without starting a load.
    /// Mounting in a window (selection, split pane, or explicit warming) resumes it.
    func restore(urlString: String) {
        guard window == nil else { load(urlString: urlString); return }
        pendingRestoreURL = urlString
        showCachedFavicon(for: URL(string: urlString))
        onURLChange?(urlString)
        BrainBridge.shared.send(["op": "event", "event": "url_changed",
                                 "webview": webviewId, "url": urlString])
        let title = URL(string: urlString)?.host ?? urlString
        onTitleChange?(title)
        BrainBridge.shared.send(["op": "event", "event": "title_changed",
                                 "webview": webviewId, "title": title])
    }

    override func keyDown(with event: NSEvent) {
        // WebKit can insert text in a JS editor yet return the key as unhandled.
        // Its async replay then bubbles here and NSWindow would beep. This is
        // only the fallback AFTER WebKit; never resend it or intercept input.
        if let responder = window?.firstResponder as? NSView,
           responder === webView || responder.isDescendant(of: webView),
           event.modifierFlags.intersection([.command, .control]).isEmpty,
           let text = event.characters, !text.isEmpty,
           text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }) {
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if !warmingInBackground { lastVisibleAt = Date() }
            wasMounted = true
            _ = resumePageIfNeeded()
        } else {
            if wasMounted && !warmingInBackground {
                lastVisibleAt = Date()
                BrainBridge.shared.send(["op": "event", "event": "tab_inactive", "webview": webviewId,
                                         "last_active_at": Int(lastVisibleAt.timeIntervalSince1970)])
            }
            wasMounted = false
            warmingInBackground = false
            dismissTabPreview()
        }
    }

    func markSelected() {
        warmingInBackground = false
        lastVisibleAt = Date()
    }

    func restoreLastActiveAt(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        lastVisibleAt = min(Date(), Date(timeIntervalSince1970: seconds))
    }

    @discardableResult func resumePageIfNeeded() -> Bool {
        if let interaction = sleepingInteractionState {
            startNavigationTiming()
            showTabPreview()
            recordPlayback(.wake)
            sleepingInteractionState = nil
            sleepingTitle = nil
            pendingRestoreURL = nil
            markNavigationTiming("request_call_ms")
            webView.interactionState = interaction
            markNavigationTiming("request_return_ms")
            return true
        } else if let url = pendingRestoreURL {
            load(urlString: url)
            return true
        }
        return false
    }

    func reloadPage(fromOrigin: Bool = false) {
        if isHistoryPage { historyTab?.search(); return }
        if let url = failedNavigationURL { load(urlString: url, fromOrigin: fromOrigin); return }
        if fromOrigin, sleepingInteractionState == nil, let url = pendingRestoreURL {
            load(urlString: url, fromOrigin: true)
            return
        }
        if resumePageIfNeeded() { return }
        // Stopping the very first response leaves WebKit with no history item
        // to reload. Retry the intended address unless it was a form submission.
        if webView.url == nil, webView.backForwardList.currentItem == nil,
           !hasSubmittedForm, let requestedURL {
            load(urlString: requestedURL, fromOrigin: fromOrigin)
        } else if fromOrigin {
            webView.reloadFromOrigin()
        } else {
            webView.reload()
        }
    }

    var inspectionUnavailableReason: String? {
        pendingRestoreURL == nil ? nil : "tab_unloaded: activate the tab and wait for load_status 2 before inspecting it"
    }

    private var tabPreview: ResurrectOverlayView?
    var isShowingTabPreview: Bool { tabPreview != nil }

    /// Reuse the startup capture; only compressed bytes remain for inactive tabs.
    func capturePreview() {
        guard pendingRestoreURL == nil, tabPreview == nil, !webView.isLoading,
              webView.cameraCaptureState == .none, webView.microphoneCaptureState == .none,
              let url = currentURLString else { return }
        ResurrectFrame.capture(webView) { [weak self] data in
            guard let self, Self.live[self.webviewId] === self,
                  self.currentURLString == url else { return }
            TabPreviewCache.shared.store(data, for: self.webviewId, url: url)
        }
    }

    private func showTabPreview() {
        guard window != nil, let url = currentURLString,
              let data = TabPreviewCache.shared.data(for: webviewId, url: url),
              let image = NSImage(data: data) else { return }
        dismissTabPreview()
        let overlay = ResurrectOverlayView(frame: bounds)
        overlay.image = image
        overlay.imageScaling = .scaleProportionallyUpOrDown
        overlay.imageAlignment = .alignTopLeft
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        overlay.onDismiss = { [weak self] in self?.dismissTabPreview() }
        addSubview(overlay, positioned: .above, relativeTo: webView)
        tabPreview = overlay
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak overlay] in
            guard let self, let overlay, self.tabPreview === overlay else { return }
            self.dismissTabPreview()
        }
    }

    private func dismissTabPreview() {
        tabPreview?.removeFromSuperview()
        tabPreview = nil
    }

    private func showLoadingCover(loading: Bool = true) {
        if loadingCover == nil {
            let cover = PageLoadingView(frame: bounds)
            cover.autoresizingMask = [.width, .height]
            addSubview(cover, positioned: .above, relativeTo: webView)
            loadingCover = cover
        }
        loadingCover?.loading = loading
    }

    @objc(_webView:renderingProgressDidChange:)
    func renderingProgress(_ sender: WKWebView, didChange events: UInt) {
        guard sender === webView, events & (1 << 1) != 0, sender.url != nil else { return }
        if failedNavigationURL == nil, historyNavigationCommitted, navigationDiagnosticTrace.painted() {
            recordNavigationDiagnostic("first_paint")
        }
        markNavigationTiming("rendering_callback_ms")
        revealPageContent()
    }

    private func revealPageContent() {
        markNavigationTiming("reveal_ms")
        hasRenderedContent = true
        loadingCover?.removeFromSuperview()
        loadingCover = nil
        dismissTabPreview()
        BrowserWindowController.host(of: webviewId)?.engineDidPaint(self)
    }

    func noteUserEdit(changedDocument: Bool = true) {
        hasUnsavedInteraction = true
        if changedDocument { hasDocumentEdit = true }
    }

    private var canReleaseInBackground: Bool {
        guard !FreeformPiP.owns(self), !isHistoryPage, SiteAppConfiguration.current == nil, window == nil,
              !hasSubmittedForm,
              !webView.isLoading, webView.cameraCaptureState == .none,
              webView.microphoneCaptureState == .none,
              !NativeDownloads.shared.snapshot.contains(where: { $0["tab"] as? UInt64 == webviewId }),
              !Self.live.values.contains(where: {
                  $0 !== self && $0.userContentController === userContentController
              }) else { return false }
        return true
    }

    private var canSleep: Bool {
        guard !isSleeping, pendingRestoreURL == nil, !hasUnsavedInteraction,
              let url = webView.url, TabMemory.allowsURL(url) else { return false }
        return canReleaseInBackground
    }

    let keptPage = KeptPage()
    var isKept: Bool { SurfaceServices.shared.keptTabs.contains(webviewId) }

    private(set) var keepID = UUID().uuidString

    func restoreKeep(from message: [String: Any]) {
        guard message["kept"] as? Bool == true, !isKept else { return }
        if let id = message["keep_id"] as? String, !id.isEmpty { keepID = id }
        // The backend host also needs the restored identity in its replay snapshot.
        setKept(true)
    }

    func setKept(_ kept: Bool, restoring: Bool = false) {
        guard Self.live[webviewId] === self, kept != isKept else { return }
        if kept { SurfaceServices.shared.keptTabs.insert(webviewId) }
        else { SurfaceServices.shared.keptTabs.remove(webviewId) }
        if !kept || webView.url != nil { keptPage.update(webView, kept: kept) }
        if !restoring {
            BrainBridge.shared.send(["op": "event", "event": "tab_kept", "webview": webviewId, "kept": kept, "keep_id": keepID])
        }
    }

    func belongsToPersistentStore(of profile: Profile) -> Bool {
        let expectedStore = profile.id == "default" ? nil : Profile.storeUUID(id: profile.id, uuid: profile.uuid)
        return profile.id == profileId && usesPersistentDataStore && dataStoreIdentifier == expectedStore
    }

    func archiveURL(for profile: Profile) -> URL? {
        guard !isKept, belongsToPersistentStore(of: profile),
              !hasDocumentEdit, canReleaseInBackground,
              let raw = currentURLString, let url = URL(string: raw),
              TabArchiveStore.canReopen(url) else { return nil }
        return url
    }

    /// Release only pages whose current native and document state is safe to reload.
    func sleepIfSafe() async -> Bool {
        guard canSleep else { return false }
        let original = webView
        let url = original.url
        guard await TabMemory.pageIsSafe(original),
              canSleep, webView === original, original.url == url,
              let interaction = original.interactionState else { return false }
        recordPlayback(.sleep)
        sleepingInteractionState = interaction
        sleepingTitle = original.title
        pendingRestoreURL = currentURLString
        requestedURL = currentURLString
        let configuration = original.configuration
        let zoom = original.pageZoom
        // Retire document-bound work before the replacement view can receive it.
        pendingPageMetadata?.cancel()
        faviconGeneration = UUID()
        resourceNavigation = UUID()
        audioObservation?.invalidate()
        urlObservation = nil; titleObservation = nil; mediaObservations = []
        original.navigationDelegate = nil; original.uiDelegate = nil
        original.stopLoading()
        original.removeFromSuperview()
        // The copied configuration retains the tab's content controller, including
        // its message handlers and any user content targeted to this tab.
        webView = WKWebView(frame: bounds, configuration: configuration)
        bindWebView()
        webView.pageZoom = zoom
        return true
    }

    // MARK: Commands

    static func localFileURL(_ input: String) -> URL? {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private var typedNavigation: (navigation: WKNavigation, host: String)?
    /// A GET alone isn't proof of safety. Only replay plain site roots and
    /// canonical searches produced by a supported search engine.
    static func canRetryStall(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if url.query == nil { return url.path.isEmpty || url.path == "/" }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 1, let query = items.first?.value else { return false }
        return SearchEngine.allCases.contains { $0.searchURL(query) == url.absoluteString }
    }

    private static func matchesStallRequest(_ action: URL?, _ original: URL?) -> Bool {
        guard let action, let original else { return false }
        // WebKit adds a trailing slash to bare origins in the policy callback.
        return action == original || (original.path.isEmpty && original.query == nil &&
            action.absoluteString == original.absoluteString + "/")
    }

    func load(urlString: String, fromAddressField: Bool = false, fromOrigin: Bool = false) {
        if isKept, let current = currentURLString, current != "about:blank", current != urlString {
            keptPage.explain(in: self)
            return
        }
        navigationDiagnosticWatchdog?.cancel()
        recoveryCandidate = nil
        retryNavigation = nil
        typedNavigation = nil
        startNavigationTiming()
        dismissTabPreview()
        TabPreviewCache.shared.remove(webviewId)
        guard let url = Self.localFileURL(urlString) ?? URL(string: urlString) else { return }
        FreeformPiP.end(for: self)
        historyNavigationCommitted = false
        if sleepingInteractionState != nil { recordPlayback(.wake) }
        sleepingInteractionState = nil
        sleepingTitle = nil
        pendingRestoreURL = nil
        requestedURL = url.absoluteString
        if url.absoluteString == Self.historyURL {
            webView.stopLoading(); webView.isHidden = true
            if historyPage == nil {
                let model = HistoryTabModel(source: historyController, profile: profileId)
                historyTab = model
                let screen = LiveBrowserScreen(kind: "history", model: model) { [weak self] context in
                    self?.historyScreenContext = context
                }
                let page = NSHostingView(rootView: screen)
                page.sizingOptions = []; page.frame = bounds; page.autoresizingMask = [.width, .height]
                historyPage = page; addSubview(page)
            }
            loadingCover?.removeFromSuperview(); loadingCover = nil; failedNavigationURL = nil
            hasRenderedContent = true
            onURLChange?(Self.historyURL); onTitleChange?("History")
            BrainBridge.shared.send(["op":"event", "event":"url_changed", "webview":webviewId, "url":Self.historyURL])
            BrainBridge.shared.send(["op":"event", "event":"title_changed", "webview":webviewId, "title":"History"])
            BrainBridge.shared.send(["op":"event", "event":"load_status", "webview":webviewId, "status":2])
            historyTab?.search()
            BrowserWindowController.host(of: webviewId)?.engineDidPaint(self)
            return
        }
        historyPage?.removeFromSuperview(); historyPage = nil; historyTab = nil; webView.isHidden = false
        if !hasRenderedContent { showLoadingCover() }
        failedNavigationURL = nil
        showCachedFavicon(for: url)
        // file:// needs explicit read access to the containing directory or
        // WebKit sandboxes sibling resources — a local page's <video>, css,
        // and images silently fail to load (bowser-browser-vus). Grant the
        // whole directory so a self-contained local page works like it does
        // in Safari.
        markNavigationTiming("request_call_ms")
        if url.isFileURL {
            // Read access is granted to the file's DIRECTORY, computed from
            // the bare path so a #fragment (reveal.js slide anchors etc.)
            // can't corrupt the directory resolution.
            let dir = URL(fileURLWithPath: url.path).deletingLastPathComponent()
            webView.loadFileURL(url, allowingReadAccessTo: dir)
        } else {
            let request = URLRequest(url: url, cachePolicy: fromOrigin ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy)
            let navigation = webView.load(request)
            if fromAddressField, let navigation, Self.canRetryStall(request) {
                recoveryCandidate = (navigation, request)
            }
            if fromAddressField, let navigation, url.scheme == "https", url.port == nil,
               url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
               url.path.isEmpty || url.path == "/", let host = url.host?.lowercased() {
                typedNavigation = (navigation, host)
            }
        }
        markNavigationTiming("request_return_ms")
    }

    @objc func goBack(_ sender: Any?) {
        guard !isKept else { return keptPage.explain(in: self) }
        webView.goBack()
    }
    @objc func goForward(_ sender: Any?) {
        guard !isKept else { return keptPage.explain(in: self) }
        webView.goForward()
    }

    /// One zoom step (View menu / ⌘+ ⌘− ⌘0): 0.1 per step, clamped to
    /// 0.5–3.0; direction 0 resets to Actual Size.
    static func steppedZoom(_ current: Double, direction: Int) -> Double {
        guard direction != 0 else { return 1.0 }
        let next = ((current + Double(direction) * 0.1) * 10).rounded() / 10
        return min(max(next, 0.5), 3.0)
    }

    func zoom(direction: Int) {
        webView.pageZoom = Self.steppedZoom(Double(webView.pageZoom), direction: direction)
        if let owner = BrowserWindowController.host(of: webviewId), owner.activeTab === self {
            owner.headerFit.refresh()
        }
    }

    /// nil = leave that kind untouched; [] = clear. Applies on reload.
    func applyUserContent(scripts: [ModScript]?, styles: [String]?, reload: Bool) {
        let changed = (scripts != nil && scripts != currentScripts) || (styles != nil && styles != currentStyles)
        if let scripts { currentScripts = scripts }
        if let styles { currentStyles = styles }
        rebuildUserScripts()
        if reload && changed && pendingRestoreURL == nil { webView.reload() }
    }

    fileprivate func dispatchModScripts(frame: WKFrameInfo, url: URL) {
        // Verify the WebKit-supplied security origin as well as the request URL.
        let origin = frame.securityOrigin
        guard origin.host.lowercased() == (url.host?.lowercased() ?? ""), origin.protocol == url.scheme else { return }
        scriptExecutions.removeAll()
        pausedScripts.removeAll()
        for script in currentScripts where script.network == nil && script.matches(url) {
            guard let code = ModScript.guardedSource(script.source) else { continue }
            let token = UUID().uuidString
            scriptExecutions[token] = script
            webView.callAsyncJavaScript(code,
                arguments: ["expectedURL": url.absoluteString, "scriptKey": script.identity, "scriptToken": token],
                in: frame, in: script.contentWorld) { _ in }
        }
    }

    static let mediaResumeWindowSeconds = 120
    static let mediaHook = MediaRecovery.script

    private func rebuildUserScripts() {
        let controller = userContentController
        controller.removeAllUserScripts()
        watches.removeAll()
        lastSignal.removeAll()
        if usesPersistentDataStore, SiteAppConfiguration.current == nil {
            let subscriptions = currentScripts.compactMap(\.network)
            for watch in subscriptions { watches[watch.token] = watch }
            if let source = NetworkWatch.source(subscriptions) {
                controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
        }
        if usesPersistentDataStore {
            controller.addUserScript(WKUserScript(source: PlaybackMonitor.script,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        controller.addUserScript(WKUserScript(source: TabMemory.editTrackingScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        if SiteAppConfiguration.current != nil {
            controller.addUserScript(WKUserScript(source: SiteAppBadge.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            controller.addUserScript(WKUserScript(source: SiteAppNotifications.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        controller.addUserScript(WKUserScript(
            source: Self.consoleHook,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        controller.addUserScript(WKUserScript(
            source: Self.mediaHook,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        for css in currentStyles {
            guard let encoded = try? JSONSerialization.data(withJSONObject: [css]),
                  let literal = String(data: encoded, encoding: .utf8)
            else { continue }
            let injector = """
            (function () {
              var s = document.createElement("style");
              s.textContent = \(literal)[0];
              (document.head || document.documentElement).appendChild(s);
            })();
            """
            controller.addUserScript(WKUserScript(
                source: injector, injectionTime: .atDocumentEnd, forMainFrameOnly: true
            ))
        }
        // Only the dispatcher is registered with WebKit. Site source remains
        // native until the loaded frame's origin has been checked.
        controller.addUserScript(WKUserScript(source: ModScript.ready,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: ModScript.dispatchWorld))
        controller.addUserScript(WKUserScript(source: Self.consoleHook,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: ModScript.isolatedWorld))
    }

    /// ITP partitions third-party iframe cookies, so embedded players
    /// (a YouTube embed on a third-party site) can't see the owner's login and
    /// demand sign-in (bowser-browser-yll). One owner, one machine: switch
    /// tracking prevention off on the shared store. SPI via KVC
    /// (_setResourceLoadStatisticsEnabled:), guarded so an OS that drops it
    /// degrades to a no-op instead of crashing. Returns whether it took.
    @discardableResult
    static func disableTrackingPrevention(on store: WKWebsiteDataStore = .default()) -> Bool {
        guard store.responds(to: NSSelectorFromString("_setResourceLoadStatisticsEnabled:")) else {
            NSLog("Bowser: ITP SPI missing — third-party embeds may demand sign-in")
            return false
        }
        store.setValue(false, forKey: "resourceLoadStatisticsEnabled")
        return true
    }

    /// Popups arrive with the OPENER's configuration — its controller
    /// already has these handlers, and a duplicate add() throws an uncaught
    /// NSException: every target=_blank link click aborted the app
    /// (bowser-browser-pi1). Remove-before-add is idempotent, and PageRelay
    /// attributes by message.webView so a shared controller still credits
    /// the right tab.
    private func registerRelay() {
        let controller = userContentController
        historyController.attach(self)
        for world in [WKContentWorld.page, ModScript.isolatedWorld] {
            controller.removeScriptMessageHandler(forName: "bowserScriptFault", contentWorld: world)
            controller.add(pageRelay, contentWorld: world, name: "bowserScriptFault")
        }
        controller.removeScriptMessageHandler(forName: "bowserHeaderInvalid", contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: "bowserEdited", contentWorld: .defaultClient)
        controller.add(pageRelay, contentWorld: .defaultClient, name: "bowserHeaderInvalid")
        controller.add(pageRelay, contentWorld: .defaultClient, name: "bowserEdited")
        controller.removeScriptMessageHandler(forName: "bowserKeptNavigation")
        controller.add(pageRelay, name: "bowserKeptNavigation")
        controller.removeScriptMessageHandler(forName: "bowserConsole")
        controller.removeScriptMessageHandler(forName: "bowserNetwork")
        controller.removeScriptMessageHandler(forName: "bowserEmit")
        controller.removeScriptMessageHandler(forName: "bowserMediaWarm")
        controller.removeScriptMessageHandler(forName: "bowserPlayback", contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: "bowserScriptsReady", contentWorld: ModScript.dispatchWorld)
        controller.removeScriptMessageHandler(forName: "bowserConsole", contentWorld: ModScript.isolatedWorld)
        controller.removeScriptMessageHandler(forName: "bowserEmit", contentWorld: ModScript.isolatedWorld)
        controller.add(pageRelay, name: "bowserConsole")
        controller.add(pageRelay, name: "bowserNetwork")
        controller.add(pageRelay, name: "bowserEmit")
        controller.add(pageRelay, name: "bowserMediaWarm")
        if usesPersistentDataStore { controller.add(pageRelay, contentWorld: .defaultClient, name: "bowserPlayback") }
        controller.add(pageRelay, contentWorld: ModScript.dispatchWorld, name: "bowserScriptsReady")
        controller.add(pageRelay, contentWorld: ModScript.isolatedWorld, name: "bowserConsole")
        controller.add(pageRelay, contentWorld: ModScript.isolatedWorld, name: "bowserEmit")
        if SiteAppConfiguration.current != nil {
            controller.removeScriptMessageHandler(forName: "bowserBadge", contentWorld: .page)
            controller.addScriptMessageHandler(SiteAppBadge.shared, contentWorld: .page, name: "bowserBadge")
            controller.removeScriptMessageHandler(forName: "bowserNotifications", contentWorld: .page)
            controller.addScriptMessageHandler(SiteAppNotifications.shared, contentWorld: .page, name: "bowserNotifications")
        }
    }

    func tearDown(archived: Bool = false) {
        FreeformPiP.end(for: self)
        recordPlayback(.close)
        pendingPageMetadata?.cancel()
        faviconGeneration = UUID()
        audioObservation?.invalidate()
        audioObservation = nil
        navigationDiagnosticWatchdog?.cancel()
        recoveryCandidate = nil
        retryNavigation = nil
        let controller = userContentController
        for world in [WKContentWorld.page, ModScript.isolatedWorld] {
            controller.removeScriptMessageHandler(forName: "bowserScriptFault", contentWorld: world)
        }
        loadingCover?.removeFromSuperview()
        loadingCover = nil
        dismissTabPreview()
        TabPreviewCache.shared.remove(webviewId)
        cancelWebsiteDialog?()
        stopMediaCapture()
        SiteAppBadge.shared.clear(id: webviewId)
        ask?.stopLocal()
        ask = nil
        keptPage.dismiss()
        if isKept { SurfaceServices.shared.keptTabs.remove(webviewId) }
        EngineView.live.removeValue(forKey: webviewId)
        historyController.forget(self)
        historyPage?.removeFromSuperview(); historyPage = nil; historyTab = nil
        var closed: [String: Any] = ["op": "event", "event": "webview_closed", "webview": webviewId]
        if archived { closed["archived"] = true }
        BrainBridge.shared.send(closed)
        urlObservation = nil
        appearanceObservation = nil
        titleObservation = nil
        mediaObservations = []
        controller.removeScriptMessageHandler(forName: "bowserKeptNavigation")
        controller.removeScriptMessageHandler(forName: "bowserHeaderInvalid", contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: "bowserEdited", contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: "bowserConsole")
        controller.removeScriptMessageHandler(forName: "bowserNetwork")
        controller.removeScriptMessageHandler(forName: "bowserEmit")
        controller.removeScriptMessageHandler(forName: "bowserMediaWarm")
        controller.removeScriptMessageHandler(forName: "bowserPlayback", contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: "bowserScriptsReady", contentWorld: ModScript.dispatchWorld)
        controller.removeScriptMessageHandler(forName: "bowserConsole", contentWorld: ModScript.isolatedWorld)
        controller.removeScriptMessageHandler(forName: "bowserEmit", contentWorld: ModScript.isolatedWorld)
        // A sibling sharing this controller (popup lineage) must keep
        // receiving page messages after this tab dies.
        EngineView.live.values
            .first(where: { $0.userContentController === controller })?
            .registerRelay()
    }

    // MARK: WKNavigationDelegate

    /// What a click on a link should do to the tab strip.
    enum TabIntent {
        /// Navigate the tab that was clicked in — the ordinary case.
        case sameTab
        /// Open a new tab, leave the user where they are (⌘+click).
        case backgroundTab
        /// Open a new tab and switch to it (⌘⇧+click).
        case foregroundTab
    }

    /// ⌘+click = new tab behind, ⌘⇧+click = new tab in front — the same
    /// contract every mac browser ships (bowser-browser-0ia). Pure so it can
    /// be tested without an event loop: WebKit hands us these two facts and
    /// nothing else matters. Only a link ACTIVATION counts — ⌘ is also held
    /// for ⌘R and ⌘←, and a reload must never spawn a tab.
    static func linkClickIntent(
        navigationType: WKNavigationType,
        modifierFlags: NSEvent.ModifierFlags
    ) -> TabIntent {
        NavigationPolicy.shared.intent(type: navigationType, modifiers: modifierFlags)
    }

    nonisolated static func shouldOpenExternally(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return !["about", "blob", "data", "file", "http", "https", "javascript"].contains(scheme)
    }

    // A ⌘+click reaches us as an ordinary main-frame navigation: WebKit
    // carries the modifiers but has no opinion about tabs, so without this
    // the link just replaced the page the user meant to keep.
    //
    // The decisionHandler MUST keep its `@MainActor @Sendable` attributes.
    // This is an OPTIONAL protocol requirement, so a signature that doesn't
    // match the SDK's exactly isn't a compile error — it just stops being the
    // witness, gets no @objc thunk, and WebKit's respondsToSelector: check
    // silently skips it. Costed an hour: the method existed, was never called
    // (bowser-browser-0ia).
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.targetFrame?.isMainFrame == true, let candidate = recoveryCandidate,
           navigationAction.navigationType != .other || !Self.matchesStallRequest(navigationAction.request.url, candidate.request.url) ||
           navigationAction.request.httpMethod != "GET" || navigationAction.shouldPerformDownload {
            recoveryCandidate = nil
        }
        if recordsNavigationTimings, navigationAction.targetFrame?.isMainFrame == true {
            markNavigationTiming("action_policy_ms")
        }
        if let method = navigationAction.request.httpMethod, !["GET", "HEAD"].contains(method) {
            hasSubmittedForm = true
        }
        if Self.shouldOpenExternally(navigationAction.request.url),
           let url = navigationAction.request.url {
            decisionHandler(.cancel)
            guard navigationAction.sourceFrame.isMainFrame, let window = webView.window else { return }
            let origin = navigationAction.sourceFrame.securityOrigin
            let source = origin.host.isEmpty ? "This page" : origin.host
            externalNavigation.request(url: url, source: source, window: window)
            return
        }
        // `<a download>` and app-scheme links ask WebKit to download rather
        // than navigate (bowser-browser-9ew).
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        let intent = Self.linkClickIntent(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags
        )
        if isKept, intent == .sameTab, navigationAction.targetFrame?.isMainFrame == true,
           [.linkActivated, .formSubmitted, .formResubmitted, .backForward].contains(navigationAction.navigationType),
           navigationAction.request.url != webView.url || navigationAction.navigationType == .backForward {
            decisionHandler(.cancel)
            keptPage.explain(in: self)
            return
        }
        // targetFrame == nil means WebKit is already on its way to
        // createWebViewWith (target=_blank, window.open) — that path owns the
        // tab, and intercepting here too would open two.
        guard intent != .sameTab,
              navigationAction.targetFrame != nil,
              let url = navigationAction.request.url,
              let host = BrowserWindowController.host(of: webviewId)
                ?? (NSApp.delegate as? AppDelegate)?.currentController
        else {
            if navigationAction.targetFrame?.isMainFrame == true,
               let url = navigationAction.request.url,
               failedNavigationURL == nil || navigationAction.navigationType != .other {
                requestedURL = url.absoluteString
                failedNavigationURL = nil
            }
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        let view = openLinkTab(in: host, intent: intent)
        view.load(urlString: url.absoluteString)
    }

    func openLinkTab(in host: BrowserWindowController, intent: TabIntent,
                     configuration: WKWebViewConfiguration? = nil, warmOpener: Bool = false) -> EngineView {
        let view = host.openTab(configuration: configuration, opener: webviewId,
                                activate: intent != .backgroundTab, warmOpener: warmOpener)
        if intent == .backgroundTab { SurfaceManager.shared.pulseDock() }
        return view
    }

    static func responsePolicy(_ response: URLResponse, canShowMIMEType: Bool) -> WKNavigationResponsePolicy {
        let disposition = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !canShowMIMEType || disposition?.lowercased() == "attachment" ? .download : .allow
    }

    // Displayable files can still explicitly request a download.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        if recordsNavigationTimings, navigationResponse.isForMainFrame { markNavigationTiming("response_policy_ms") }
        if navigationResponse.isForMainFrame, failedNavigationURL == nil {
            recoveryCandidate = nil
            navigationDiagnosticTrace.response()
            recordNavigationDiagnostic("response", status: (navigationResponse.response as? HTTPURLResponse)?.statusCode)
        }
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse,
           response.statusCode >= 400, response.expectedContentLength == 0,
           let url = response.url {
            decisionHandler(.cancel)
            let detail = response.statusCode == 404
                ? "This page was not found (HTTP 404). The website returned an empty response."
                : "The website returned HTTP \(response.statusCode) with an empty response."
            showLoadFailure(url: url.absoluteString, message: detail)
            return
        }
        let policy = Self.responsePolicy(navigationResponse.response, canShowMIMEType: navigationResponse.canShowMIMEType)
        if navigationResponse.isForMainFrame && policy == .allow {
            pendingDownloadableResource = ResourceDownload(response: navigationResponse.response)
        }
        decisionHandler(policy)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        receiveDownload(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        receiveDownload(download)
    }

    private func receiveDownload(_ download: WKDownload) {
        let host = BrowserWindowController.host(of: webviewId)
        NativeDownloads.shared.attach(download, tab: webviewId, profile: profileId, window: host?.window ?? window)
        guard uncommittedPopup, let host else { return }
        uncommittedPopup = false
        // The download delegate owns the transfer before the empty webview is retired.
        host.closeTab(self, selecting: popupOpener?.webviewId)
    }

    static func uniqueDownloadURL(_ suggested: String) -> URL { NativeDownloads.uniqueURL(suggested) }

    // MARK: - File picker (Safari parity)

    /// `<input type="file">` and the "Choose file" button do NOTHING in a
    /// WKWebView until the app runs the open panel itself (like fullscreen,
    /// downloads and AV1 before it — bowser-browser-fry family).
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        // WK_SWIFT_UI_ACTOR in the SDK: the handler MUST be @MainActor
        // @Sendable or this is not the protocol witness — the compiler only
        // says "nearly matches" and WebKit silently never calls it.
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canCreateDirectories = false
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    var cancelWebsiteDialog: (() -> Void)?
    private var cancelMediaPermission: (() -> Void)?

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        let requested = SitePermissionKey.origin(origin)
        guard cancelMediaPermission == nil, let window,
              SitePermissionKey.validRequest(top: SitePermissionKey.origin(webView.url), request: requested,
                  frame: SitePermissionKey.origin(frame.securityOrigin)), let requested else {
            decisionHandler(.deny); return
        }
        let kinds: [String]
        switch type {
        case .camera: kinds = ["camera"]
        case .microphone: kinds = ["microphone"]
        case .cameraAndMicrophone: kinds = ["camera", "microphone"]
        @unknown default: decisionHandler(.deny); return
        }
        let store = SitePermissionStore.shared
        let decision = store.mediaDecision(profile: profileId, origin: requested, kinds: kinds)
        guard decision == .prompt else { decisionHandler(decision); return }
        let revision = store.revision
        let alert = NativeUIHost.alert("media-permission", ["origin": requested, "devices": kinds.joined(separator: " and ")])
        var resolved = false
        let finish: (WKPermissionDecision) -> Void = { [weak self] value in
            guard !resolved else { return }; resolved = true
            self?.cancelMediaPermission = nil
            decisionHandler(value)
        }
        cancelMediaPermission = { [weak window] in
            finish(.deny)
            if let window { window.endSheet(alert.window, returnCode: .abort) }
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard !resolved else { return }
            guard let self, EngineView.live[self.webviewId] === self, self.window != nil,
                  SitePermissionKey.origin(webView.url) == requested, store.revision == revision else {
                finish(.deny); return
            }
            switch response {
            case .alertFirstButtonReturn: finish(.grant)
            case .alertSecondButtonReturn:
                do { try store.set(profile: self.profileId, origin: requested, kinds: kinds, decision: "allow"); finish(.grant) }
                catch { finish(.deny) }
            case .alertThirdButtonReturn:
                try? store.set(profile: self.profileId, origin: requested, kinds: kinds, decision: "block")
                finish(.deny)
            default: finish(.deny)
            }
        }
    }

    func stopMediaCapture() {
        cancelMediaPermission?()
        webView.setCameraCaptureState(.none, completionHandler: nil)
        webView.setMicrophoneCaptureState(.none, completionHandler: nil)
    }

    private func recordNavigationDiagnostic(_ stage: String, navigation: WKNavigation? = nil,
                                            status: Int? = nil) {
        var record = navigationDiagnosticTrace.event(navigation, stage: stage,
            now: ProcessInfo.processInfo.systemUptime, network: navigationNetwork.snapshot,
            revision: navigationNetwork.revision)
        record.httpStatus = status
        persistNavigationDiagnostic(record)
    }

    private func persistNavigationDiagnostic(_ value: NavigationDiagnosticRecord) {
        var record = value
        record.webviewID = webviewId
        record.profileID = profileId
        record.isLoading = webView.isLoading
        record.estimatedProgress = webView.estimatedProgress
        record.visible = window?.occlusionState.contains(.visible) ?? false
        NavigationDiagnosticLog.record(record)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        FreeformPiP.end(for: self)
        guard !isHistoryPage else { return }
        historyNavigationCommitted = false
        pendingDownloadableResource = nil
        resourceNavigation = UUID()
        markNavigationTiming("provisional_ms")
        if !hasRenderedContent { showLoadingCover() }
        if failedNavigationURL == nil, let navigation {
            if recoveryCandidate?.navigation !== navigation { recoveryCandidate = nil }
            let original = retryNavigation?.navigation === navigation ? retryNavigation?.original : nil
            retryNavigation = nil
            navigationDiagnosticTrace.start(navigation, now: ProcessInfo.processInfo.systemUptime,
                network: navigationNetwork.snapshot, revision: navigationNetwork.revision, retryOf: original)
            recordNavigationDiagnostic("started", navigation: navigation)
            navigationDiagnosticWatchdog?.cancel()
            let delay = navigationStallDelay
            navigationDiagnosticWatchdog = Task { @MainActor [weak self, weak webView] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.webView === webView, self.webView.isLoading,
                      self.navigationDiagnosticTrace.isCurrent(navigation), !self.isHistoryPage else { return }
                self.recordNavigationDiagnostic("still_loading", navigation: navigation)
                guard let candidate = self.recoveryCandidate, candidate.navigation === navigation,
                      self.navigationDiagnosticTrace.phase == "waiting_for_response",
                      self.failedNavigationURL == nil, self.pendingRestoreURL == nil else { return }
                // Consume before loading. The replacement gets diagnostic events
                // but never a second attempt, even if the network stays down.
                self.recoveryCandidate = nil
                let id = self.navigationDiagnosticTrace.recordID
                self.recordNavigationDiagnostic("retry_stalled", navigation: navigation)
                if let retry = self.webView.load(candidate.request) {
                    self.retryNavigation = (retry, id)
                    if let typed = self.typedNavigation, typed.navigation === navigation {
                        self.typedNavigation = (retry, typed.host)
                    }
                }
            }
        }
        cancelWebsiteDialog?()
        cancelMediaPermission?()
        pendingPageMetadata?.cancel()
        faviconGeneration = UUID()
        iconCandidates = []
        guard failedNavigationURL == nil else { return }
        BrainBridge.shared.send([
            "op": "event", "event": "load_status", "webview": webviewId, "status": 0,
        ])
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if let navigation {
            if recoveryCandidate?.navigation === navigation { recoveryCandidate = nil }
            navigationDiagnosticTrace.redirect(navigation)
            recordNavigationDiagnostic("redirect", navigation: navigation)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !isHistoryPage else { return }
        recoveryCandidate = nil
        editorFocused = false
        navigationDiagnosticTrace.commit(navigation)
        if isKept { keptPage.update(webView, kept: true) }
        historyNavigationCommitted = true
        if let url = webView.url, url.absoluteString != "about:blank" {
            CommandBar.shared.pageCommitted(in: self)
        }
        let typedHost = typedNavigation?.navigation === navigation ? typedNavigation?.host : nil
        typedNavigation = nil
        historyController.navigationChanged(self, typedHost: typedHost)
        uncommittedPopup = false
        downloadableResource = pendingDownloadableResource
        markNavigationTiming("commit_ms")
        if failedNavigationURL == nil { recordNavigationDiagnostic("committed", navigation: navigation) }
        hasRenderedContent = false
        showLoadingCover()
        hasUnsavedInteraction = false
        hasDocumentEdit = false
        SiteAppBadge.shared.clear(id: webviewId)
        didWarmMediaRecovery = false
        // Recheck after redirects; never show the previous origin's icon.
        showCachedFavicon(for: webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isHistoryPage else { return }
        markNavigationTiming("finish_ms")
        if navigationDiagnosticTrace.isCurrent(navigation) {
            navigationDiagnosticWatchdog?.cancel()
            if recoveryCandidate?.navigation === navigation { recoveryCandidate = nil }
        }
        if failedNavigationURL == nil { recordNavigationDiagnostic("finished", navigation: navigation) }
        revealPageContent()
        historyController.recordVisit(self)
        guard failedNavigationURL == nil else { return }
        BrainBridge.shared.send([
            "op": "event", "event": "load_status", "webview": webviewId, "status": 2,
        ])
        // Paint the page before probing its DOM and starting icon fetches.
        // Cached icons and direct downloads are already available at commit.
        pendingPageMetadata?.cancel()
        pendingPageMetadata = Task { [weak self, weak webView] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let webView, self.webView === webView, !self.isHistoryPage else { return }
            self.sampleThemeColor()
            self.detectEmbeddedPDF()
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard self.webView === webView, !self.isHistoryPage else { return }
            self.captureFavicon()
        }
        SiteAppRuntime.shared.pageFinished(self)
        LearnGuideProgress.shared.replay(to: self)
    }

    // A load that dies before commit used to vanish: the KVO url had already
    // told the brain the new URL, the webview stayed on about:blank, and the
    // session re-persisted a tab that never existed (bowser-browser-p7l).
    // Failures now emit load_status 3 and paint an inline error page whose
    // baseURL is the failed URL — the tab shows what went wrong, and the
    // brain's mirror stays consistent with what's on screen.
    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleLoadFailure(error, navigation: navigation, provisional: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error, navigation: navigation, provisional: false)
    }

    private func handleLoadFailure(_ error: Error, navigation: WKNavigation?, provisional: Bool) {
        guard !isHistoryPage else { return }
        let nsError = error as NSError
        if navigationDiagnosticTrace.isCurrent(navigation) {
            navigationDiagnosticWatchdog?.cancel()
            if recoveryCandidate?.navigation === navigation { recoveryCandidate = nil }
        }
        persistNavigationDiagnostic(navigationDiagnosticTrace.failure(navigation, error: nsError,
            stage: provisional ? "before_commit" : "after_commit", now: ProcessInfo.processInfo.systemUptime,
            network: navigationNetwork.snapshot, revision: navigationNetwork.revision))
        guard Self.shouldShowErrorPage(domain: nsError.domain, code: nsError.code) else { return }
        dismissTabPreview()
        let failedURL = Self.navigationFailureURL(nsError, requested: requestedURL, current: webView.url?.absoluteString)
        NSLog("Bowser: navigation failed for webview \(webviewId): \(nsError.domain) \(nsError.code)")
        if provisional {
            showLoadFailure(url: failedURL, message: nsError.localizedDescription)
        } else {
            // Preserve the pixels of a page that already committed.
            BrainBridge.shared.send([
                "op": "event", "event": "load_status", "webview": webviewId, "status": 3,
                "url": failedURL, "error": nsError.localizedDescription,
            ])
        }
    }

    static func navigationFailureURL(_ error: NSError, requested: String?, current: String?) -> String {
        let candidates = [error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                          (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString,
                          requested, current]
        return candidates.compactMap { $0 }.first { !$0.isEmpty && $0 != "about:blank" } ?? ""
    }

    private func showLoadFailure(url: String, message: String) {
        failedNavigationURL = url
        // The synthetic document can report about:blank; retain the actual
        // destination in the address bar, session and both retry entry points.
        if !url.isEmpty {
            onURLChange?(url)
            BrainBridge.shared.send(["op": "event", "event": "url_changed", "webview": webviewId, "url": url])
        }
        BrainBridge.shared.send([
            "op": "event", "event": "load_status", "webview": webviewId, "status": 3,
            "url": url, "error": message,
        ])
        webView.loadHTMLString(Self.errorPageHTML(url: url, message: message), baseURL: URL(string: url))
    }

    /// Cancellation (-999) means a newer load won the race; WebKit 102 means
    /// the navigation became a download or app handoff. WebKit 204 hands the
    /// load to its media viewer rather than loading the same resource twice.
    static func shouldShowErrorPage(domain: String, code: Int) -> Bool {
        if domain == NSURLErrorDomain && code == NSURLErrorCancelled { return false }
        if domain == "WebKitErrorDomain" && [102, 204].contains(code) { return false }
        return true
    }

    static func errorPageHTML(url: String, message: String) -> String {
        let safeURL = htmlEscape(url)
        let safeMessage = htmlEscape(message)
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <style>
          :root { color-scheme: light dark; }
          body { font: 15px -apple-system, sans-serif; display: flex;
                 min-height: 90vh; align-items: center; justify-content: center; }
          main { max-width: 34em; text-align: center; }
          h1 { font-size: 1.2em; }
          .url { word-break: break-all; opacity: 0.7; }
        </style></head><body><main>
          <h1>This page didn&rsquo;t load</h1>
          <p class="url">\(safeURL)</p>
          <p>\(safeMessage)</p>
          <p><a href="\(safeURL)">Try again</a></p>
        </main></body></html>
        """
    }

    static func htmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Favicon pipeline

    func showCachedFavicon(for url: URL?, root: URL = BowserPaths.home) {
        guard let url, ["http", "https"].contains(url.scheme), url.host != nil else {
            faviconICNSPath = nil
            announceFavicon("")
            return
        }
        let base = root.appendingPathComponent("app-icons-v2/" + TabAppBundle.iconKey(url: url, profile: profileId))
        let png = base.appendingPathExtension("png").path
        let icns = base.appendingPathExtension("icns").path
        faviconICNSPath = FileManager.default.fileExists(atPath: icns) ? icns : nil
        announceFavicon(FileManager.default.fileExists(atPath: png) ? png : "")
    }

    // Use the page's network context first: a separate URLSession can fail
    // even when WebKit loads the icon. Decode SVG, ICO and raster candidates
    // with WebKit, trying the next on failure. No page content is changed.
    nonisolated static let pageFaviconProbe = WebsiteIcon.probe

    func captureFavicon() {
        guard let pageURL = webView.url, pageURL.host != nil else { return }
        let generation = faviconGeneration
        webView.callAsyncJavaScript(Self.pageFaviconProbe, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.faviconGeneration == generation, self.webView.url == pageURL else { return }
            if case .success(let value) = result, let candidates = value as? [[String: Any]], !candidates.isEmpty {
                self.iconCandidates = candidates
                self.resendIconCandidates()
            }
        }
    }

    func resendIconCandidates() {
        guard let url = webView.url else { return }
        guard !iconCandidates.isEmpty else { captureFavicon(); return }
        faviconGeneration = UUID()
        let badge = Profile.find(profileId).avatar?.encodedIconBadge
            ?? NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)?.tiffRepresentation?.base64EncodedString()
        BrainBridge.shared.send(["op": "event", "event": "icon_candidates", "webview": webviewId,
            "generation": faviconGeneration.uuidString, "url": url.absoluteString, "profile": profileId,
            "candidates": iconCandidates,
            "profile_badge": badge ?? ""])
    }

    var appIconData: Data? {
        faviconICNSPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
    }

    func acceptIcon(_ message: [String: Any]) {
        guard message["generation"] as? String == faviconGeneration.uuidString,
              message["url"] as? String == webView.url?.absoluteString,
              let path = message["path"] as? String, let icns = message["icns"] as? String else { return }
        let cache = BowserPaths.home.appendingPathComponent("favicons/tiles-v2").standardizedFileURL.path + "/"
        guard URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(cache),
              URL(fileURLWithPath: icns).standardizedFileURL.path.hasPrefix(cache) else { return }
        faviconICNSPath = icns
        iconCandidates = [] // Rediscover on reconnect instead of retaining decoded image payloads.
        announceFavicon(path)
        if let config = SiteAppConfiguration.current, let url = webView.url,
           TabAppBundle.iconKey(url: config.url, profile: config.profile) == TabAppBundle.iconKey(url: url, profile: profileId) {
            NSApp.applicationIconImage = NSImage(contentsOfFile: path)
        }
    }

    private func announceFavicon(_ path: String) {
        // A nonempty file may have been replaced in place.
        if path.isEmpty && faviconPath == path { return }
        faviconPath = path
        onFaviconChange?()
        BrainBridge.shared.send([
            "op": "event", "event": "favicon_changed",
            "webview": webviewId, "path": path,
        ])
    }

    // Safari-style chrome tinting: prefer the page's theme-color meta,
    // fall back to its background; normalize via a computed style so any
    // CSS color form comes back as rgb()/rgba().
    private static let themeProbe = """
    (function () {
      // The chrome band sits directly above the page top — match what's
      // actually rendered there: the topmost element's effective background.
      var c = "", fromMeta = false;
      var el = document.elementFromPoint(window.innerWidth / 2, 2);
      while (el && el !== document.documentElement) {
        var bg = getComputedStyle(el).backgroundColor;
        if (bg && bg !== "rgba(0, 0, 0, 0)" && !/rgba\\(.*, 0\\)$/.test(bg)) { c = bg; break; }
        el = el.parentElement;
      }
      if (!c) {
        var m = document.querySelector('meta[name="theme-color"]');
        c = (m && m.content) || "";
        fromMeta = !!c;
      }
      if (!c) {
        c = getComputedStyle(document.body).backgroundColor;
        if (!c || c === "rgba(0, 0, 0, 0)")
          c = getComputedStyle(document.documentElement).backgroundColor;
      }
      // Computed sRGB backgrounds already have the native parser's format.
      if (!fromMeta && /^rgba?\\(/.test(c)) return c;
      var d = document.createElement("div");
      d.style.color = c;
      document.body.appendChild(d);
      var out = getComputedStyle(d).color;
      d.remove();
      return out;
    })()
    """

    private func detectEmbeddedPDF() {
        if downloadableResource == nil {
            let generation = resourceNavigation
            webView.evaluateJavaScript(ResourceDownload.embeddedPDFScript, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.resourceNavigation == generation,
                      case .success(let source as String) = result else { return }
                self.downloadableResource = ResourceDownload(embeddedURL: source)
            }
        }
    }

    private func sampleThemeColor() {
        let generation = resourceNavigation
        webView.evaluateJavaScript(Self.themeProbe, in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.resourceNavigation == generation else { return }
                let color = Self.parseCSSColor((try? result.get()) as? String)
                guard color != self.themeColor else { return }
                self.themeColor = color
                self.onThemeColor?(self.themeColor)
            }
        }
    }

    static func parseCSSColor(_ css: String?) -> NSColor? {
        guard let css else { return nil }
        let numbers = css
            .replacingOccurrences(of: "rgba(", with: "")
            .replacingOccurrences(of: "rgb(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count >= 3 else { return nil }
        if numbers.count >= 4, numbers[3] == 0 { return nil }
        return NSColor(
            srgbRed: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255, alpha: 1
        )
    }

    // The chrome/engine split, delivered by WebKit: a page crash kills only
    // Apple's WebContent process. Reload and move on; the window never blinks.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        FreeformPiP.end(for: self)
        cancelWebsiteDialog?()
        navigationDiagnosticWatchdog?.cancel()
        recoveryCandidate = nil
        recordPlayback(.terminated)
        recordNavigationDiagnostic("webcontent_terminated")
        guard pendingRestoreURL == nil else { return }
        Task { await Telemetry.shared.record(.crash(.native)) }
        NSLog("Bowser: WebContent process died for webview \(webviewId) — reloading")
        reloadPage()
    }

    // MARK: WKUIDelegate

    // macOS WebKit asks the embedder for the window frame through this SPI.
    // Without it, pages see outerWidth/outerHeight as zero. Supply the actual
    // native frame; WebKit handles the conversion to DOM screen coordinates.
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func webView(_ webView: WKWebView, getWindowFrameWithCompletionHandler completionHandler: @escaping (CGRect) -> Void) {
        // Fullscreen can move the WKWebView to another window. An inactive tab
        // can instead be detached while still belonging to its browser window.
        let host = webView.window ?? BrowserWindowController.host(of: webviewId)?.window ?? window
        completionHandler(host?.frame ?? .zero)
    }

    // WebKit decides whether script is allowed to close this browsing context.
    // Mirror its accepted close in the tab model, including persistence and focus.
    func webViewDidClose(_ webView: WKWebView) {
        guard webView === self.webView,
              let host = BrowserWindowController.host(of: webviewId) else { return }
        host.closeTab(self, selecting: popupOpener?.webviewId, approved: true)
    }

    // target=_blank / window.open: open a real tab, with opener lineage.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // The popup belongs to the window this page lives in, not to
        // whatever happens to be key.
        guard let host = BrowserWindowController.host(of: webviewId)
            ?? (NSApp.delegate as? AppDelegate)?.currentController
        else { return nil }
        // A plain window.open lands in front, but ⌘+click keeps the same
        // stay-put promise it has on an ordinary link.
        let intent = Self.linkClickIntent(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags
        )
        let view = openLinkTab(in: host, intent: intent, configuration: configuration,
                               warmOpener: navigationAction.navigationType == .other)
        view.uncommittedPopup = true
        view.popupOpener = self
        return view.webView
    }
}
