import AppKit
import WebKit

/// Fit a persistent header or a pair of adjoining app bars. The isolated world owns the
/// adjustment. No website code, URL, or content is sent back to the browser.
enum HeaderFitScript {
    static let stop = "globalThis.__bowserHeaderFit?.stop();"
    static let start = #"""
    globalThis.__bowserHeaderFit?.stop();
    let lastRefit = 0, refits = 0;
    return fitHeader();

    function fitHeader() {
        const root = document.documentElement;
        if (!root || !document.body || !document.adoptedStyleSheets) return false;
        const marker = 'data-bowser-inset-' + token.toLowerCase();
        const sheet = new CSSStyleSheet();
        const box = e => e.getBoundingClientRect();
        const visible = e => {
            const r = box(e);
            return r.width > 0 && r.height > 0 && getComputedStyle(e).visibility !== 'hidden';
        };
        const selectors = 'a,button,input,select,textarea,[role="button"],[tabindex],img,svg,iframe';
        function candidate(e, side) {
            if (!e || e === document.body || e === root || e.isContentEditable ||
                e.matches(selectors) || e.shadowRoot) return false;
            const r = box(e), s = getComputedStyle(e);
            if (Math.abs(r.top) > 1 || r.height < 36 || r.height > 108 ||
                s.transform !== 'none' || s.writingMode !== 'horizontal-tb') return false;
            const pinned = s.position === 'fixed' || (s.position === 'sticky' && parseFloat(s.top) === 0);
            if (!pinned && (scrollY !== 0 || root.scrollHeight > innerHeight + 1)) return false;
            const bar = e.matches('header,nav,[role="banner"],[role="navigation"],[role="toolbar"]');
            if (side === 'full') return r.left <= 1 && r.right >= root.clientWidth - 1 &&
                (bar || (pinned && /block|flex|grid/.test(s.display)));
            if (!bar && !/flex|grid/.test(s.display)) return false;
            return side === 'left' ? Math.abs(r.left) <= 1 && r.width >= 150 && r.width <= 400 :
                r.right >= root.clientWidth - 1 && r.width >= right + 320;
        }
        // A sidebar brand and a workspace search bar often occupy different
        // columns. Never inset the sidebar's parent or its scrolling content.
        const at = x => document.elementsFromPoint(x,16);
        const rail = at(30).find(e => candidate(e,'left'));
        const workspace = rail && at(root.clientWidth - 30).find(e =>
            candidate(e,'right') && Math.abs(box(e).left - box(rail).right) <= 2);
        const header = workspace || [0.5, 0.12, 0.88].flatMap(x =>
            at(root.clientWidth * x)).find(e => candidate(e,'full'));
        if (!header) return 'pending';
        const nested = !workspace && rail && header.contains(rail);
        const split = workspace || nested;
        const bars = split ? [rail,header] : [header];
        const originals = bars.map(box);
        const style = getComputedStyle(header);
        const padL = parseFloat(style.paddingLeft), padR = parseFloat(style.paddingRight);
        const children = () => [...new Set(bars.flatMap(bar =>
            [...bar.children, ...bar.querySelectorAll(selectors)]))].filter(e => !bars.includes(e) && visible(e));
        const initial = children();
        if (!initial.length || initial.length > 180) return false;
        const before = new Map(initial.map(e => [e,box(e)]));
        // Focus rings and decorative content can already extend past a
        // button. Only reject overflow introduced by our adjustment.
        const overflow = e => Math.max(0, e.scrollWidth - e.clientWidth);
        const originalOverflow = new Map(initial.map(e => [e,overflow(e)]));
        function scaledArtwork(e, r) {
            const art = e.matches('svg,img') ? e : e.querySelector(':scope > svg,:scope > img');
            if (!art || !before.has(art) || (art !== e && e.children.length !== 1)) return false;
            const a = box(art), old = before.get(art);
            return a.width >= old.width * 0.7 && a.height >= 16 &&
                Math.abs(a.width / old.width - a.height / old.height) <= 0.05 &&
                a.left >= r.left - 1 && a.right <= r.right + 1 &&
                a.top >= r.top - 1 && a.bottom <= r.bottom + 1;
        }
        let frame = 0, ended = false, observer, resize;
        const left = 92, depth = 36;
        const moved = new Set();
        // Absolutely positioned groups ignore header padding. Shift only
        // direct children of the bar, preserving site transforms and sizes.
        function positionGroups() {
            for (const e of header.children) {
                if (!visible(e) || bars.includes(e)) continue;
                const r = box(e), s = getComputedStyle(e);
                if (r.bottom <= 0 || r.top >= depth || r.bottom > box(header).bottom + 1 ||
                    s.position !== 'absolute' || s.translate !== 'none' || e.isContentEditable) continue;
                const dx = r.left < left ? Math.ceil(left - r.left) :
                    Math.floor(Math.min(0, root.clientWidth - right - r.right));
                if (!dx || r.left + dx < left || r.right + dx > root.clientWidth - right) continue;
                const id = 'group' + moved.size;
                moved.add(e);
                e.setAttribute(marker,id);
                sheet.insertRule('[' + marker + '="' + id + '"]{translate:' + dx + 'px 0!important;}');
            }
        }
        function stop() {
            if (ended) return;
            ended = true;
            observer?.disconnect(); resize?.disconnect();
            clearTimeout(frame);
            removeEventListener('resize', schedule);
            removeEventListener('pagehide', stop);
            removeEventListener('scroll', checkPosition, true);
            visualViewport?.removeEventListener('resize', schedule);
            for (const bar of bars) bar.removeAttribute(marker);
            for (const e of moved) e.removeAttribute(marker);
            document.adoptedStyleSheets = document.adoptedStyleSheets.filter(s => s !== sheet);
            delete globalThis.__bowserHeaderFit;
        }
        function fits() {
            if (bars.some((bar,i) => !bar.isConnected || !bar.hasAttribute(marker) ||
                !candidate(bar, bar === rail ? 'left' : workspace ? 'right' : 'full') ||
                Math.abs(box(bar).height - originals[i].height) > 1 || bar.scrollWidth > bar.clientWidth + 1) ||
                (workspace && Math.abs(box(header).left - box(rail).right) > 2) ||
                root.clientWidth < left + right + 380 || (visualViewport && visualViewport.scale !== 1)) return false;
            const items = children();
            if (!ended && [...before.keys()].some(e => e.isConnected && !visible(e))) return false;
            if (!items.length || items.length > 180) return false;
            const controls = [];
            for (const e of items) {
                const r = box(e), old = before.get(e);
                const inRail = split && rail.contains(e);
                // Empty wrapper bounds may overlap. The actual controls must
                // still receive clicks and stay clear of neighboring groups.
                if (moved.size && e.matches('button,input,select,textarea,a,[role="button"]') &&
                    r.bottom > 0 && r.top < box(header).bottom && getComputedStyle(e).pointerEvents !== 'none') {
                    // Within one group a site may intentionally place a clear
                    // button inside a search field. Only groups move relative
                    // to each other.
                    let group = e;
                    while (group.parentElement && group.parentElement !== header) group = group.parentElement;
                    for (const [other,b] of controls) {
                        if (other === group) continue;
                        if (r.left < b.right && b.left < r.right && r.top < b.bottom && b.top < r.bottom) return false;
                    }
                    controls.push([group,r]);
                    const y = r.top + r.height / 2;
                    for (const fraction of [0.15, 0.5, 0.85]) {
                        if (!e.contains(document.elementFromPoint(r.left + r.width * fraction,y))) return false;
                    }
                }
                if (r.bottom > 0 && r.top < depth &&
                    ((r.left < left - 1 && r.top < 32) || r.right > root.clientWidth - right + 1)) return false;
                if (inRail && (r.bottom > box(rail).bottom + 1 || r.right > box(rail).right + 1 ||
                    (old && r.width < old.width - 1 && !scaledArtwork(e,r)))) return false;
                if (old && (r.height > old.height + 1 || (!inRail && Math.abs(r.top - old.top) > 2))) return false;
                if (e.clientWidth && e.matches('a,button,nav,[role="button"]') &&
                    overflow(e) > (originalOverflow.get(e) ?? 0) + 2) return false;
            }
            // Reject a separate layer (for example a floating account button)
            // or text lying directly under either native control.
            for (const x of [8, 44, left - 6, innerWidth - right + 6, innerWidth - right/2, root.clientWidth - 9]) {
                for (const y of [8, 24]) if (document.elementFromPoint(x,y) !== (split && x < left ? rail : header)) return false;
            }
            return true;
        }
        function checkPosition() {
            if (!ended && bars.some(bar => Math.abs(box(bar).top) > 1)) schedule();
        }
        function validate() {
            frame = 0;
            if (ended || fits()) return;
            stop();
            // A client-rendered app may replace the whole toolbar or retire
            // a placeholder. Refit before asking AppKit to resize the page.
            const now = performance.now();
            if (now - lastRefit > 1500) refits = 0;
            lastRefit = now;
            if (++refits <= 4 && fitHeader() === true) return;
            window.webkit.messageHandlers.bowserHeaderInvalid.postMessage(token);
        }
        function schedule() {
            if (!frame && !ended) frame = setTimeout(validate, 32);
        }
        try {
            const sizing = 'box-sizing:border-box!important;';
            const start = split ? '' : 'padding-left:' + Math.max(left,padL) + 'px!important;';
            const end = 'padding-right:' + Math.max(right,padR) + 'px!important;';
            const mainRule = '[' + marker + '="main"]{' + sizing + start + end + '}';
            header.setAttribute(marker,'main');
            if (split) rail.setAttribute(marker,'rail');
            const apply = inset => sheet.replaceSync(mainRule + (!split ? '' :
                '[' + marker + '="rail"]{' + sizing + inset + '}'));
            apply('padding-left:92px!important;');
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
            const tryLayout = () => {
                if (fits()) return true;
                positionGroups();
                return moved.size > 0 && fits();
            };
            if (!tryLayout()) {
                if (!split) { stop(); return false; }
                // A wide logo may fit below the lights within the existing row.
                for (const e of moved) e.removeAttribute(marker);
                moved.clear();
                apply('padding-top:32px!important;padding-bottom:0!important;');
                if (!tryLayout()) { stop(); return false; }
            }
            globalThis.__bowserHeaderFit = { stop };
            resize = new ResizeObserver(schedule);
            for (const bar of bars) resize.observe(bar); resize.observe(root); resize.observe(document.body);
            for (const e of initial) resize.observe(e);
            observer = new MutationObserver(() => {
                // Reattach before the next paint on an atomic swap. Coalesce
                // ordinary changes such as typing, badges and animations.
                if (bars.every(bar => bar.isConnected)) return schedule();
                clearTimeout(frame);
                validate();
            });
            for (const bar of bars) {
                observer.observe(bar,{subtree:true,childList:true,attributes:true,characterData:true});
                for (let e = bar.parentElement; e; e = e.parentElement) {
                    if (!bars.includes(e)) observer.observe(e,{childList:true});
                }
            }
            addEventListener('resize',schedule);
            addEventListener('scroll', checkPosition, {capture:true,passive:true});
            addEventListener('pagehide',stop,{once:true});
            visualViewport?.addEventListener('resize',schedule);
            return true;
        } catch (_) { stop(); return false; }
    }
    """#
}

@MainActor final class HeaderFit: NSObject {
    private weak var browser: BrowserWindowController?
    private weak var page: EngineView?
    private weak var optedOut: EngineView?
    private var token: String?
    private var host: String?
    private var changing = false
    private var canShare = false
    private var recoveryAttempts = 0
    private(set) var sharingHeader = false
    private let address = HeaderAddress()
    private let lights = NSView()
    private var originalToolbar: NSToolbar?
    var active: Bool { originalToolbar != nil }

    init(browser: BrowserWindowController) {
        self.browser = browser
        super.init()
        address.identifier = .init("bowser.header.address")
        address.isBordered = false
        address.font = .systemFont(ofSize: 12, weight: .medium)
        address.imagePosition = .imageTrailing
        address.imageHugsTitle = true
        address.imageScaling = .scaleProportionallyDown
        address.target = self
        address.action = #selector(showActions)
        address.autoresizingMask = [.minXMargin, .minYMargin]
        lights.autoresizingMask = [.maxXMargin, .minYMargin]
        for view in [lights, address] {
            view.wantsLayer = true
            view.layer?.cornerRadius = 13
            view.layer?.borderWidth = 0.5
        }
    }

    func refresh() {
        guard !changing, let browser, let window = browser.window else { return }
        guard window.isVisible, let tab = browser.activeTab, tab !== optedOut, !tab.isHistoryPage, !tab.webView.isLoading,
              !browser.isCaptureMode, browser.websiteLayout == nil, !window.styleMask.contains(.fullScreen),
              !window.inLiveResize, window.frame.width >= 480,
              let url = tab.webView.url, url.scheme == "https", let domain = url.host,
              SiteAppConfiguration.current == nil, browser.permitsHeaderFit,
              !NSWorkspace.shared.isVoiceOverEnabled, !NSApp.isFullKeyboardAccessEnabled
        else { stop(); return }
        let label = domain + (url.port.map { ":\($0)" } ?? "")
        let eligible = window.frame.width >= 720 && tab.webView.pageZoom == 1 &&
            tab.webView.magnification == 1 && ChromeSurface.toolbars(for: browser.profile.id).isEmpty
        if page === tab, host == label, token != nil, eligible == canShare { return }
        stop()
        address.title = label + "  "
        let profile = browser.profile
        let icon = (profile.avatar?.image ?? profile.toolbarMark).copy() as? NSImage
        icon?.size = NSSize(width: 20, height: 20)
        address.image = icon
        address.toolTip = "\(label) · \(profile.name)\nBrowser controls (⌘L edits the address)"
        address.setAccessibilityLabel("\(label), \(profile.name) profile, browser controls")
        let width = ceil(address.intrinsicContentSize.width) + 22
        guard width < min(440, window.frame.width - 120) else { return }
        let nonce = UUID().uuidString
        token = nonce
        page = tab
        host = label
        canShare = eligible
        recoveryAttempts = 0
        // Default to a protected strip. Only remove it after WebKit verifies
        // the site's layout, including when scripts are blocked or delayed.
        attach(width: width)
        guard active, eligible else { return }
        measure(tab, nonce: nonce, width: width, retry: true)
    }

    private func measure(_ tab: EngineView, nonce: String, width: CGFloat, retry: Bool) {
        tab.webView.callAsyncJavaScript(HeaderFitScript.start, arguments: ["token": nonce, "right": width + 20],
                                        in: nil, in: .defaultClient) { [weak self, weak tab] result in
            guard let self, self.token == nonce, let tab, self.browser?.activeTab === tab,
                  case .success(let value) = result else { return }
            if value as? Bool == true {
                self.setSharing(true)
            } else if self.recoveryAttempts > 0 {
                self.scheduleRecovery(nonce)
            } else if retry, value as? String == "pending" {
                // Shells may paint their navigation after the load event.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak tab] in
                    guard let self, self.token == nonce, let tab, self.browser?.activeTab === tab else { return }
                    self.measure(tab, nonce: nonce, width: width, retry: false)
                }
            }
        }
    }

    private func attach(width: CGFloat) {
        guard let window = browser?.window, let root = window.contentView, let toolbar = window.toolbar,
              !window.styleMask.contains(.fullScreen), !window.inLiveResize,
              page?.webView.isLoading == false else { stop(); return }
        changing = true
        defer { changing = false }
        originalToolbar = toolbar
        let frame = window.frame
        (toolbar.delegate as? BrowserToolbar)?.stopTracking()
        window.toolbar = nil
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.setFrame(frame, display: false)
        setSharing(false)
        lights.frame = NSRect(x: 5, y: root.bounds.height - 30, width: 78, height: 26)
        address.frame = NSRect(x: root.bounds.width - width - 8, y: root.bounds.height - 31, width: width, height: 26)
        for view in [lights, address] { root.addSubview(view) }
        updateAppearance()
    }

    func updateAppearance() {
        guard active, let window = browser?.window else { return }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            for view in [lights, address] {
                view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                view.layer?.borderColor = NSColor.separatorColor.cgColor
            }
        }
    }

    private func setSharing(_ shared: Bool) {
        guard let container = browser?.window?.contentView as? ToolbarContainerView else { return }
        sharingHeader = shared
        container.compactTopInset = active && !shared ? 34 : 0
        container.layoutSubtreeIfNeeded()
    }

    func invalidated(_ nonce: String) {
        guard token == nonce else { return }
        setSharing(false)
        scheduleRecovery(nonce)
    }

    // A menu or a multi-step header rebuild can briefly occupy a corner.
    // Bound retries per navigation so a genuinely crowded page stays still.
    private func scheduleRecovery(_ nonce: String) {
        let delays = [0.45, 1.2, 3.0]
        guard recoveryAttempts < delays.count else { return }
        let delay = delays[recoveryAttempts]
        recoveryAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.token == nonce, self.active, !self.sharingHeader,
                  let tab = self.page, self.browser?.activeTab === tab,
                  !tab.webView.isLoading, !tab.webView.isHidden, tab.webView.pageZoom == 1,
                  tab.webView.magnification == 1 else { return }
            self.measure(tab, nonce: nonce, width: self.address.frame.width, retry: false)
        }
    }

    func stop() {
        guard !changing, token != nil else { return }
        changing = true
        defer { changing = false }
        token = nil
        page?.webView.evaluateJavaScript(HeaderFitScript.stop, in: nil, in: .defaultClient, completionHandler: nil)
        page = nil
        host = nil
        guard let toolbar = originalToolbar, let window = browser?.window else { return }
        originalToolbar = nil
        setSharing(false)
        lights.removeFromSuperview()
        address.removeFromSuperview()
        let frame = window.frame
        window.styleMask.remove(.fullSizeContentView)
        window.titlebarAppearsTransparent = false
        window.toolbar = toolbar
        window.setFrame(frame, display: true)
        (toolbar.delegate as? BrowserToolbar)?.trackTitlebar(in: window)
    }

    @objc private func showActions() {
        guard let browser else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: String, enabled: Bool = true, checked: Bool = false) {
            let item = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
            item.isEnabled = enabled
            item.state = checked ? .on : .off
        }
        add(browser.profile.name + " profile", "", enabled: false)
        add("Edit Address…", "edit")
        add("Command Bar…", "command")
        menu.addItem(.separator())
        add("Back", "back", enabled: browser.activeTab?.webView.canGoBack == true)
        add("Forward", "forward", enabled: browser.activeTab?.webView.canGoForward == true)
        add("Reload", "reload")
        add("Site Permissions…", "permissions")
        menu.addItem(.separator())
        for mod in browser.currentSiteMods.prefix(128) {
            add(mod.title, "mod:site-mod:" + mod.id, checked: mod.on)
        }
        for button in ChromeSurface.buttons(for: browser.profile.id).prefix(128) {
            add(button.title, "mod:" + button.id)
        }
        add("Show Global Mods", "mod:global_mods")
        menu.addItem(.separator())
        add("Show Standard Toolbar", "restore")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: address.bounds.minY), in: address)
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard let action = item.representedObject as? String else { return }
        switch action {
        case "restore":
            optedOut = page
            stop()
        case "edit": browser?.openLocationAction(nil)
        default: browser?.nativeToolbarAction(action)
        }
    }
}

/// The address is also the grab handle when the site uses the full window.
private final class HeaderAddress: NSButton {
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        highlight(true)
        defer { highlight(false) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { sendAction(action, to: target) }
                return
            }
            if hypot(next.locationInWindow.x - event.locationInWindow.x,
                     next.locationInWindow.y - event.locationInWindow.y) >= 4 {
                window.performDrag(with: event)
                return
            }
        }
    }
}
