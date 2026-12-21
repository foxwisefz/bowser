import AppKit

/// Manual capture lasts until toggled off or the app quits. Automatic detection
/// is deliberately limited to the public SharePlay window-sharing signal.
struct CaptureModeState {
    private(set) var manual = false
    private(set) var sharing = false
    private var dismissedSharing = false
    var automatic = false {
        didSet { if oldValue != automatic { dismissedSharing = false } }
    }
    var isEnabled: Bool { manual || (automatic && sharing && !dismissedSharing) }
    // Keep History privacy independent of whether the user hides browser chrome.
    var pausesHistoryCapture: Bool { manual || sharing }

    mutating func updateSharing(_ active: Bool) {
        sharing = active
        if !active { dismissedSharing = false }
    }

    mutating func toggle() {
        if isEnabled {
            manual = false
            dismissedSharing = sharing
        } else {
            manual = true
        }
    }
}

@MainActor
final class CaptureMode: NSObject, NSMenuItemValidation {
    static let shared = CaptureMode()
    private static let automaticKey = "automaticCaptureModeWhileSharing"
    private let defaults: UserDefaults
    private var state = CaptureModeState()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        state.automatic = defaults.bool(forKey: Self.automaticKey)
    }

    var pausesHistoryCapture: Bool { state.pausesHistoryCapture }
    private var timer: Timer?
    var isEnabled: Bool { state.isEnabled }

    func register(_ browser: BrowserWindowController) {
        if timer == nil {
            // Read-only AppKit state; no screen capture or Accessibility access.
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSharing() }
            }
        }
        refreshSharing()
        browser.setCaptureMode(isEnabled)
    }

    func refreshSharing() {
        let before = isEnabled
        state.updateSharing(BrowserWindowController.all.contains { $0.window?.hasActiveWindowSharingSession == true })
        if before != isEnabled { apply() }
        if BrowserWindowController.all.isEmpty { timer?.invalidate(); timer = nil }
    }

    @objc func toggleCaptureMode(_ sender: Any? = nil) {
        state.toggle()
        apply()
    }

    @objc func toggleAutomaticCaptureMode(_ sender: Any? = nil) {
        let before = isEnabled
        state.automatic.toggle()
        defaults.set(state.automatic, forKey: Self.automaticKey)
        if before != isEnabled { apply() }
    }

    private func apply() {
        if isEnabled { CommandBar.shared.hide() }
        for browser in BrowserWindowController.all { browser.setCaptureMode(isEnabled) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleCaptureMode(_:)): item.state = isEnabled ? .on : .off
        case #selector(toggleAutomaticCaptureMode(_:)): item.state = state.automatic ? .on : .off
        default: return false
        }
        return true
    }
}
