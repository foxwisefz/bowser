import WebKit

/// A response mapping can acquire a direct read only after independent verification.
/// The page-world observer cannot authorize a request on its own.
struct ListOperation: Codable, Equatable, Sendable {
    let collection: String
    let title: String
    let link: String
    let state: String?
    var review: String?
    var direct: ListRead?

    var fields: Self {
        var copy = self
        copy.direct = nil
        return copy
    }

    static func reviewQuery(_ query: String) -> Bool {
        let phrase = LearnedList.normalize(query).trimmingCharacters(in: .punctuationCharacters)
        return phrase.range(of: #"^(?:show (?:me )?|which )?(?:prs|pull requests) (?:are )?(?:waiting for|awaiting|need|needing) my review$"#,
                            options: .regularExpression) != nil
    }

    static func reviewSources(_ lists: [LearnedList]) -> [LearnedList] {
        lists.filter { list in
            guard list.operation?.review != nil, !list.needsReview else { return false }
            return [list.name,list.page.path,list.route,list.heading].contains {
                $0.range(of: #"(?i)\b(?:prs|pull[-_ ]?requests)\b"#, options: .regularExpression) != nil
            }
        }
    }


    struct Match: Decodable {
        let schema: ListOperation
        let urls: [String]
        let states: [String]
        let reviews: [Bool]
        var endpoint: String?
    }

    // Installed only in the temporary verification view. Keep a bounded
    // projection of list-shaped JSON, never request headers or bodies.
    static let observer = #"""
    (() => {
      const batches = []
      const own = url => {
        try { const u=new URL(url); return u.protocol==='https:' && u.origin===location.origin }
        catch { return false }
      }
      const json = type => /^application\/(?:[\w.-]+\+)?json(?:\s*;|$)/i.test(type||'')
      const array = (rows,collection,endpoint) => {
        if (!Array.isArray(rows)||!rows.length||rows.length>80||batches.length>=8) return
        const mapped = rows.map(r=>{
          if (!r || typeof r!=='object') return null
          const links = {url:r.url,href:r.href,link:r.link,html_url:r.html_url,'links.html.href':r.links?.html?.href}
          const titles = {title:r.title,name:r.name,subject:r.subject,summary:r.summary}
          const fields = {state:r.state,status:r.status}
          for(const k of ['needs_my_review','needsMyReview','requiresMyReview','awaitingMyReview','viewerReviewRequested'])
            if(typeof r[k]==='boolean') fields[k]=r[k]
          return {links,titles,fields}
        })
        if(mapped.every(r=>r && Object.values(r.links).some(v=>typeof v==='string') &&
                              Object.values(r.titles).some(v=>typeof v==='string'))) batches.push({collection,mapped,endpoint})
      }
      function remember(data,endpoint) {
        if (!data || batches.length>=8) return
        if (Array.isArray(data)) return array(data,'',endpoint)
        for (const name of Object.keys(data).slice(0,32)) {
          if (!/^[a-zA-Z_][a-zA-Z0-9_-]{0,39}$/.test(name)) continue
          array(data[name],name,endpoint)
        }
      }
      const send = window.fetch
      let remaining=8
      window.fetch = function(input,init) {
        const promise=send.apply(this,arguments)
        if(String(init?.method || input?.method || 'GET').toUpperCase()==='GET') promise.then(async r=>{
          if(!remaining || r.status!==200 || r.redirected || !own(r.url) || !json(r.headers.get('content-type')) ||
             Number(r.headers.get('content-length'))>524288 || !r.body) return
          remaining--
          const reader=r.clone().body.getReader(), decoder=new TextDecoder()
          let size=0,text=''
          for (;;) {
            const {done,value}=await reader.read()
            if(done) break
            size+=value.byteLength
            if(size>524288) { reader.cancel(); return }
            text+=decoder.decode(value,{stream:true})
          }
          remember(JSON.parse(text+decoder.decode()),r.url)
        }).catch(()=>{})
        return promise
      }
      const open=XMLHttpRequest.prototype.open, active=new WeakMap()
      XMLHttpRequest.prototype.open=function(method,url) {
        const result=open.apply(this,arguments)
        const stamp={url:new URL(url,document.baseURI).href}
        active.set(this,stamp)
        if(String(method).toUpperCase()==='GET' && own(new URL(url,document.baseURI).href)) {
          this.addEventListener('load',function(){
            try {
              if(active.get(this)!==stamp || !remaining || this.status!==200 || !own(this.responseURL) || !json(this.getResponseHeader('content-type'))) return
              remaining--
              const text=this.responseType==='json'?JSON.stringify(this.response):this.responseText
              if(text && text.length<=524288) remember(JSON.parse(text),this.responseURL===stamp.url?stamp.url:null)
            } catch {}
          },{once:true})
        }
        return result
      }
      const norm = s => typeof s==='string'?s.trim().replace(/\s+/g,' ').toLowerCase():null
      const href = s => {try {return typeof s==='string'?new URL(s,location.href).href:null} catch {return null}}
      window.__bowserListMatch = sample => {
        const matches=[]
        for (const {collection,mapped,endpoint} of batches) {
          if(mapped.length!==sample.length) continue
          for(const link of Object.keys(mapped[0].links)) {
            const rows=sample.map(s=>mapped.find(r=>href(r.links[link])===s.url))
            if(rows.some(r=>!r)) continue
            const title=Object.keys(rows[0].titles).find(k=>rows.every((r,i)=>norm(r.titles[k])===norm(sample[i].title)))
            if(!title) continue
            const state=['state','status'].find(k=>rows.every(r=>typeof r.fields[k]==='string' && /^[a-zA-Z][a-zA-Z _-]{0,31}$/.test(r.fields[k])))
            const review=Object.keys(rows[0].fields).find(k=>k!=='state' && k!=='status' && rows.every(r=>typeof r.fields[k]==='boolean'))
            matches.push({endpoint,schema:{collection,title,link,state,review},urls:sample.map(s=>s.url),
                          reviews:review?rows.map(r=>r.fields[review]):[],
                          states:rows.map(r=>state?r.fields[state].trim().toLowerCase():'')})
            break
          }
        }
        return matches.length===1 ? JSON.stringify(matches[0]) : null
      }
    })()
    """#

    @MainActor static func match(_ web: WKWebView, sample: [LearnedList.Row]) async -> Match? {
        let rows = sample.map { ["title": $0.title, "url": $0.url.absoluteString] }
        guard let text = try? await web.callAsyncJavaScript("const result=window.__bowserListMatch?.(sample); return typeof result==='string'?result:null",
             arguments: ["sample": rows], in: nil, contentWorld: .page) as? String,
              text.utf8.count < 128000, let match = try? JSONDecoder().decode(Match.self, from: Data(text.utf8)),
              match.schema.direct == nil, match.urls == sample.map({ $0.url.absoluteString }), match.states.count == sample.count,
              match.schema.collection.range(of: #"^(?:[a-zA-Z_][a-zA-Z0-9_-]{0,39})?$"#, options: .regularExpression) != nil,
              ["title","name","summary","subject"].contains(match.schema.title),
              ["href","link","html_url","url","links.html.href"].contains(match.schema.link),
              [nil, "state", "status"].contains(match.schema.state),
              [nil,"needs_my_review","needsMyReview","requiresMyReview","awaitingMyReview","viewerReviewRequested"].contains(match.schema.review),
              match.reviews.count == (match.schema.review == nil ? 0 : sample.count),
              match.states.allSatisfy({ $0.isEmpty || $0.range(of: #"^[a-z][a-z _-]{0,31}$"#, options: .regularExpression) != nil })
        else { return nil }
        return match
    }
}
