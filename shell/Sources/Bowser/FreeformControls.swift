import AppKit

/// Keep playback controls independent of the website's focus and pointer handlers.
@MainActor final class VideoCanvas: NSView {
    var expand: (() -> Void)?
    private let chrome = NSView()
    private let shade = CAGradientLayer()
    let play = VideoButton("playpause.fill", "Play or pause", primary: true)
    let rewind = VideoButton("gobackward.10", "Back 10 seconds")
    let forward = VideoButton("goforward.10", "Forward 10 seconds")
    let mute = VideoButton("speaker.wave.2.fill", "Mute")
    let lock = VideoButton("lock.open", "Lock video proportions")
    let close = VideoButton("xmark", "Pause and close")
    let restore = VideoButton("pip.exit", "Return to tab")
    let timeline = VideoTimeline()
    private let elapsed = NSTextField(labelWithString: "")
    private let remaining = NSTextField(labelWithString: "")
    private var hideTask: Task<Void, Never>?
    private var controlsVisible = true
    private var seekable = false
    private var tracking: NSTrackingArea?
    private var down: NSEvent?

    override init(frame: NSRect) {
        super.init(frame: frame)
        chrome.wantsLayer = true
        shade.colors = [0.48, 0.08, 0.08, 0.58].map { NSColor.black.withAlphaComponent($0).cgColor }
        shade.locations = [0, 0.32, 0.68, 1]
        shade.startPoint = .init(x: 0.5, y: 1)
        shade.endPoint = .init(x: 0.5, y: 0)
        chrome.layer?.addSublayer(shade)
        addSubview(chrome)
        for button in [close, restore, mute, lock, rewind, play, forward] { chrome.addSubview(button) }
        for label in [elapsed, remaining] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white
            label.alignment = .center
            chrome.addSubview(label)
        }
        chrome.addSubview(timeline)
        timeline.onTracking = { [weak self] in self?.reveal() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        chrome.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = bounds
        CATransaction.commit()
        let w = bounds.width
        let h = bounds.height
        let tiny = h < 150 || w < 220
        let diameter: CGFloat = tiny ? 26 : 32
        let inset: CGFloat = tiny ? 7 : 12
        let top = h - inset - diameter
        for (index, button) in [close, restore, lock, mute].enumerated() {
            let x =
                index < 2
                ? inset + CGFloat(index) * (diameter + 5)
                : w - inset - diameter - CGFloat(3 - index) * (diameter + 5)
            button.frame = NSRect(x: x, y: top, width: diameter, height: diameter)
        }
        // At thumbnail size keep a clear drag surface between the controls.
        let miniature = w < 180 && h < 126
        lock.isHidden = miniature && window?.aspectRatio == .zero
        let bar = seekable && h >= 126
        let labels = w >= 255
        let pad: CGFloat = labels ? 70 : 12
        timeline.isHidden = !bar
        elapsed.isHidden = !bar || !labels
        remaining.isHidden = elapsed.isHidden
        let y: CGFloat = tiny ? 4 : 9
        timeline.frame = NSRect(x: pad, y: y, width: w - 2 * pad, height: 24)
        elapsed.frame = NSRect(x: 6, y: y + 5, width: 64, height: 15)
        remaining.frame = NSRect(x: w - 70, y: y + 5, width: 64, height: 15)
        let size: CGFloat = tiny ? 36 : (w >= 480 && h >= 240 ? 60 : 50)
        let side: CGFloat = tiny ? 28 : 38
        let mid = (top + (bar ? y + 24 : (tiny ? 0 : h - top))) / 2
        play.frame = NSRect(x: (w - size) / 2, y: mid - size / 2, width: size, height: size)
        rewind.isHidden = !seekable || miniature
        forward.isHidden = !seekable || miniature
        let gap: CGFloat = tiny ? 10 : 16
        rewind.frame = NSRect(x: play.frame.minX - gap - side, y: mid - side / 2, width: side, height: side)
        forward.frame = NSRect(x: play.frame.maxX + gap, y: mid - side / 2, width: side, height: side)
    }

    static func time(_ seconds: Double) -> String {
        let t = Int(max(0, min(seconds, 359999)))
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }

