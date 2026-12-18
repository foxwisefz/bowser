import AppKit

/// AppKit owns the single titlebar, its material, traffic lights and fullscreen
/// behavior. Custom items retain the same views across tab and module changes.
@MainActor final class BrowserToolbar: NSObject, NSToolbarDelegate {
    static let controlsID = NSToolbarItem.Identifier("browser.controls")
    static let locationID = NSToolbarItem.Identifier("browser.location")
    static let profileID = NSToolbarItem.Identifier("browser.profile")

    // NSToolbar synchronizes item insertion/removal between matching identifiers,
    // even without customization. Each window owns its profile-specific items.
    let toolbar = NSToolbar(identifier: "BrowserToolbar." + UUID().uuidString)
    let location = BrowserLocationButton()
    private let controls: NSView
    private let profile: NSView
    private let loading: ToolbarLoadingLine
    private let editAddress: () -> Void
    private var controlsWidth: NSLayoutConstraint!
    private var addressLimit: NSLayoutConstraint!

    // Keep every item installed so the page and the address target never move.
    private weak var trackingView: NSView?
    private var trackingArea: NSTrackingArea?
    private var hideTask: Task<Void, Never>?
    private var pointerInside = false
    private var capturing = false
    private var theme = ShellTheme.native
    private var blankAddress = true
    private var locationSymbol: String?
    private(set) var revealed = false

    func trackTitlebar(in window: NSWindow) {
        guard let frame = window.contentView?.superview else { return }
        balanceAddress(in: window)
        let top = window.contentLayoutRect.maxY
        let bounds = NSRect(x: 0, y: top, width: window.frame.width, height: max(0, window.frame.height - top))
        let rect = frame.convert(bounds, from: nil)
        if trackingView !== frame || trackingArea?.rect != rect {
            stopTracking()
            trackingView = frame
            let area = NSTrackingArea(rect: rect, options: [.activeInKeyWindow, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            frame.addTrackingArea(area)
            trackingArea = area
        }
        setPointerInside(window.isKeyWindow && bounds.contains(window.mouseLocationOutsideOfEventStream))
    }

    func stopTracking() {
        if let trackingArea { trackingView?.removeTrackingArea(trackingArea) }
        trackingArea = nil
        trackingView = nil
        hideTask?.cancel()
        hideTask = nil
    }

    @objc func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === trackingArea else { return }
        setPointerInside(true)
    }

    @objc func mouseExited(with event: NSEvent) {
        guard event.trackingArea === trackingArea else { return }
        setPointerInside(false)
    }

    func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        updateVisibility()
    }

    func setCapturing(_ active: Bool) {
        capturing = active
        updateVisibility()
    }

