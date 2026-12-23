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
    private let placeholder = NSView()
    let canvas = VideoCanvas()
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
          window.floatPlayer = {v,reset, status() {
            if (!v.isConnected || !v.matches(':popover-open')) return null;
            return { paused:v.paused, muted:v.muted, time:v.currentTime,
                     duration:Number.isFinite(v.duration) && v.seekable.length ? v.duration : 0 };
          }};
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
        placeholder.frame = engine.bounds
        placeholder.autoresizingMask = [.width, .height]
        placeholder.wantsLayer = true
        placeholder.layer?.backgroundColor = NSColor(white: 0.085, alpha: 1).cgColor
        let symbol = NSImageView(
            image: NSImage(systemSymbolName: "pip", accessibilityDescription: nil) ?? NSImage())
        symbol.symbolConfiguration = .init(pointSize: 42, weight: .light)
        symbol.contentTintColor = NSColor.white.withAlphaComponent(0.7)
        let label = NSTextField(labelWithString: "Video is in Picture in Picture")
        label.textColor = .white
        label.font = .systemFont(ofSize: 17, weight: .semibold)
        let returnButton = NSButton(title: "Return to Tab", target: self, action: #selector(back))
        returnButton.bezelStyle = .rounded
        returnButton.appearance = NSAppearance(named: .darkAqua)
        let group = NSStackView(views: [symbol, label, returnButton])
        group.orientation = .vertical
        group.alignment = .centerX
        group.spacing = 14
        group.translatesAutoresizingMaskIntoConstraints = false
        placeholder.addSubview(group)
        NSLayoutConstraint.activate([
            group.centerXAnchor.constraint(equalTo: placeholder.centerXAnchor),
            group.centerYAnchor.constraint(equalTo: placeholder.centerYAnchor),
        ])
        engine.addSubview(placeholder)
        web.removeFromSuperview()
        web.frame = root.bounds
        web.autoresizingMask = [.width, .height]
        root.addSubview(web)
        canvas.frame = root.bounds
        canvas.autoresizingMask = [.width, .height]
        canvas.expand = { [weak self] in self?.expand() }
        root.addSubview(canvas)
        panel.acceptsMouseMovedEvents = true
        for (button, action) in [
            (canvas.restore, #selector(back)), (canvas.play, #selector(playPause)),
            (canvas.rewind, #selector(skip(_:))), (canvas.forward, #selector(skip(_:))),
            (canvas.mute, #selector(toggleMute)), (canvas.close, #selector(closePanel)),
            (canvas.lock, #selector(lockRatio(_:))),
        ] {
            button.target = self
            button.action = action
        }
        canvas.timeline.target = self
        canvas.timeline.action = #selector(scrub(_:))
        mounted = true
        panel.orderFrontRegardless()
        canvas.reveal()
        if engine.usesPersistentDataStore { PlaybackRecorder.shared.record(.freeformEnter, tab: engine.webviewId) }
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refresh(_ command: String = "") {
        // Only fixed commands and finite numeric offsets enter this isolated world.
        engine?.webView.evaluateJavaScript(
            """
            (() => {
              const player = window.floatPlayer;
              if (!player) return null;
              const v = player.v;
              \(command)
              return player.status();
            })()
            """, in: nil, in: Self.world
        ) { [weak self] result in
            guard let self, self.mounted else { return }
            guard case .success(let value) = result else { return }
            guard let state = value as? [String: Any],
                let paused = state["paused"] as? Bool, let muted = state["muted"] as? Bool,
                let time = state["time"] as? Double, let duration = state["duration"] as? Double
            else {
                self.finish()
                return
            }
            self.canvas.update(paused: paused, muted: muted, time: time, duration: duration)
        }
    }

    @objc private func playPause() {
        refresh("if (v.paused) v.play().catch(()=>{}); else v.pause();")
    }

    @objc private func toggleMute() { refresh("v.muted = !v.muted;") }

    @objc private func skip(_ button: NSButton) {
        let delta = button === canvas.rewind ? -10 : 10
        refresh(
            "if (Number.isFinite(v.duration)) v.currentTime = Math.max(0, Math.min(v.duration, v.currentTime + \(delta)));"
        )
    }

    @objc private func scrub(_ slider: NSSlider) {
        let time = slider.doubleValue
        guard time.isFinite else { return }
        canvas.displayTime(time)
        // Preview the position while dragging and seek once on release.
        guard !canvas.timeline.scrubbing else { return }
        refresh("if (Number.isFinite(v.duration)) v.currentTime = Math.min(v.duration, \(time));")
    }

    @objc private func lockRatio(_ button: VideoButton) {
        let lock = panel.aspectRatio == .zero
        if lock {
            panel.aspectRatio = NSSize(width: ratio, height: 1)
        } else {
            panel.resizeIncrements = NSSize(width: 1, height: 1)
        }
        canvas.needsLayout = true
        button.setIcon(lock ? "lock" : "lock.open", lock ? "Unlock video proportions" : "Lock video proportions")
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
