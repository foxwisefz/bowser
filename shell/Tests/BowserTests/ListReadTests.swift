import XCTest
import WebKit
import BowserSurfaceKit
@testable import Bowser

@MainActor final class ListReadTests: XCTestCase {
    private let page = URL(string: "https://fixture.test/items?state=open")!
    private let endpoint = URL(string: "https://fixture.test/api/v2/items?state=open")!
    private var list: LearnedList {
        LearnedList(id: UUID(), name: "Open items", page: page, kind: "table", heading: "Items", route: "/items/",
                    operation: ListOperation(collection: "values", title: "title", link: "links.html.href",
                                             state: "state", review: "needsMyReview"), verified: Date(), filters: ["state":"open"])
    }

    func testResourceAndQueryMustMatch() {
        XCTAssertTrue(ListRead.allowed(endpoint, page: page))
        for bad in ["http://fixture.test/api/items?state=open","https://other.test/api/items?state=open",
                    "/api/items?state=closed","/api/items","/api/items?state=open&state=open","/api/items?token=b",
                    "/api/items?state=open#x","/api/logout?state=open","/api/delete/items?state=open",
                    "/api/items/approve?state=open","/graphql?state=open","/api/items?state=open&page=2"] {
            let url = URL(string: bad, relativeTo: page)!.absoluteURL
            XCTAssertFalse(ListRead.allowed(url, page: page), bad)
        }
    }

    func testSavedDirectReadCannotRunInAnotherStore() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = Profile.defaultProfile
        var saved = list
        saved.operation?.direct = ListRead(endpoint: endpoint, source: page)
        try ListLibrary(root: folder).save(saved, account: profile.siteAccount)
        let library = ListLibrary(root: folder)
        let restored = try XCTUnwrap(library.lists(profile.siteAccount).first)
        XCTAssertEqual(restored.operation?.direct?.endpoint, endpoint)
        let other = WKWebsiteDataStore(forIdentifier: UUID())
        for store in [other, .nonPersistent()] {
            let results = await library.results(restored, profile: profile, store: store)
            XCTAssertTrue(results.isEmpty)
        }
        XCTAssertFalse(try XCTUnwrap(library.lists(profile.siteAccount).first).needsReview)
    }

    func testIsolatedGETRequiresEvidenceAndChecksEveryRow() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: config)
        web.loadHTMLString("<!doctype html><title></title>", baseURL: page)
        for _ in 0..<100 {
            if !web.isLoading && web.url == page { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fixture = """
        globalThis.observed=false
        globalThis.calls=0
        performance.getEntriesByName=()=>observed?[{initiatorType:"fetch"}]:[]
        globalThis.rows=[1,2].map(i=>({title:"Item "+i,state:"OPEN",needsMyReview:i===2,links:{html:{href:'/items/'+i}}}))
        globalThis.fetch=async (url,options)=>{
          calls++
          if(options.method!=='GET'||options.mode!=='same-origin'||options.credentials!=='same-origin'||
             options.redirect!=='error'||options.headers.Authorization||options.body) throw Error('request')
          const r=new Response(JSON.stringify({values:rows}),{headers:{'Content-Type':'application/json'}})
          Object.defineProperty(r,'url',{value:url})
          return r
        }
        true
        """
        _ = try await web.evaluateJavaScript(fixture, in: nil, contentWorld: .defaultClient)
        let read = ListRead(endpoint: endpoint, source: page)
        let op = try XCTUnwrap(list.operation)
        let unobserved = try? await read.read(web, list: list, mapping: op, verify: true)
        XCTAssertNil(unobserved)
        let calls = try await web.evaluateJavaScript("calls", in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(calls as? Int, 0)
        _ = try await web.evaluateJavaScript("observed=true", in: nil, contentWorld: .defaultClient)
        let verified = try await read.read(web, list: list, mapping: op, verify: true)
        XCTAssertEqual(verified.map(\.needsReview), [false,true])
        _ = try await web.evaluateJavaScript("rows[0].title='New title';observed=false", in: nil, contentWorld: .defaultClient)
        let next = try await read.read(web, list: list, mapping: op, verify: false)
        XCTAssertEqual(next.first?.title, "New title")
        for change in ["rows[0].state='closed'", "rows[0].links.html.href='https://other.test/items/1'",
                       "rows[0].links.html.href='/items/2'", "rows[0].title=null", "rows=[]"] {
            _ = try await web.evaluateJavaScript(fixture + "\n;" + change + "; true", in: nil, contentWorld: .defaultClient)
            let rejected = try? await read.read(web, list: list, mapping: op, verify: false)
            XCTAssertNil(rejected, change)
        }
    }
}

@MainActor final class ListIntentTests: XCTestCase {
    private func list(_ name: String) -> LearnedList {
        LearnedList(id: UUID(), name: name, page: URL(string:"https://fixture.test/items?author=41")!,
                    kind:"table", heading:"", route:"/items/", verified:Date())
    }
    func testParaphraseAndAmbiguity() async {
        let lists = [list("Open issues"),list("Open issues in Atlas"),list("Closed tickets")]
        let hits = await ListIntent.resolve("Could you find unresolved tickets for me?", lists:lists) { _ in
            XCTFail("Local match should not require a model"); return nil
        }
        XCTAssertEqual(Set(hits.map(\.id)),Set(lists.prefix(2).map(\.id)))
    }

    func testOnDeviceSelection() async throws {
        guard ProcessInfo.processInfo.environment["BOWSER_TEST_LIST_MODEL"] == "1" else {
            throw XCTSkip("Requires an available on-device model")
        }
        let invoices = list("Unpaid invoices")
        let hits = await ListIntent.resolve("Which bills still need payment?",
            lists:[list("Recent releases"), invoices, list("Paid invoices")])
        XCTAssertEqual(hits.map(\.id), [invoices.id])
    }

    func testLearnedSuggestionsKeepWebSearchAvailable() throws {
        _ = NSApplication.shared
        let state = CommandPaletteState()
        state.query = "Which bills still need payment?"
        let view = CommandPaletteRenderer(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.activateScreen()
        window.makeKeyAndOrderFront(nil)
        state.focus()
        state.liveResults = [.init("Unpaid invoices","fixture.test · Work","Learned",.variant(0))]
        state.refresh()
        XCTAssertEqual(state.results.first?.live?.action, .variant(0))
        XCTAssertEqual(state.results[state.selected].live?.action, .variant(0))
        XCTAssertTrue(state.results.contains { $0.live == nil && $0.query == state.query })
    }
    func testRankOnlySavedIDs() async {
        var stale = list("Stale")
        stale.needsReview = true
        let valid = list("Outstanding invoices")
        let query = "Which bills still need payment?"
        let hits = await ListIntent.resolve(query, lists:[stale,valid]) { prompt in
            XCTAssertFalse(prompt.contains("author=41"))
            XCTAssertFalse(prompt.contains("Stale"))
            XCTAssertTrue(prompt.contains("Outstanding invoices"))
            return "1"
        }
        XCTAssertEqual(hits.map(\.id),[valid.id])
        for invalid in ["0","2","-1","1,1","1,2","1,","GET /api/items",""] {
            let rejected = await ListIntent.resolve(query, lists:[valid]) { _ in invalid }
            XCTAssertTrue(rejected.isEmpty)
        }
        for input in ["https://fixture.test",":ask anything","Delete invoices","Could you approve my PRs?"] {
            XCTAssertFalse(ListIntent.accepts(input))
        }
    }
}
