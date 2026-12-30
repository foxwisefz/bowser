import WebKit

/// Read a rendered, browser-defined view with the invoking tab's WebKit
/// session. Credentials never leave WebKit. Callers provide no request headers.
@MainActor final class SiteSessionReader: NSObject, WKNavigationDelegate {
    enum Failure: Error { case signedOut, unavailable }
    private let service: SiteService
    private var failure: Failure?

    private let signedOut: (URL) -> Bool
    init(service: SiteService, signedOut: @escaping (URL) -> Bool) {
        self.service = service
        self.signedOut = signedOut
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload else {
            return decisionHandler(.cancel)
        }
        if let destination = action.request.url, signedOut(destination) {
            failure = .signedOut
            return decisionHandler(.cancel)
        }
        guard action.request.httpMethod == "GET", service.accepts(action.request.url, host: service.website) else {
            failure = .unavailable
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if failure == nil { failure = .unavailable }
    }

    func read<Value: Decodable>(_ type: Value.Type, from url: URL, store: WKWebsiteDataStore,
                                ready: (URL) -> Bool, script: String, background: Bool = false,
                                refineList: (@MainActor (WKWebView, Value) async throws -> Value)? = nil) async throws -> (URL, Value) {
        guard service.accepts(url, host: service.website) else { throw Failure.unavailable }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        if background { config.preferences.inactiveSchedulingPolicy = .none }
        if refineList != nil {
            config.userContentController.addUserScript(WKUserScript(source: ListOperation.observer,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        config.mediaTypesRequiringUserActionForPlayback = .all
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1440, height: 1100), configuration: config)
        if background { page.customUserAgent = SafariUserAgent.current }
        page.navigationDelegate = self
        defer { page.navigationDelegate = nil; page.stopLoading() }
        page.load(URLRequest(url: url, timeoutInterval: 15))
        var previous: String?
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(250))
            if let failure { throw failure }
            if let url = page.url, signedOut(url) { throw Failure.signedOut }
            guard let current = page.url, service.accepts(current, host: service.website),
                  ready(current) else { continue }
            let json: String? = await withCheckedContinuation { continuation in
                page.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                    continuation.resume(returning: (try? result.get() as? String) ?? nil)
                }
            }
            try Task.checkCancellation()
            guard let json, page.url == current else { previous = nil; continue }
            if json == previous {
                var value = try JSONDecoder().decode(type, from: Data(json.utf8))
                if let refineList { value = try await refineList(page, value) }
                try Task.checkCancellation()
                guard current == page.url, failure == nil else { throw Failure.unavailable }
                return (current, value)
            }
            previous = json
        }
        throw Failure.unavailable
    }
}
