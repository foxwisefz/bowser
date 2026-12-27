import WebKit

@MainActor
final class WatchCollector: NSObject, WKNavigationDelegate {
    struct Row: Decodable {
        let url, title, body, metrics: String
        let published: Double?
        let media: [String]
    }

    static let socialScript = #"""
JSON.stringify(
[...document.querySelectorAll('article[data-testid="tweet"]')].flatMap(a=>{
 const t=a.querySelector("time"), path=t?.closest("a")?.pathname, match=path?.match(/^\/(\w+)\/status\/(\d+)$/);
 if(!match||a.closest('[data-testid="placementTracking"]'))return [];
 const body=a.querySelector('[data-testid="tweetText"]')?.textContent||'';
 const stats=(a.querySelector('[role=group]')?.ariaLabel||'').match(/[0-9][0-9,.]*\s+(?:replies|reply|reposts?|likes?|bookmarks?|views?)/gi)||[];
 const views=a.innerText.match(/([\d,.]+[KMB]?)\s+Views\b/i);
 if(views&&!stats.some(s=>/views/i.test(s)))stats.push(views[1]+" views");
 const media=Array.from(a.querySelectorAll('video,img[src*="pbs.twimg.com/media/"]'),e=>e.poster||e.src).filter(s=>s?.startsWith("https://pbs.twimg.com/"));
 return [{url:"https://x.com/"+match[1]+"/status/"+match[2],title:"@"+match[1],body:body||"Media post",published:Date.parse(t.dateTime)/1000,metrics:stats.join(" · "),media,context:a.querySelector('[data-testid="socialContext"]')?.innerText||''}];
})
)
"""#
    static let pageScript = #"""
JSON.stringify([{title:document.title,url:location.href,media:[],metrics:"",
body:(document.querySelector("main")||document.body)?.innerText.trim().slice(0,30000)||""}])
"""#

    private let target: URL
    private var failure: String?
    init(target: URL) { self.target = target }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              let url = navigationAction.request.url, url.scheme == "https",
              url.host?.lowercased() == target.host?.lowercased(),
              !navigationAction.shouldPerformDownload else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
            failure = "HTTP \(response.statusCode)"
        }
        decisionHandler(navigationResponse.canShowMIMEType && failure == nil ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if failure == nil { failure = error.localizedDescription }
    }

    static func extract(_ web: WKWebView, social: Bool) async throws -> [Row] {
        let value = try await web.evaluateJavaScript(social ? socialScript : pageScript)
        return try JSONDecoder().decode([Row].self, from: Data((value as? String ?? "[]").utf8))
    }

    func collect(_ source: WatchSource, profile: Profile) async throws -> ([WatchEvent], Data?) {
        if target.host == "news.google.com", target.path == "/rss/search" {
            return (try await WatchNews.fetch(target), nil)
        }
        if source.social {
            guard WatchSource.validated(source.url) == target else { throw URLError(.badURL) }
            let events = try await WatchWorker.collect(target, store: profile.dataStore)
            return (events, nil)
        }
        return try await render(source, store: .nonPersistent())
    }

    func render(_ source: WatchSource, store: WKWebsiteDataStore) async throws -> ([WatchEvent], Data?) {
        let config = WKWebViewConfiguration()
        config.preferences.inactiveSchedulingPolicy = .none
        config.websiteDataStore = store
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1160, height: 820), configuration: config)
        web.customUserAgent = SafariUserAgent.current
        web.navigationDelegate = self
        defer { web.stopLoading(); web.navigationDelegate = nil }
        web.load(URLRequest(url: target, timeoutInterval: 30))
        var found = [String: WatchEvent]()
        let parts = target.pathComponents
        let thread = parts.contains("status")
        let search = target.path == "/search"
        var passes = 0
        for _ in 0..<48 {
            try await Task.sleep(for: .milliseconds(800))
            if let failure { throw CheckError(message: failure) }
            guard web.url?.host == target.host, source.social || !web.isLoading else { continue }
            let rows = try await Self.extract(web, social: source.social)
            if !source.social {
                guard let page = rows.first, !page.body.isEmpty, passes > 0 else { passes += 1; continue }
                let content = (page.title + " " + String(page.body.prefix(250))).lowercased()
                if ["just a moment", "access denied", "verify you are human", "checking your browser", "this page didn’t load"].contains(where: content.contains) {
                    throw CheckError(message: "Access blocked. Check the site in a tab.")
                }
                let event = WatchEvent(url: source.url, title: page.title.isEmpty ? target.host! : page.title,
                                       body: page.body, kind: "Page", captured: Date(), source: source.url)
                let options = WKSnapshotConfiguration()
                options.snapshotWidth = 800
                let image = try? await web.takeSnapshot(configuration: options)
                let jpeg = image?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
                    .representation(using: .jpeg, properties: [.compressionFactor: 0.77])
                return ([event], jpeg)
            }
            guard !rows.isEmpty else { continue }
            for row in rows {
                guard let url = URL(string: row.url), url.host == "x.com", let stamp = row.published else { continue }
                let primary = thread && url.lastPathComponent == target.lastPathComponent
                guard thread || search || row.title.lowercased() == "@" + parts[1].lowercased() else { continue }
                let kind = search ? "Mention" : thread && !primary ? "Thread" : "Post"
                let now = Date()
                let stats = row.metrics.isEmpty ? [] : [WatchReading(at: now, value: row.metrics)]
                found[row.url] = WatchEvent(url: row.url, title: row.title, body: row.body, kind: kind,
                    published: Date(timeIntervalSince1970: stamp), captured: now, media: row.media,
                    metrics: stats, source: source.url)
            }
            passes += 1
            if passes >= 7 { break }
            _ = try? await web.evaluateJavaScript("window.scrollBy(0,680)")
        }
        if !source.social { throw URLError(.timedOut) }
        guard !found.isEmpty, !thread || found.values.contains(where: { $0.kind == "Post" }) else {
            throw CheckError(message: "No matching posts. Check X sign-in and source access.")
        }
        return (Array(found.values), nil)
    }

    struct CheckError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }
}