    func apply(_ next: ShellTheme) {
        guard next != theme else { return }
        let move = next.controlsSide != theme.controlsSide
        theme = next
        if move, let i = toolbar.items.firstIndex(where: { $0.itemIdentifier == Self.controlsID }) {
            toolbar.removeItem(at: i)
            let end = toolbar.items.firstIndex { $0.itemIdentifier == Self.profileID } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Self.controlsID, at: next.controlsSide == "right" ? end : 0)
        }
        location.theme = next
        location.font = .systemFont(ofSize: next.titleSize, weight: next.buttonStyle == "beveled" ? .bold : .regular)
        updateTint()
        updateVisibility()
    }

    private func updateTint() {
        location.contentTintColor = theme.color("address_foreground") ?? theme.color("foreground")
            ?? (blankAddress ? .secondaryLabelColor : .labelColor)
    }

    private func updateVisibility() {
        hideTask?.cancel()
        hideTask = nil
        if theme.showNavigation || pointerInside || capturing || NSApp.isFullKeyboardAccessEnabled || NSWorkspace.shared.isVoiceOverEnabled {
            setRevealed(true)
        } else if revealed {
            // Bridge brief excursions across the boundary without flicker.
            hideTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.setRevealed(false)
            }
        }
    }

    private func setRevealed(_ show: Bool) {
        // A theme can reinsert the controls while the toolbar is detached.
        // Pinned controls must be visible even if AppKit skips the animation.
        if show && theme.showNavigation {
            revealed = true
            controls.alphaValue = 1
            location.backdrop.alphaValue = 1
            return
        }
        guard revealed != show else { return }
        revealed = show
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : (show ? 0.12 : 0.2)
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for view in [controls, location.backdrop] {
                view.animator().alphaValue = show ? 1 : 0
            }
        }
    }

    init(controls: NSView, profile: NSView, loading: ToolbarLoadingLine,
         editAddress: @escaping () -> Void) {
        self.controls = controls; self.profile = profile; self.loading = loading
        self.editAddress = editAddress
        super.init()
        controls.alphaValue = 0
        controls.translatesAutoresizingMaskIntoConstraints = false
        controlsWidth = controls.widthAnchor.constraint(equalToConstant: 202)
        NSLayoutConstraint.activate([controlsWidth, controls.heightAnchor.constraint(equalToConstant: 28)])
        location.backdrop.frame = location.bounds
        location.backdrop.autoresizingMask = [.width, .height]
        location.backdrop.alphaValue = 0
        location.addSubview(location.backdrop)
        location.isBordered = false
        location.font = .systemFont(ofSize: 13)
        location.lineBreakMode = .byTruncatingMiddle
        location.imagePosition = .imageLeading
        location.imageHugsTitle = true
        location.focusRingType = .exterior
        location.imageScaling = .scaleProportionallyDown
        location.target = self; location.action = #selector(openAddress)
        location.setAccessibilityLabel("Address and search")
        location.setAccessibilityHelp("Press to edit the address or search. Command L.")
        location.setAccessibilityIdentifier("browser.location")
        location.translatesAutoresizingMaskIntoConstraints = false
        let preferred = location.widthAnchor.constraint(equalToConstant: 480)
        preferred.priority = .defaultLow
        addressLimit = location.widthAnchor.constraint(lessThanOrEqualToConstant: 480)
        NSLayoutConstraint.activate([preferred, location.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            addressLimit,
            location.heightAnchor.constraint(equalToConstant: 28)])
        loading.translatesAutoresizingMaskIntoConstraints = false
        location.addSubview(loading)
        NSLayoutConstraint.activate([
            loading.leadingAnchor.constraint(equalTo: location.leadingAnchor, constant: 10),
            loading.trailingAnchor.constraint(equalTo: location.trailingAnchor, constant: -10),
            loading.bottomAnchor.constraint(equalTo: location.bottomAnchor, constant: -2),
            loading.heightAnchor.constraint(equalToConstant: 2)])
        profile.translatesAutoresizingMaskIntoConstraints = false
        profile.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        profile.heightAnchor.constraint(equalToConstant: 24).isActive = true
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Self.locationID]
        updateLocation(url: nil, title: "", icon: nil)
        updateVisibility()
    }

    @objc private func openAddress() { editAddress() }

    func setControlsWidth(_ width: CGFloat) {
        guard controlsWidth.constant != width else { return }
        controlsWidth.constant = width
        if let window = trackingView?.window { balanceAddress(in: window) }
    }

    private func balanceAddress(in window: NSWindow) {
        // Leave matching space on the right for the traffic lights and actions
        // on the left. In small windows, favor a readable domain over symmetry.
        let leading = controlsWidth.constant + 112
        let width = min(480, max(210, window.frame.width - 2 * leading))
        if addressLimit.constant != width { addressLimit.constant = width }
    }

    func setProfileVisible(_ visible: Bool) {
        let index = toolbar.items.firstIndex { $0.itemIdentifier == Self.profileID }
        guard visible != (index != nil) else { return }
        if visible {
            toolbar.insertItem(withItemIdentifier: Self.profileID, at: toolbar.items.count)
        } else if let index {
            toolbar.removeItem(at: index)
        }
    }

    func updateLocation(url: String?, title: String, icon: NSImage?) {
        let parsed = url.flatMap(URL.init(string:))
        let blank = (url ?? "").isEmpty || url == "about:blank"
        let symbol: String
        let display: String
        if blank {
            symbol = "magnifyingglass"
            display = "Search or enter an address"
        } else if url == EngineView.historyURL {
            symbol = "clock"
            display = "History"
        } else if let parsed, parsed.isFileURL {
            symbol = "doc"
            display = parsed.lastPathComponent.isEmpty ? parsed.path : parsed.lastPathComponent
        } else if let host = parsed?.host {
            symbol = "globe"
            let scheme = parsed?.scheme?.lowercased()
            let prefix = scheme == "https" ? "" : scheme.map { $0 + "://" } ?? ""
            display = prefix + host + (parsed?.port.map { ":\($0)" } ?? "")
        } else {
            symbol = "doc"
            display = parsed?.scheme == "data" ? "Data URL" : (url ?? title)
        }
        if display != location.title { location.title = display }
        if blankAddress != blank || locationSymbol == nil {
            blankAddress = blank
            updateTint()
        }
        let tooltip = blank ? "Search or enter an address (⌘L)"
            : [title, url].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        if location.toolTip != tooltip { location.toolTip = tooltip }
        location.setAccessibilityValue(blank ? "" : url)
        // A path or title change doesn't need a fresh symbol and toolbar layout.
        let nextSymbol = symbol == "globe" && icon != nil ? nil : symbol
        if let nextSymbol, locationSymbol == nextSymbol { return }
        locationSymbol = nextSymbol
        let favicon = symbol == "globe" ? icon?.copy() as? NSImage : nil
        let image = favicon ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        if favicon != nil { image?.size = NSSize(width: 16, height: 16) }
        location.image = image
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        theme.controlsSide == "right"
            ? [.flexibleSpace, Self.locationID, .flexibleSpace, Self.controlsID]
            : [Self.controlsID, .flexibleSpace, Self.locationID, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Self.profileID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.isBordered = false
        switch identifier {
        case Self.controlsID: item.view = controls; item.label = "Browser controls"
        case Self.locationID: item.view = location; item.label = "Address and search"
        case Self.profileID:
            // This is a status indicator, with no action for AppKit to validate.
            item.autovalidates = false
            item.isEnabled = true
            item.view = profile
            item.label = "Profile"
        default: return nil
        }
        item.visibilityPriority = identifier == Self.controlsID ? .standard : .high
        return item
    }
}

