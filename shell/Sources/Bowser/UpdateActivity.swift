import AppKit

/// One status window per check. A manual request can join a background check.
@MainActor final class UpdateActivity: NSObject {
    private(set) var window: NSWindow?
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let bar = NSProgressIndicator()
    private let action = NSButton()
    private var handler: (() -> Void)?
    private(set) var downloading = false
    private(set) var received: Int64 = 0
    private(set) var total: Int64 = 0
    var visible: Bool { window?.isVisible == true }
    var cancel: (() -> Void)?
    var retry: (() -> Void)?

    func show() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 426, height: 166),
                                 styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            panel.title = "Bowser Update"
            panel.isReleasedWhenClosed = false
            panel.center()
            heading.font = .systemFont(ofSize: 16, weight: .semibold)
            heading.frame = NSRect(x: 22, y: 119, width: 382, height: 24)
            heading.lineBreakMode = .byTruncatingTail
            detail.textColor = .secondaryLabelColor
            detail.frame = NSRect(x: 22, y: 43, width: 382, height: 43)
            bar.frame = NSRect(x: 24, y: 93, width: 378, height: 16)
            bar.style = .bar
            action.bezelStyle = .rounded
            action.frame = NSRect(x: 286, y: 10, width: 126, height: 32)
            action.target = self
            action.action = #selector(performAction)
            for view in [heading, bar, detail, action] { panel.contentView?.addSubview(view) }
            window = panel
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func performAction() { handler?() }

    func status(_ title: String, _ text: String, cancellable: Bool = false) {
        downloading = false
        heading.stringValue = title
        detail.stringValue = text
        bar.isHidden = false
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        action.title = cancellable ? "Cancel" : "Hide"
        handler = cancellable ? cancel : { [weak self] in self?.window?.orderOut(nil) }
    }

    func beginDownload(_ release: UpdateRelease) {
        status("Downloading Bowser " + release.version, "", cancellable: true)
        downloading = true
        total = release.bytes
        received = 0
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        bar.maxValue = Double(total)
        advance(0)
    }

    func advance(_ bytes: Int64) {
        guard downloading, bytes >= received, bytes <= total else { return }
        received = bytes
        bar.doubleValue = Double(bytes)
        let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        detail.stringValue = "\(done) of \(size)  ·  \(bytes * 100 / total)%"
    }

    func finish(_ title: String = "", _ text: String = "", canRetry: Bool = false) {
        downloading = false
        bar.stopAnimation(nil)
        bar.isHidden = true
        guard visible, !title.isEmpty else { window?.orderOut(nil); return }
        heading.stringValue = title
        detail.stringValue = text
        action.title = canRetry ? "Try Again" : "Done"
        handler = canRetry ? retry : { [weak self] in self?.window?.orderOut(nil) }
    }
}
