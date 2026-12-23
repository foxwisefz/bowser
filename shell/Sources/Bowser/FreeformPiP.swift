import AppKit
import WebKit

/// Float the original WKWebView. Keep the player inside its original document
/// (including blob/MediaSource URLs), using a manual top-layer popover to
/// escape clipping and transforms without moving the video in the DOM.
@MainActor
final class FreeformPiP: NSObject, NSWindowDelegate {
    static private(set) var current: FreeformPiP?
    private static let world = WKContentWorld.world(name: "Bowser.FreeformPiP")
    private weak var engine: EngineView?
    let panel: NSPanel
    private let placeholder = NSButton(title: "Return video to tab", target: nil, action: nil)
    private let canvas = VideoCanvas()
    private var playback = NSButton()
    private let ratio: CGFloat
    private var previousFrame: NSRect?
    private var monitor: Task<Void, Never>?
    private var mounted = false
    private var originalMask: NSView.AutoresizingMask = []

    static let prepare = #"""
        if (document.fullscreenElement || document.pictureInPictureElement || window.floatPlayer) return 0;
        const candidates = Array.from(document.querySelectorAll('video')).filter(v =>
          v.videoWidth && v.videoHeight && !v.ended && !v.hasAttribute('popover') &&
          !v.mediaKeys && (!v.webkitPresentationMode || v.webkitPresentationMode === 'inline') &&
          v.showPopover && v.getClientRects().length);
        const area = v => v.clientWidth * v.clientHeight;
        const v = candidates.sort((a,b)=>Number(a.paused)-Number(b.paused) || area(b)-area(a))[0];
        if (!v) return 0;
        const old = v.getAttribute('style'), controls = v.controls;
        const reset = () => {
          delete window.floatPlayer;
          if (v.matches(':popover-open')) v.hidePopover();
          v.removeAttribute('popover');
          if (old === null) v.removeAttribute('style'); else v.setAttribute('style',old);
          v.controls = controls;
        };
        try {
          v.setAttribute('popover','manual');
          v.controls = false;
          const styles = {position:'fixed',inset:'0',margin:'0',padding:'0',border:'0',
            width:'100vw',height:'100vh','max-width':'none','max-height':'none',
            'min-width':'0','min-height':'0','object-fit':'contain',transform:'none',
            background:'black',opacity:'1',visibility:'visible',display:'block',transition:'none'};
          for(const [k,value] of Object.entries(styles)) v.style.setProperty(k,value,'important');
          v.showPopover();
          const r = v.getBoundingClientRect();
          if (!v.matches(':popover-open') || Math.abs(r.width-innerWidth)>2 || Math.abs(r.height-innerHeight)>2) {
            reset(); return 0;
          }
          window.floatPlayer = {v,reset};
          return v.videoWidth / v.videoHeight;
        } catch { reset(); return 0; }
        """#

    static func toggle(_ engine: EngineView) {
        guard !starting else { return }
        if let current {
            current.finish()
            return
        }
        Task { @MainActor in
            if !(await start(engine)), engine.window != nil, current == nil, !starting {
                PictureInPicture.toggle(engine)
            }
        }
    }

    private static var starting = false
    static func start(_ engine: EngineView) async -> Bool {
        guard current == nil, !starting, let screen = engine.window?.screen,
            engine.webView.superview === engine, !engine.webView.isHidden
        else { return false }
        starting = true
        defer { starting = false }
        let web = engine.webView
        guard
            let ratio = try? await web.callAsyncJavaScript(
                prepare, arguments: [:], in: nil,
                contentWorld: world) as? Double, ratio.isFinite, ratio > 0
        else { return false }
        guard engine.window != nil, web === engine.webView, web.superview === engine,
            !web.isLoading, EngineView.live[engine.webviewId] === engine
        else {
            reset(web)
            return false
        }
        let session = FreeformPiP(engine, screen: screen, ratio: ratio)
        current = session
        session.mount()
        return true
    }

    static func end(for engine: EngineView) {
        if current?.engine === engine { current?.finish() }
    }

    static func owns(_ engine: EngineView) -> Bool { current?.engine === engine }

    private static func reset(_ web: WKWebView) {
        web.evaluateJavaScript("window.floatPlayer?.reset()", in: nil, in: world, completionHandler: nil)
    }

    private static func frameKey(_ screen: NSScreen) -> String {
        "FreeformPiP.frame."
            + ((screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.stringValue ?? "default")
    }

    static func fit(_ rect: NSRect, in area: NSRect) -> NSRect {
        let w = min(area.width, max(144, rect.width))
        let h = min(area.height, max(90, rect.height))
        return NSRect(
            x: min(max(rect.minX, area.minX), area.maxX - w),
            y: min(max(rect.minY, area.minY), area.maxY - h), width: w, height: h)
    }

    private init(_ engine: EngineView, screen: NSScreen, ratio: CGFloat) {
        self.engine = engine
        self.ratio = ratio
        let area = screen.visibleFrame
        var rect = NSRect(x: area.maxX - 440, y: area.minY + 20, width: 420, height: min(560, 420 / ratio))
        if let saved = UserDefaults.standard.string(forKey: Self.frameKey(screen)) {
            let frame = NSRectFromString(saved)
            if !frame.isEmpty { rect = frame }
        }
        panel = NSPanel(
            contentRect: Self.fit(rect, in: area), styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false)
        super.init()
        panel.title = "Freeform Picture in Picture"
        panel.minSize = NSSize(width: 144, height: 90)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.delegate = self
    }

    private func mount() {
        guard let engine else { return }
        let web = engine.webView
        originalMask = web.autoresizingMask
        let root = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        root.layer?.cornerRadius = 12
        root.layer?.masksToBounds = true
        panel.contentView = root
        placeholder.target = self
        placeholder.action = #selector(back)
        placeholder.bezelStyle = .rounded
        placeholder.sizeToFit()
        placeholder.setFrameOrigin(
            .init(
                x: engine.bounds.midX - placeholder.frame.width / 2,
                y: engine.bounds.midY - placeholder.frame.height / 2))
        placeholder.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        engine.addSubview(placeholder)
        web.removeFromSuperview()
        web.frame = root.bounds
        web.autoresizingMask = [.width, .height]
        root.addSubview(web)
        canvas.frame = root.bounds
        canvas.autoresizingMask = [.width, .height]
        canvas.expand = { [weak self] in self?.expand() }
        root.addSubview(canvas)
        canvas.addControl("pip.exit", "Return to tab", self, #selector(back))
        playback = canvas.addControl("playpause.fill", "Play or pause", self, #selector(playPause))
        canvas.addControl("lock.open", "Lock video proportions", self, #selector(lockRatio(_:)))
        canvas.addControl("xmark", "Pause and close floating window", self, #selector(closePanel))
        mounted = true
        panel.orderFrontRegardless()
        if engine.usesPersistentDataStore { PlaybackRecorder.shared.record(.freeformEnter, tab: engine.webviewId) }
        monitor = Task { @MainActor [weak self, weak web] in
            while !Task.isCancelled, let web {
                let status = try? await web.callAsyncJavaScript(
                    """
                    const v = window.floatPlayer?.v;
                    if (!v?.isConnected || !v.matches(':popover-open')) return null;
                    return v.paused;
                    """, arguments: [:], in: nil, contentWorld: Self.world)
                guard !Task.isCancelled else { return }
                guard let paused = status as? Bool else {
                    self?.finish()
                    return
                }
                self?.playback.image = NSImage(
                    systemSymbolName: paused ? "play.fill" : "pause.fill",
                    accessibilityDescription: paused ? "Play" : "Pause")
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @objc private func playPause() {
        engine?.webView.evaluateJavaScript(
            "(() => { const v = window.floatPlayer?.v; if(v) { if(v.paused) v.play(); else v.pause(); } })()",
            in: nil, in: Self.world, completionHandler: nil)
    }

    @objc private func lockRatio(_ button: NSButton) {
        let lock = panel.aspectRatio == .zero
        if lock {
            panel.aspectRatio = NSSize(width: ratio, height: 1)
        } else {
            panel.resizeIncrements = NSSize(width: 1, height: 1)
        }
        button.image = NSImage(systemSymbolName: lock ? "lock" : "lock.open", accessibilityDescription: nil)
        button.toolTip = lock ? "Unlock video proportions" : "Lock video proportions"
        button.setAccessibilityLabel(button.toolTip)
        if lock, let area = panel.screen?.visibleFrame {
            let width = min(max(panel.frame.width, 90 * ratio), area.height * ratio)
            panel.setFrame(
                Self.fit(
                    .init(origin: panel.frame.origin, size: .init(width: width, height: width / ratio)), in: area),
                display: true)
        }
    }

    func expand() {
        guard let area = panel.screen?.visibleFrame else { return }
        if let previousFrame {
            self.previousFrame = nil
            panel.setFrame(Self.fit(previousFrame, in: area), display: true)
        } else {
            previousFrame = panel.frame
            let r = panel.aspectRatio == .zero ? panel.frame.width / panel.frame.height : ratio
            let width = min(area.width * 0.9, area.height * 0.9 * r)
            panel.setFrame(
                Self.fit(
                    NSRect(x: area.midX - width / 2, y: area.midY - width / r / 2, width: width, height: width / r),
                    in: area), display: true)
        }
    }

    @objc private func back() {
        let tab = engine
        finish()
        if let tab, let host = BrowserWindowController.host(of: tab.webviewId) {
            host.activate(tab)
            host.focusWindow()
        }
    }

    @objc private func closePanel() {
        engine?.webView.evaluateJavaScript(
            "window.floatPlayer?.v.pause()", in: nil, in: Self.world, completionHandler: nil)
        finish()
    }
    func windowWillClose(_ notification: Notification) { finish() }

    func finish() {
        guard mounted else { return }
        mounted = false
        monitor?.cancel()
        if let screen = panel.screen {
            UserDefaults.standard.set(NSStringFromRect(previousFrame ?? panel.frame), forKey: Self.frameKey(screen))
        }
        panel.delegate = nil
        panel.orderOut(nil)
        placeholder.removeFromSuperview()
        if let engine {
            let web = engine.webView
            Self.reset(web)
            web.removeFromSuperview()
            web.autoresizingMask = originalMask
            web.frame = engine.bounds
            engine.addSubview(web, positioned: .below, relativeTo: nil)
            if engine.usesPersistentDataStore {
                PlaybackRecorder.shared.record(.freeformExit, tab: engine.webviewId)
            }
        }
        Self.current = nil
    }
}

@MainActor private final class VideoCanvas: NSView {
    var expand: (() -> Void)?
    private let controls = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        controls.orientation = .horizontal
        controls.spacing = 2
        controls.edgeInsets = .init(top: 4, left: 6, bottom: 4, right: 6)
        controls.wantsLayer = true
        controls.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        controls.layer?.cornerRadius = 17
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        NSLayoutConstraint.activate([
            controls.centerXAnchor.constraint(equalTo: centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    @discardableResult func addControl(_ symbol: String, _ label: String, _ target: AnyObject, _ action: Selector)
        -> NSButton
    {
        let b = NSButton(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(), target: target,
            action: action)
        b.isBordered = false
        b.contentTintColor = .white
        b.toolTip = label
        b.setAccessibilityLabel(label)
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        controls.addArrangedSubview(b)
        return b
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(
            .init(
                rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self,
                userInfo: nil))
        controls.isHidden = !bounds.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil))
    }
    override func mouseEntered(with event: NSEvent) { controls.isHidden = false }
    override func mouseExited(with event: NSEvent) { controls.isHidden = true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { expand?() } else { window?.performDrag(with: event) }
    }
}