/// One native button owns the whole address target, including its focus ring.
/// The field-shaped background distinguishes it from the toolbar's commands.
@MainActor final class BrowserLocationButton: NSButton {
    final class Backdrop: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let location = superview as? BrowserLocationButton else { return }
            let path = location.outline
            (location.theme.color("border") ?? .separatorColor).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }
    var theme = ShellTheme.native {
        didSet { needsDisplay = true; backdrop.needsDisplay = true }
    }
    let backdrop = Backdrop()
    private var hoverArea: NSTrackingArea?
    private var hovered = false

    private var outline: NSBezierPath {
        let radius = theme == .native ? 9 : theme.cornerRadius
        return NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: radius, yRadius: radius)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        if let window { hovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let path = outline
        if let fill = theme.color("address_background") {
            fill.setFill()
            path.fill()
            if theme.buttonStyle == "beveled" {
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSGradient(starting: .black.withAlphaComponent(0.25), ending: .clear)?
                    .draw(in: NSRect(x: 0, y: bounds.height - 5, width: bounds.width, height: 5), angle: -90)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let hover = hovered && window?.isKeyWindow == true
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.15 : hover ? 0.08 : 0).setFill()
        path.fill()
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if highContrast { NSColor.secondaryLabelColor.setStroke(); path.lineWidth = 1.5; path.stroke() }
        super.draw(dirtyRect)
    }

    override func drawFocusRingMask() { outline.fill() }
    override var focusRingMaskBounds: NSRect { bounds }
}

extension Profile {
    /// Preserve a custom emoji, or give a profile without artwork its own initial.
    @MainActor var toolbarMark: NSImage {
        let symbol = icon?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let initial = name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).uppercased()
        let text = (symbol.isEmpty ? (initial.isEmpty ? "?" : initial) : String(symbol.prefix(1))) as NSString
        let tint = color ?? .controlAccentColor
        return NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            if symbol.isEmpty {
                tint.withAlphaComponent(0.26).setFill()
                NSBezierPath(ovalIn: rect).fill()
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: symbol.isEmpty ? 12 : 17, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                      withAttributes: attributes)
            return true
        }
    }
}
