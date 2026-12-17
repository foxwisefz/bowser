import Foundation
import WebKit

/// A recipe contains no sample rows, page code, request headers, or response bodies.
struct LearnedList: Codable, Equatable, Identifiable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        let title: String
        let url: URL
        var state: String?
        var needsReview: Bool?
    }
    struct Candidate: Codable, Sendable {
        let kind: String
        let heading: String
        let rows: [Row]
        var filters: [String: String]?
        var operation: ListOperation?
        var key: String { kind + "|" + heading }
    }
    struct Snapshot: Decodable, Sendable {
        let lists: [Candidate]
        let feeds: [URL]
        let activity: Int
        let interacted: Bool
    }
    let id: UUID
    var name: String
    let page: URL
    let kind: String
    let heading: String
    let route: String
    var feed: LearnedFeed?
    var operation: ListOperation?
    var verified: Date
    var automatic: Bool?
    var runs = 0
    var needsReview = false
    var filters: [String: String]?

    static func normalize(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func matches(_ query: String) -> Bool {
        let text = Self.normalize(query)
        return [name, "show " + name, "show me " + name].contains { Self.normalize($0) == text }
    }

    @MainActor static func permitted(_ url: URL, from page: URL) -> Bool {
        guard page.port == nil, page.host != nil, AskReader.allowed(url, from: page),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let fields = parts.queryItems ?? []
        guard fields.allSatisfy({ item in
            let name = item.name.lowercased()
            return ["page","q","query","search","status","state","author","sort","order","filter","label","type","user_filter","category","tag","view","tab","assignee","lang","limit","offset"].contains(name)
                && (item.value?.count ?? 0) <= 120
        }) else { return false }
        let address = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        return address.range(of: #"(?i)(?:[a-z0-9_-]{48,}|(?:^|[/?&#=])(signout|login|logout|reset|key|session|secret|invite|auth|token|verify|checkout|subscribe|unsubscribe|approve|delete|remove|accept|decline|merge|deploy|send|cancel|publish|purchase|revoke|confirm)(?:$|[/?&#=]))"#, options: .regularExpression) == nil
    }

    // Infer a common parent path, allowing entirely new item IDs and slugs.
    static func route(_ rows: [Row]) -> String {
        guard let first = rows.first else { return "/" }
        var parts = Array(first.url.pathComponents.dropFirst().dropLast())
        for row in rows.dropFirst() {
            let path = row.url.pathComponents.dropFirst().dropLast()
            parts = zip(parts, path).prefix { $0 == $1 }.map { $0.0 }
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/") + "/"
    }

    @MainActor static func clean(_ rows: [Row], page: URL, route: String = "/") -> [Row] {
        var seen = Set<URL>()
        return rows.filter {
            !$0.title.isEmpty && $0.title.count <= 240 && $0.url != page &&
            $0.url.path.hasPrefix(route) && permitted($0.url, from: page) && seen.insert($0.url).inserted
        }
    }

    static func agrees(_ sample: [Row], _ fresh: [Row]) -> Bool {
        guard sample.count >= 2, fresh.count >= 2 else { return false }
        // Require the whole demonstrated set. An unfiltered superset can
        // overlap nearly every row and still be the wrong operation.
        return Set(sample.map(\.url)) == Set(fresh.map(\.url))
    }

    func readScript() throws -> String {
        let identity = String(decoding: try JSONEncoder().encode([kind,heading]), as: UTF8.self)
        // Wait for this region even when the shell renders a different list first.
        return "(() => { const verifyFilters = true;" + Self.grouping + """
        const [kind, heading] = \(identity)
        const matches = lists.filter(l=>l.kind === kind && l.heading === heading)
        return matches.length ? JSON.stringify(matches) : null})()
        """
    }

    @MainActor func region(_ lists: [Candidate]) throws -> Candidate {
        let matches = lists.filter { $0.kind == kind && $0.heading == heading }.compactMap { candidate -> Candidate? in
            let rows = Self.clean(candidate.rows, page: page, route: route)
            guard !rows.isEmpty else { return nil }
            return Candidate(kind: kind, heading: heading, rows: rows, filters: candidate.filters)
        }
        guard matches.count == 1 else { throw SiteActionError.incomplete }
        return matches[0]
    }

    @MainActor func renderedRegion(_ store: WKWebsiteDataStore) async throws -> Candidate {
        guard let host = page.host, Self.permitted(page, from: page) else { throw SiteActionError.permission }
        let reader = SiteSessionReader(service: .init(website: host, api: host), signedOut: { _ in false })
        let (_, lists) = try await reader.read([Candidate].self, from: page, store: store, ready: { $0 == page },
                                               script: try readScript(), refineList: { web, candidates in
            let visible = try self.region(candidates)
            let match = await ListOperation.match(web, sample: visible.rows)
            var region = try self.enrich(visible, using: match)
            if !Task.isCancelled, let mapping = region.operation, let address = match?.endpoint,
               let endpoint = URL(string: address), store.isPersistent,
               ListRead.allowed(endpoint, page: self.page) {
                let read = ListRead(endpoint: endpoint, source: self.page)
                if let rows = try? await read.read(web, list: self, mapping: mapping, verify: true),
                   rows.count >= 2,
                   rows.count == region.rows.count, rows.allSatisfy(region.rows.contains) {
                    region.operation?.direct = read
                }
            }
            return [region]
        })
        return lists[0]
    }

    func enrich(_ visible: Candidate, using match: ListOperation.Match?) throws -> Candidate {
        guard let match, match.urls == visible.rows.map({ $0.url.absoluteString }),
              match.states.count == visible.rows.count,
              operation?.fields == match.schema || (operation == nil && visible.rows.count >= 2) else {
            if operation?.state != nil || operation?.review != nil { throw SiteActionError.incomplete }
            return visible
        }
        if let key = filters?["state"] ?? filters?["status"], match.schema.state != nil,
           !match.states.allSatisfy({ Self.normalize($0) == Self.normalize(key) }) {
            throw SiteActionError.incomplete
        }
        let rows = visible.rows.enumerated().map { index, row in
            let state = match.states[index]
            return Row(title: row.title, url: row.url, state: state.isEmpty ? nil : state,
                       needsReview: match.reviews.indices.contains(index) ? match.reviews[index] : nil)
        }
        return Candidate(kind: visible.kind, heading: visible.heading, rows: rows,
                         filters: visible.filters, operation: match.schema)
    }

    @MainActor func rendered(_ store: WKWebsiteDataStore) async throws -> [Row] {
        try await renderedRegion(store).rows
    }

    @MainActor func liveRegion(_ store: WKWebsiteDataStore) async throws -> Candidate {
        try Task.checkCancellation()
        if !needsReview, store.isPersistent, let mapping = operation, let read = mapping.direct,
           let rows = try? await read.execute(store, list: self, mapping: mapping) {
            // Only state/status have independent row-level evidence in this mapping.
            let checked = (filters ?? [:]).filter { ["state", "status"].contains($0.key) &&
                rows.allSatisfy { $0.state != nil } }
            return Candidate(kind: kind, heading: heading, rows: rows, filters: checked, operation: mapping)
        }
        try Task.checkCancellation()
        return try await renderedRegion(store)
    }

    @MainActor func run(_ store: WKWebsiteDataStore) async throws -> [Row] {
        if operation?.state == nil, operation?.review == nil, let feed, let rows = try? await feed.read(page: page, route: route), !rows.isEmpty { return rows }
        try Task.checkCancellation()
        return try await liveRegion(store).rows
    }

    @MainActor static func inspect(_ web: WKWebView) async throws -> Snapshot {
        guard let page = web.url, permitted(page, from: page), web.configuration.websiteDataStore.isPersistent else {
            throw SiteActionError.permission
        }
        let json: String? = await withCheckedContinuation { completion in
            web.evaluateJavaScript(inspectScript, in: nil, in: .defaultClient) { result in
                completion.resume(returning: (try? result.get() as? String) ?? nil)
            }
        }
        guard page == web.url, let json else { throw SiteActionError.incomplete }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        let lists = snapshot.lists.compactMap { list -> Candidate? in
            let rows = clean(list.rows, page: page)
            return rows.count >= 2 ? Candidate(kind: list.kind, heading: list.heading, rows: rows) : nil
        }
        return Snapshot(lists: lists, feeds: snapshot.feeds.filter { permitted($0, from: page) }, activity: snapshot.activity, interacted: snapshot.interacted)
    }

    // Correlate a trusted gesture with subsequent activity in the same
    // document. Never collect input values, selectors or request contents.
    static let begin = #"""
    (() => {
      globalThis.__bowserDemo?.stop()
      const record = {time: null}
      const mark = e => { if (e.isTrusted) record.time = performance.now() }
      const stop = () => {
        for (const type of ['click','change','submit']) removeEventListener(type,mark,true)
        clearTimeout(timer)
        if (globalThis.__bowserDemo === record) delete globalThis.__bowserDemo
      }
      const timer = setTimeout(stop,180000)
      record.stop = stop
      globalThis.__bowserDemo = record
      for (const type of ['click','change','submit']) addEventListener(type,mark,true)
      return true
    })()
    """#

    static let inspectScript = "(() => {" + grouping + #"""
        const declared = [...document.querySelectorAll('link[rel~="alternate"][type*="json"][href],a[type="application/json"][href]')]
          .map(a=>a.href).filter(h=>h.startsWith(location.origin+'/')).slice(0,8)
        const since = globalThis.__bowserDemo?.time
        const recent = performance.getEntriesByType('resource').slice(-256)
          .filter(r=>r.startTime >= (since ?? 0) && ['fetch','xmlhttprequest'].includes(r.initiatorType) && r.name.startsWith(location.origin+'/'))
        const used = new Set(recent.map(r=>r.name))
        const feeds = [...new Set(declared)].sort((a,b)=>Number(used.has(b))-Number(used.has(a)))
        return JSON.stringify({lists,feeds,activity:recent.length,interacted:since != null})
    })()
    """#

    private static let grouping = #"""
        const text = el => (el?.innerText || '').trim().replace(/\s+/g,' ').slice(0,240)
        // Capture labels only for list filters reflected in the URL. Prefer
        // per-row evidence and reject mixed rows even if a control is selected.
        const evidence = (container, items) => {
          const aliases = {
            state:['state','status'], status:['state','status'], author:['author','creator','created by'],
            user_filter:['author','creator','created by'], assignee:['assigned to','assignee'],
            category:['category'], type:['type'], label:['label'], tag:['tag']
          }
          const labels = {}
          const visible = el => el?.getClientRects().length && el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})
          const headers = [...(container.tHead?.rows[0]?.cells || container.querySelectorAll('[role=columnheader]'))]
          for (const [key,raw] of new URLSearchParams(location.search)) {
            if (!Object.hasOwn(aliases,key) || !raw) continue
            const names = aliases[key]
            const index = headers.findIndex(h=>names.includes(text(h).toLowerCase()))
            const values = items.map(row=>{
              const cell = index < 0 ? null : (row.cells || row.querySelectorAll('[role=cell],[role=gridcell]'))[index]
              if (visible(cell)) return text(cell)
              if (names.includes('author')) {
                const author = row.querySelector('a[rel~=author],[itemprop=author]')
                if (visible(author)) return text(author)
                const line = row.innerText.split(/[\n\t]/).find(s=>/^.{2,60}\s+[#№]\d+\b/.test(s.trim()))
                if (line) return line.trim().split(/\s+[#№]\d+\b/)[0]
              }
              if (names.includes('state')) {
                const state = row.innerText.split(/[\n\t]/).find(s=>/^(open|merged|declined|closed|draft|pending|resolved|active)$/i.test(s.trim()))
                if (state) return state.trim()
              }
              return ''
            })
            let label = ''
            if (values.some(Boolean)) {
              if (values.some(v=>v!==values[0])) continue
              label = values[0]
            } else {
              const selects = [...document.querySelectorAll('select[name]')].filter(el=>
                visible(el) && el.name===key && el.value===raw && el.selectedOptions.length===1)
              if (selects.length===1) label=selects[0].selectedOptions[0].label.trim()
            }
            if (label && label.length<=64 && !label.includes('@')) labels[key]=label
          }
          return labels
        }
        const groups = new Map(), lists = [], nodes = new Map()
        const generic = /^(?:read(?: more| article| post)?|learn more|view(?: details| more)?|open|details|continue reading|more)[ .…→›»]*$/i
        const label = (a,item) => {
          const direct = text(a)
          if (!generic.test(direct)) return direct
          const headings = [...item.querySelectorAll('h1,h2,h3,h4,h5,[role=heading]')].map(text)
          const aria = (a.getAttribute('aria-label') || a.title || '').trim()
          const lines = item.innerText.split(/\n|\t/).map(s=>s.trim()).filter(Boolean).slice(0,5)
          const date = text(item.querySelector('time'))
          const beforeDate = date && lines.indexOf(date)>0 ? lines[lines.indexOf(date)-1] : text(item.querySelector('time')?.previousElementSibling)
          const words = new Set(a.pathname.toLowerCase().split(/[\/_.-]/).filter(w=>w.length>2))
          const rank = t => 8*new Set(t.toLowerCase().split(/\s+/).filter(w=>words.has(w))).size +
            (t===beforeDate ? 14 : 0) +
            (headings.includes(t) ? 4 : 0) + (t===aria ? 3 : 0) - (t.length>130 ? 15 : 0)
          return [...headings,aria,beforeDate,...lines].filter(t=>t && !generic.test(t)).sort((a,b)=>rank(b)-rank(a))[0]?.slice(0,240) || ''
        }
        const selector = 'tr,[role=row],article,[role=article],li,[role=listitem],[role=option]'
        for (const item of Array.from(document.querySelectorAll(selector)).slice(0,800)) {
          if (item.closest('nav,header,footer,aside,thead,form,[role=navigation],[hidden],[aria-hidden=true],[contenteditable=true]') ||
              !item.getClientRects().length || !item.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue
          const container = item.closest('table,[role=grid],[role=table],[role=feed],ul,ol,[role=list]') || item.parentElement
          if (!container) continue
          const anchors = [...item.querySelectorAll('a[href]')].slice(0,30).filter(a =>
             a.closest(selector) === item && !a.hasAttribute('download') && a.origin === location.origin &&
             a.href !== location.href && a.href.length < 2048 && a.getClientRects().length && text(a).length >= 2)
          const score = a => Math.min(label(a,item).length,90) + (a.closest('h1,h2,h3,h4,[role=heading]') ? 120 : 0)
          const a = anchors.sort((a,b)=>score(b)-score(a))[0]
          if (!a || !label(a,item)) continue
          if (!groups.has(container)) groups.set(container,[])
          const rows = groups.get(container)
          if (rows.length < 50) {
            const row={title:label(a,item),url:a.href}
            rows.push(row)
            nodes.set(row,item)
          }
        }
        // Card grids often use only divs. Infer siblings from their parent
        // and require a heading link to avoid sweeping up unrelated controls.
        for (const a of Array.from(document.querySelectorAll('main :is(h2,h3,h4) a[href], [role=main] :is(h2,h3,h4) a[href]')).slice(0,200)) {
          if (a.closest(selector + ',nav,header,footer,aside,form,[hidden],[aria-hidden=true]') ||
              a.origin !== location.origin || !text(a) || !a.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue
          let el = a.parentElement
          for (let depth=0; depth<5 && el?.parentElement; depth++, el=el.parentElement) {
            const parent = el.parentElement
            if (parent.children.length < 2 || parent.children.length > 500) continue
            if (![...parent.children].some(s=>s!==el && s.localName===el.localName && s.querySelector('h2 a,h3 a,h4 a'))) continue
            if (!groups.has(parent)) groups.set(parent,[])
            const rows=groups.get(parent)
            if (rows.length<50) {
              const row={title:text(a),url:a.href}
              rows.push(row)
              nodes.set(row,el)
            }
            break
          }
        }
        for (const [el,rows] of groups) {
          const section = el.closest('section,main,[role=main]')
          const before = el.previousElementSibling
          const heading = (el.getAttribute('aria-label') || text(el.querySelector('caption,thead th')) ||
            (before?.matches('h1,h2,h3,h4') ? text(before) : '') ||
            text(section?.querySelector('h1,h2,h3')) || text(document.querySelector('h1')) || '')
            .replace(/\s*\(\d+\)\s*$/,'').slice(0,72)
          const filters = typeof verifyFilters !== 'undefined' && verifyFilters ? evidence(el,rows.map(r=>nodes.get(r))) : undefined
          lists.push({kind:el.getAttribute('role') || el.localName,heading,rows,filters})
          if (lists.length >= 12) break
        }
    """#
}
