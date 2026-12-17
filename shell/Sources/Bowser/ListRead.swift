import WebKit

/// A fixed list resource. Parameters are copied only from the verified page,
/// never from a prompt, a model response, or an arbitrary network request.
struct ListRead: Codable, Equatable, Sendable {
    let endpoint: URL
    let source: URL

    @MainActor static func allowed(_ url: URL, page: URL) -> Bool {
        guard LearnedList.permitted(url, from: page), ListSuggestions.eligible(page),
              url.fragment == nil, url != page,
              let api = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let view = URLComponents(url: page, resolvingAgainstBaseURL: false),
              api.percentEncodedPath.range(of: #"^/api/(?:v[0-9]{1,3}/)?[a-zA-Z][a-zA-Z0-9_-]{0,39}(?:/[a-zA-Z0-9_-]{1,40})*/?$"#, options: .regularExpression) != nil,
              !page.pathComponents.dropFirst().isEmpty else { return false }
        // Require the resource path to be the one the user already visited.
        var path = Array(url.pathComponents.dropFirst(2))
        if path.first?.range(of: #"^v[0-9]{1,3}$"#, options: .regularExpression) != nil { path.removeFirst() }
        guard path == Array(page.pathComponents.dropFirst()) else { return false }
        let items = api.queryItems ?? []
        let keys = ["state","status","author","assignee","user_filter","category","type","tag","label","sort","order"]
        return items.count == (view.queryItems ?? []).count &&
            Set(items.map(\.name)).count == items.count &&
            items.allSatisfy { item in
                keys.contains(item.name) && view.queryItems?.contains(item) == true &&
                item.value?.range(of: #"^[\p{L}0-9 _-]{1,40}$"#, options: .regularExpression) != nil
            }
    }

    // Use the profile's WebKit cookie policy. Network data never passes through
    // page-world JavaScript. Only the fields needed for this list leave WebKit.
    static let script = #"""
    if (location.origin !== origin || new URL(endpoint).origin !== origin) return null
    if (verify && !performance.getEntriesByName(endpoint,'resource').some(e =>
        ['fetch','xmlhttprequest'].includes(e.initiatorType))) return null
    const response = await fetch(endpoint,{method:'GET',credentials:'same-origin',mode:'same-origin',
      redirect:'error',cache:'no-store',referrerPolicy:'no-referrer',signal:AbortSignal.timeout(4000),
      headers:{Accept:'application/json'}})
    if (response.status!==200 || response.redirected || response.url!==endpoint ||
        !/^application\/(?:[\w.-]+\+)?json(?:\s*;|$)/i.test(response.headers.get('content-type')) ||
        Number(response.headers.get('content-length'))>524288 || !response.body) return null
    const reader=response.body.getReader(), decoder=new TextDecoder()
    let size=0,text=''
    for (;;) {
      const {done,value}=await reader.read()
      if(done) break
      size+=value.byteLength
      if(size>524288) { reader.cancel(); return null }
      text+=decoder.decode(value,{stream:true})
    }
    const result=JSON.parse(text+decoder.decode())
    const items=collection?result[collection]:result
    if(!Array.isArray(items)||!items.length||items.length>80) return null
    const rows=[]
    for(const r of items) {
      const href=link==='links.html.href'?r.links?.html?.href:r[link]
      if(typeof href!=='string'||typeof r[title]!=='string') return null
      if(state && (typeof r[state]!=='string'||!/^[a-zA-Z][a-zA-Z _-]{0,31}$/.test(r[state]))) return null
      if(review && typeof r[review]!=='boolean') return null
      rows.push({url:new URL(href,source).href,title:r[title].trim().replace(/\s+/g,' '),
        state:state?r[state].trim().toLowerCase():null,needsReview:review?r[review]:null})
    }
    return JSON.stringify(rows)
    """#

    // When no site tab is open, give the isolated fetch an empty document
    // in the same profile. No site HTML, scripts or subresources are loaded.
    @MainActor func execute(_ store: WKWebsiteDataStore, list: LearnedList,
                            mapping: ListOperation) async throws -> [LearnedList.Row] {
        guard store.isPersistent, source == list.page, Self.allowed(endpoint, page: source) else {
            throw SiteActionError.permission
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: config)
        defer { web.stopLoading() }
        web.loadHTMLString("<!doctype html><title></title>", baseURL: source)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(20))
            if !web.isLoading && web.url == source {
                return try await read(web, list: list, mapping: mapping, verify: false)
            }
        }
        throw SiteActionError.unavailable
    }

    @MainActor func read(_ web: WKWebView, list: LearnedList, mapping: ListOperation,
                         verify: Bool) async throws -> [LearnedList.Row] {
        try Task.checkCancellation()
        guard source == list.page, Self.allowed(endpoint, page: source),
              let host = source.host, let current = web.url,
              SiteService(website: host, api: host).accepts(current, host: host),
              !verify || current == source else { throw SiteActionError.permission }
        let args = ["origin":"https://" + host, "endpoint":endpoint.absoluteString,
                    "source":source.absoluteString,"collection":mapping.collection,"title":mapping.title,
                    "link":mapping.link,"state":mapping.state ?? "","review":mapping.review ?? "",
                    "verify":verify] as [String: Any]
        let result = try await web.callAsyncJavaScript(Self.script, arguments: args, in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        guard web.url == current, let json = result as? String, json.utf8.count <= 524288 else {
            throw SiteActionError.incomplete
        }
        let rows = try JSONDecoder().decode([LearnedList.Row].self, from: Data(json.utf8))
        guard !rows.isEmpty, rows.count <= 80,
              LearnedList.clean(rows, page: source, route: list.route).count == rows.count else {
            throw SiteActionError.incomplete
        }
        let query = URLComponents(url: source, resolvingAgainstBaseURL: false)?.queryItems
        let stateValue = query?.first { ["state","status"].contains($0.name) }?.value
        for state in [list.filters?["state"], list.filters?["status"], stateValue].compactMap({ $0 }) {
            guard rows.allSatisfy({ $0.state == LearnedList.normalize(state) }) else { throw SiteActionError.incomplete }
        }
        return rows
    }
}
