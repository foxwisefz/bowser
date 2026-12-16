import WebKit

/// Link IDs are scoped to one Ask run. No model-provided URLs or scripts run here.
@MainActor final class AskReader: NSObject, WKNavigationDelegate {
    struct Source: Identifiable {
        let id: URL
        let label: String
    }
    private var links = [Source]()
    private var attempts = 0
    private var active: WKWebView?
    private var expected: URL?
    private var failed = false
    private var finished = false
    private var stopped = false

    static func allowed(_ url: URL, from root: URL) -> Bool {
        guard root.scheme == "https", url.scheme == "https", let host = root.host,
              host == url.host, root.port == url.port, url.user == nil, url.password == nil,
              url.absoluteString.count <= 2048 else { return false }
        let path = (url.absoluteString.removingPercentEncoding ?? url.absoluteString).lowercased()
        return path.range(of: #"(?:^|[/?&=#._-])(?:log[-_]?out|sign[-_]?out|delete|remove|destroy|unsubscribe|revoke|accept|approve|reject|cancel|confirm|redeploy|trigger|purchase|checkout|token|access_token|password|auth|oauth|download)(?:$|[/?&=#._-])"#, options: .regularExpression) == nil
    }

    func stop() {
        stopped = true
        active?.stopLoading()
        active = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let ok = webView === active && action.targetFrame?.isMainFrame == true &&
            action.request.httpMethod == "GET" && action.request.url == expected && !action.shouldPerformDownload
        if !ok && action.targetFrame?.isMainFrame == true { failed = true }
        decisionHandler(ok ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let ok = webView === active && response.response.url == expected &&
            (200...299).contains((response.response as? HTTPURLResponse)?.statusCode ?? 0) &&
            ["text/html", "application/xhtml+xml", "text/plain"].contains(response.response.mimeType ?? "")
        if !ok { failed = true }
        decisionHandler(ok ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed = true }

    private func snapshot(_ page: WKWebView, root: URL) async throws -> [String: Any] {
        let script = """
        const links = [], seen = new Set()
        for (let i = 0; i < Math.min(document.links.length, 1500); i++) {
          const a = document.links[i]
          if (links.length >= 160) break
          if (!(a instanceof HTMLAnchorElement) || !a.href || seen.has(a.href) || a.hasAttribute('download') ||
              a.closest('[hidden],[aria-hidden=true],[inert]') || !a.getClientRects().length ||
              !a.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue
          const label = (a.innerText || a.getAttribute('aria-label') || a.title || '').trim().slice(0,100)
          if (!label || a.href.length > 2048 || a.origin !== location.origin || a.href === location.href) continue
          seen.add(a.href)
          links.push([a.href,label])
        }
        return {text:(document.body?.innerText || '').trim().slice(0,12000), links}
        """
        let (body, anchors): (String, [[String]]) = try await withCheckedThrowingContinuation { continuation in
            page.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result in
                do {
                    let data = try result.get() as? [String: Any]
                    continuation.resume(returning: (data?["text"] as? String ?? "", data?["links"] as? [[String]] ?? []))
                } catch { continuation.resume(throwing: error) }
            }
        }
        guard !stopped else { throw CancellationError() }
        var choices = [[String: Any]]()
        for pair in anchors where pair.count == 2 {
            guard let url = URL(string: pair[0]), Self.allowed(url, from: root), url != root else { continue }
            if !links.contains(where: { $0.id == url }) && links.count < 960 {
                links.append(Source(id: url, label: pair[1]))
            }
            if let index = links.firstIndex(where: { $0.id == url }) {
                choices.append(["link": index + 1, "label": pair[1]])
            }
        }
        return ["text": body, "links": choices]
    }

    func read(_ id: Int, original: WKWebView, root: URL,
              progress: (String) -> Void, visited: (Source) -> Void) async throws -> [String: Any] {
        guard !stopped, active == nil, original.url == root, root.scheme == "https" else { throw CancellationError() }
        if id == 0 {
            progress("Reading this page…")
            var result = try await snapshot(original, root: root)
            guard original.url == root else { throw CancellationError() }
            result["url"] = root.absoluteString
            return result
        }
        guard id > 0, id <= links.count, attempts < 5 else { throw URLError(.resourceUnavailable) }
        attempts += 1
        let source = links[id - 1]
        progress("Checking " + source.label + "…")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = original.configuration.websiteDataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: configuration)
        active = page
        expected = source.id
        finished = false
        failed = false
        page.navigationDelegate = self
        defer { page.navigationDelegate = nil; page.stopLoading(); active = nil }
        page.load(URLRequest(url: source.id))
        var previous = ""
        var repeats = 0
        for _ in 0..<36 {
            try await Task.sleep(for: .milliseconds(300))
            guard !stopped, !failed, original.url == root else { throw URLError(.cancelled) }
            guard finished, page.url == source.id else { continue }
            var result = try await snapshot(page, root: root)
            guard let text = result["text"] as? String, !text.isEmpty, page.url == source.id,
                  original.url == root, !failed else { continue }
            repeats = previous == text ? repeats + 1 : 0
            previous = text
            if repeats >= 3 {
                result["url"] = source.id.absoluteString
                visited(source)
                return result
            }
        }
        throw URLError(.timedOut)
    }
}