    func update(paused: Bool, muted: Bool, time: Double, duration: Double) {
        play.setIcon(paused ? "play.fill" : "pause.fill", paused ? "Play" : "Pause")
        mute.setIcon(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", muted ? "Unmute" : "Mute")
        let available = duration.isFinite && duration > 0
        if available != seekable {
            seekable = available
            needsLayout = true
        }
        guard available, !timeline.scrubbing else { return }
        timeline.maxValue = duration
        timeline.doubleValue = time
        displayTime(time)
    }

    func displayTime(_ time: Double) {
        elapsed.stringValue = Self.time(time)
        remaining.stringValue = "−" + Self.time(ceil(timeline.maxValue - time))
        timeline.setAccessibilityValueDescription(elapsed.stringValue + " of " + Self.time(timeline.maxValue))
    }

    func reveal() {
        hideTask?.cancel()
        fade(to: 1)
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2100))
            guard !Task.isCancelled, let self, !timeline.scrubbing else { return }
            self.hideControls()
        }
    }

    func hideControls() { fade(to: 0) }

    private func fade(to opacity: CGFloat) {
        guard controlsVisible != (opacity > 0) else { return }
        controlsVisible = opacity > 0
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            chrome.alphaValue = opacity
        } else {
            NSAnimationContext.runAnimationGroup {
                $0.duration = opacity == 0 ? 0.20 : 0.10
                chrome.animator().alphaValue = opacity
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) { reveal() }
    override func mouseMoved(with event: NSEvent) { reveal() }
    override func mouseExited(with event: NSEvent) {
        if !timeline.scrubbing && down == nil { hideControls() }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // AppKit can still hit-test fully transparent controls.
        guard controlsVisible else { return self }
        // Only the actual buttons and slider consume a drag.
        return hit is NSControl && !(hit is NSTextField) ? hit : self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        reveal()
        if event.clickCount == 2 { expand?() } else { down = event }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = down else { return }
        down = nil
        window?.performDrag(with: start)
    }
    override func mouseUp(with event: NSEvent) { down = nil }
}

@MainActor final class VideoButton: NSButton {
    private let primary: Bool
    private var symbol = ""
    private var hovered = false
    private var tracking: NSTrackingArea?
    init(_ icon: String, _ label: String, primary: Bool = false) {
        self.primary = primary
        super.init(frame: .zero)
        bezelStyle = .regularSquare
        isBordered = false
        imageScaling = .scaleNone
        title = ""
        imagePosition = .imageOnly
        wantsLayer = true
        setIcon(icon, label)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func setIcon(_ icon: String, _ label: String) {
        guard symbol != icon else { return }
        symbol = icon
        toolTip = label
        setAccessibilityLabel(label)
        needsLayout = true
        needsDisplay = true
    }
    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
        needsDisplay = true
        paint()
    }
    override func draw(_ dirtyRect: NSRect) {
        let size = max(11, bounds.width * (primary ? 0.42 : 0.45))
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(.init(paletteColors: [primary ? NSColor.black : .white]))
        guard
            let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?
                .withSymbolConfiguration(config)
        else { return }
        let center = bounds.midX + (symbol == "play.fill" ? 1 : 0)
        let rect = NSRect(
            x: center - icon.size.width / 2, y: bounds.midY - icon.size.height / 2,
            width: icon.size.width, height: icon.size.height)
        icon.draw(
            in: rect, from: .zero, operation: .sourceOver, fraction: isHighlighted ? 0.55 : 1,
            respectFlipped: true, hints: nil)
    }
    private func paint() {
        let fill = primary ? NSColor.white : NSColor.black
        layer?.backgroundColor =
            fill.withAlphaComponent(primary ? (hovered ? 1 : 0.93) : (hovered ? 0.82 : 0.52)).cgColor
        layer?.borderWidth = primary ? 0 : 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(hovered ? 0.6 : 0.22).cgColor
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self,
            userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) {
        hovered = true
        paint()
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        paint()
    }
}

@MainActor final class VideoTimeline: NSSlider {
    var onTracking: (() -> Void)?
    private(set) var scrubbing = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        cell = VideoTrackCell()
        minValue = 0
        maxValue = 1
        isContinuous = true
        setAccessibilityLabel("Playback position")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        scrubbing = true
        onTracking?()
        super.mouseDown(with: event)
        scrubbing = false
        _ = sendAction(action, to: target)
        onTracking?()
    }
}

private final class VideoTrackCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let bar = NSRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4)
        NSColor.white.withAlphaComponent(0.36).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        NSColor.white.setFill()
        let played = max(0, min(bar.width, knobRect(flipped: flipped).midX - bar.minX))
        NSBezierPath(
            roundedRect: NSRect(x: bar.minX, y: bar.minY, width: played, height: 4), xRadius: 2, yRadius: 2
        ).fill()
    }
    override func drawKnob(_ rect: NSRect) {
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.midX - 5, y: rect.midY - 5, width: 10, height: 10)).fill()
    }
}
