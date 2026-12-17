import BowserSurfaceKit
import WebKit

/// WebKit aggregates output across frames and Web Audio. The public playback
/// state also includes silent videos, so it cannot drive a speaker indicator.
@MainActor
final class TabAudioObservation: NSObject {
    private static let key = "_isPlayingAudio"
    private weak var webView: WKWebView?
    private let id: UInt64

    init?(_ view: WKWebView, id: UInt64) {
        guard view.responds(to: NSSelectorFromString(Self.key)) else { return nil }
        self.id = id
        webView = view
        super.init()
        view.addObserver(self, forKeyPath: Self.key, options: [.initial, .new], context: nil)
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                           change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        Task { @MainActor [weak self] in
            guard let self, let webView else { return }
            let playing = webView.value(forKey: Self.key) as? Bool == true
            let services = SurfaceServices.shared
            guard services.audibleTabs.contains(id) != playing else { return }
            if playing { services.audibleTabs.insert(id) }
            else { services.audibleTabs.remove(id) }
        }
    }

    func invalidate() {
        webView?.removeObserver(self, forKeyPath: Self.key)
        webView = nil
        if SurfaceServices.shared.audibleTabs.contains(id) { SurfaceServices.shared.audibleTabs.remove(id) }
    }
}
