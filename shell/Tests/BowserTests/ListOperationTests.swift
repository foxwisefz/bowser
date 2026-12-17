import XCTest
import WebKit
@testable import Bowser

@MainActor final class ListOperationTests: XCTestCase {
    private let page = URL(string: "https://fixture.test/items")!
    private var rows: [LearnedList.Row] {
        ["First item", "Second item"].enumerated().map {
            .init(title: $0.element, url: page.appendingPathComponent(String($0.offset)))
        }
    }

    private func fixture(method: String = "GET", origin: String = "https://fixture.test",
                         copies: Int = 1, xhr: Bool = false) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let mock = """
        const body = JSON.stringify({entries:[
          {title:'Second item',links:{html:{href:'/items/1'}},state:'OPEN',needsMyReview:true,extra:'ignore'},
          {title:'First item',links:{html:{href:'/items/0'}},state:'MERGED',needsMyReview:false,extra:'ignore'}
        ]})
        window.fetch = async () => {
          const r=new Response(body,{headers:{'Content-Type':'application/json; charset=utf-8'}})
          Object.defineProperty(r,'url',{value:'\(origin)/data'})
          return r
        }
        window.XMLHttpRequest = class extends EventTarget {
          open(method,url) { this.responseURL=url }
          getResponseHeader() { return 'application/json' }
          send() { this.responseText=body; this.status=200; this.dispatchEvent(new Event('load')) }
        }
        """
        for script in [mock, ListOperation.observer] {
            config.userContentController.addUserScript(.init(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: NSRect(x:0,y:0,width:1200,height:700),configuration: config)
        web.loadHTMLString("""
        <title>Items</title><script>
        for(let i=0; i<\(copies); i++){
          if (\(xhr)) {
            let req=new XMLHttpRequest(); req.open('\(method)','\(origin)/data'); req.send()
          } else fetch('/data',{method:'\(method)'})
        }
        </script>
        """, baseURL: page)
        for _ in 0..<100 where web.isLoading || web.title != "Items" { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        return web
    }

    func testSameOriginJSONMatchesByURLAndTitle() async throws {
        _ = NSApplication.shared
        for xhr in [false,true] {
            let web = try await fixture(xhr: xhr)
            let result = await ListOperation.match(web, sample: rows)
            let match = try XCTUnwrap(result)
            XCTAssertEqual(match.states, ["merged","open"])
            XCTAssertEqual(match.schema.link,"links.html.href")
            let visible = LearnedList.Candidate(kind:"table",heading:"Items",rows:rows)
            var list = LearnedList(id: UUID(),name:"Items",page:page,kind:"table",heading:"Items",route:"/items/",verified:Date())
            let learned = try list.enrich(visible, using: match)
            list.operation = learned.operation
            XCTAssertEqual(learned.rows.filter { $0.needsReview == true }.map(\.title), ["Second item"])
            XCTAssertTrue(ListOperation.reviewSources([list]).isEmpty)
            list.name = "Team pull requests"
            XCTAssertEqual(ListOperation.reviewSources([list]).count,1)
            XCTAssertTrue(ListOperation.reviewQuery("Which PRs are waiting for my review?"))
            XCTAssertFalse(ListOperation.reviewQuery("Which PRs need Alex’s review?"))
            XCTAssertEqual(learned.rows.first?.state, "merged")
            XCTAssertThrowsError(try list.enrich(visible, using:nil))
            let saved = String(decoding: try JSONEncoder().encode(list),as:UTF8.self)
            for text in ["ignore","First item","/data","merged"] { XCTAssertFalse(saved.contains(text)) }
            let missing = await ListOperation.match(web, sample: Array(rows.prefix(1)))
            XCTAssertNil(missing)
            let wrong = await ListOperation.match(web, sample: [.init(title:"Wrong",url:rows[0].url),rows[1]])
            XCTAssertNil(wrong)
        }
    }

    func testIgnoreWritesCrossSiteAndAmbiguity() async throws {
        _ = NSApplication.shared
        for web in [try await fixture(method:"POST"),try await fixture(origin:"https://elsewhere.test"),
                    try await fixture(copies:2),try await fixture(method:"POST",xhr:true)] {
            let result = await ListOperation.match(web, sample:rows)
            XCTAssertNil(result)
        }
    }

    func testWatchBaselineTransitionAndHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = Profile.defaultProfile
        let library = WatchLibrary(profile:profile,home:root)
        let rule = LearnedWatch(recipeID:UUID(),titleContains:"first",status:"merged")
        let source = WatchSource(url:page.absoluteString,learned:rule)
        var project = WatchProject(name:"Items",sources:[source])
        let start = Date().addingTimeInterval(-300)
        func check(_ state:String, _ offset:Double) -> Int {
            let time = start.addingTimeInterval(offset)
            let items = rows.map { LearnedList.Row(title:$0.title,url:$0.url,state:state) }
            let events = rule.events(items,source:project.sources[0],at:time)
            let run = project.finishCheck(index:0,started:time,finished:time,manual:false,items:events)
            return events.filter { run.added.contains($0.id) && rule.shouldNotify($0,previous:project.previous($0)) }.count
        }
        XCTAssertEqual(check("open",0),0)
        library.put(project)
        XCTAssertTrue(library.changes(since:start).isEmpty)
        XCTAssertEqual(check("open",60),0)
        XCTAssertEqual(check("merged",120),1)
        XCTAssertEqual(check("merged",180),0)
        let last = try XCTUnwrap(project.events.last)
        XCTAssertEqual(project.listSummary(last), "Open → Merged")
        library.put(project)
        let reopened = WatchLibrary(profile:profile,home:root)
        XCTAssertEqual(reopened.projects.first?.sources.first?.learned,rule)
        XCTAssertEqual(reopened.changes(since:start).count,2)
        XCTAssertTrue(reopened.changes(since:Date()).isEmpty)
    }
}
