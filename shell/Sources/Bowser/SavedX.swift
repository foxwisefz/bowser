import Foundation
import HistoryCore
import WebKit

/// All navigation and archive destinations are constructed here. A web page
/// can supply post data, never a URL to open or a script to execute.
enum SavedX {
    enum Collection: String, CaseIterable, Codable, Sendable {
        case likes = "Liked", bookmarks = "Bookmarked"
        var title: String { self == .likes ? "Likes" : "Bookmarks" }
        func path(_ handle: String) -> String {
            self == .likes ? "/\(handle)/likes" : "/i/bookmarks"
        }

        // X redirects the older links into separate tabs of History. Accept
        // only the requested collection, never the surrounding activity feed.
        func accepts(_ url: URL, owner: String) -> Bool {
            guard SiteService(website: "x.com", api: "x.com").accepts(url, host: "x.com"),
                  url.query == nil, url.fragment == nil else { return false }
            let route = url.path.lowercased()
            switch self {
            case .likes: return route == path(owner) || route == "/i/history/likes"
            case .bookmarks: return route == path(owner) || route == "/i/history"
            }
        }
    }

    static func handle(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { value.removeFirst() }
        guard value.range(of: #"^[a-zA-Z0-9_]{1,15}$"#, options: .regularExpression) != nil else { return nil }
        return value.lowercased()
    }

    struct Batch: Codable, Sendable {
        let account: String
        let posts: [Post]
        var hasMore: Bool?
        struct Post: Codable, Sendable {
            let id, author, name, text: String
        }

        func records(for owner: String, collection: Collection, now: Date = Date()) throws -> [HistoryRecord] {
            guard SavedX.handle(account) == owner else { throw SiteSessionReader.Failure.signedOut }
            var seen = Set<String>()
            return posts.prefix(80).enumerated().compactMap { offset, post in
                guard let author = SavedX.handle(post.author),
                      post.id.range(of: #"^[0-9]{1,22}\z"#, options: .regularExpression) != nil,
                      seen.insert(post.id).inserted else { return nil }
                let name = String(post.name.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
                let title = name.isEmpty ? "@\(author)" : "\(name) @\(author)"
                // Preserve X's ordering within each collection without inventing a save date.
                let record = HistoryRecord(url: "https://x.com/i/status/" + post.id,
                    title: title, text: String(post.text.prefix(2800)), appearance: collection.rawValue,
                    seen: now.addingTimeInterval(-Double(offset) / 1000))
                return record.validated()
            }
        }
    }

    // Only account controls can establish identity. During an account
    // switch the profile link and the switcher can update on different frames.
    static let identity = #"""
    (() => {
      const link = document.querySelector('a[data-testid="AppTabBar_Profile_Link"]');
      if (link && link.origin !== location.origin) return null;
      const profile = link?.pathname.match(/^\/([a-zA-Z0-9_]{1,15})\/?$/)?.[1];
      const button = document.querySelector('[data-testid="SideNav_AccountSwitcher_Button"]');
      const handles = (button?.innerText || '').split(/\s+/).filter(t => /^@[a-zA-Z0-9_]{1,15}$/.test(t));
      const account = handles.length === 1 ? handles[0].slice(1) : null;
      if (account && profile && profile.toLowerCase() !== account.toLowerCase()) return null;
      return profile || account || null;
    })()
    """#

    static func extract(_ collection: Collection) -> String {
        let marker = collection == .likes ? "unlike" : "removeBookmark"
        return #"""
        (() => {
          const account = \#(identity);
          const column = document.querySelector('[data-testid="primaryColumn"]');
          if (!account || !column) return null;
          const posts = [];
          for (const card of column.querySelectorAll('article[data-testid="tweet"]')) {
            if (card.closest('[data-testid="placementTracking"]') ||
                card.querySelector('[data-testid="placementTracking"]') ||
                card.parentElement?.closest('article[data-testid="tweet"]')) continue;
            const own = selector => [...card.querySelectorAll(selector)].find(el => el.closest('article') === card);
            if (!own('[data-testid="\#(marker)"]')) continue;
            const link = own('time')?.closest('a');
            const match = link?.pathname.match(/^\/(\w{1,15})\/status\/(\d{1,22})\/?$/);
            if (!match || link.origin !== location.origin) continue;
            // Include the quoted author's words in the search document. Only
            // the outer post owns the collection label and destination.
            const author = own('[data-testid="User-Name"]');
            const parts = [...card.querySelectorAll('[data-testid="tweetText"],[data-testid="User-Name"],[data-testid="card.wrapper"]')]
              .filter(node => node !== author)
              .map(node => node.dataset.testid === 'User-Name'
                ? node.innerText.split('·')[0].trim().replace(/\s+/g, ' ') : node.innerText.trim());
            const alt = Array.from(card.querySelectorAll('[data-testid="tweetPhoto"] img[alt]'), i => i.alt);
            const name = author?.querySelector('span')?.textContent || '';
            posts.push({id:match[2],author:match[1],name:name.slice(0,100),
                        text:[...new Set([...parts,...alt].filter(Boolean))].join('\n').slice(0,2800)});
            if (posts.length >= 40) break;
          }
          if (!posts.length && !column.querySelector('[data-testid="emptyState"]')) return null;
          return JSON.stringify({account,posts});
        })()
        """#
    }

    // Read only the isolated world's state. Capture each screen before X
    // recycles the DOM. A changed account invalidates the entire batch.
    static func collect(_ collection: Collection, owner: String, page: Int = 0, size: Int = 80) -> String {
        guard handle(owner) == owner else { return "null" }
        return #"""
        (() => {
          const account = \#(identity);
          if (!account) { delete globalThis.savedFeed; return null; }
          if (account.toLowerCase() !== "\#(owner)") {
            delete globalThis.savedFeed;
            return JSON.stringify({account,posts:[]});
          }
          const column = document.querySelector('[data-testid="primaryColumn"]');
          if (!column) return null;
          const state = globalThis.savedFeed ??= {page:0, sent:new Set(), rows:new Map(), idle:0};
          if (state.page !== \#(page)) {
            // Do not restart at the top if X replaced the document between pages.
            if (state.page + 1 !== \#(page) || !state.rows.size) return 'null';
            for (const id of state.rows.keys()) state.sent.add(id);
            state.rows.clear();
            state.page++;
            state.idle = 0;
            state.grew = 0;
          }
          if (state.waiting) return null;
          const sample = \#(extract(collection));
          const card = column.querySelector('article[data-testid="tweet"]');
          if (!sample && (!card || (!state.rows.size && !state.sent.size))) return null;
          const posts = sample ? JSON.parse(sample).posts : [];
          const before = state.rows.size;
          for (const post of posts) {
            if (state.rows.size >= \#(size)) break;
            if (!state.sent.has(post.id)) state.rows.set(post.id,post);
          }
          const result = hasMore => JSON.stringify({account,posts:[...state.rows.values()],hasMore});
          // Leave this screen in place so the next page starts with its overflow.
          if (state.rows.size >= \#(size)) return result(true);
          const loading = !!column.querySelector('[role="progressbar"]');
          if (!card && !loading && column.querySelector('[data-testid="emptyState"]')) return result(false);
          let box = card?.parentElement;
          while (box && box !== document.scrollingElement) {
            if (box.scrollHeight > box.clientHeight + 1 && /^(auto|scroll|overlay)$/.test(getComputedStyle(box).overflowY)) break;
            box = box.parentElement;
          }
          box ||= document.scrollingElement;
          const bottom = box.scrollHeight - box.clientHeight - box.scrollTop < 2;
          // Tall posts, overlapping viewports and a server fetching the next
          // page can all produce the same IDs without reaching the end.
          state.idle = bottom && !loading && before === state.rows.size &&
              state.height === box.scrollHeight ? state.idle + 1 : 0;
          state.height = box.scrollHeight;
          if (state.idle >= 20) return result(false);
          // If X stalls on another network fetch, deliver the good rows so far.
          // Never mark the collection exhausted with a pending spinner.
          if (state.rows.size !== before) state.grew = performance.now();
          if (state.rows.size && performance.now() - state.grew > 5000) return result(true);
          state.waiting = true;
          requestAnimationFrame(() => { state.waiting = false; });
          if (!bottom) box.scrollBy({top:Math.max(1, Math.floor(box.clientHeight * 0.75)),behavior:'instant'});
          return null;
        })()
        """#
    }

    enum Check: Sendable, Equatable {
        case identify
        case read(Collection, String)

        func payload(cookies: [HTTPCookie]) throws -> Data {
            var body: [String: Any] = ["cookies": PageWorker.properties(cookies, host: "x.com")]
            switch self {
            case .identify: body["action"] = "identify"
            case .read(let collection, let owner):
                guard handle(owner) == owner else { throw URLError(.badURL) }
                body["action"] = collection.rawValue
                body["owner"] = owner
            }
            return try PropertyListSerialization.data(fromPropertyList: body, format: .binary, options: 0)
        }

        static func unpack(_ data: Data) throws -> (Check, [HTTPCookie]) {
            guard data.count <= PageWorker.maxInput,
                  let body = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let raw = body["action"] as? String,
                  let cookies = body["cookies"] as? [[String: Any]] else { throw URLError(.badURL) }
            let scoped = PageWorker.restore(cookies, host: "x.com")
            if raw == "identify" { return (.identify, scoped) }
            guard let collection = Collection(rawValue: raw),
                  let owner = body["owner"] as? String, handle(owner) == owner else { throw URLError(.badURL) }
            return (.read(collection, owner), scoped)
        }

        @MainActor func run(in profile: Profile, executable: URL? = Bundle.main.executableURL) async throws -> Batch {
            let store = profile.dataStore
            guard store.isPersistent else { throw SiteSessionReader.Failure.signedOut }
            let data = try payload(cookies: await store.httpCookieStore.allCookies())
            let result = try await PageWorker.saved.run(data, executable: executable)
            return try decode(result)
        }

        func decode(_ result: Data) throws -> Batch {
            let reply = try JSONDecoder().decode(Reply.self, from: result)
            guard !reply.signedOut else { throw SiteSessionReader.Failure.signedOut }
            guard let batch = reply.batch, handle(batch.account) != nil else { throw SiteSessionReader.Failure.unavailable }
            if case .read(_, let owner) = self, handle(batch.account) != owner { throw SiteSessionReader.Failure.signedOut }
            return batch
        }

        @MainActor func render(in store: WKWebsiteDataStore,
                               next: (@MainActor (Batch) async throws -> Void)? = nil) async throws -> Batch {
            let reader = SiteSessionReader(service: SiteService(website: "x.com", api: "x.com")) {
                $0.path.hasPrefix("/i/flow/") || $0.path == "/login"
            }
            let origin = "https://x.com"
            switch self {
            case .identify:
                let url = URL(string: origin + Collection.bookmarks.path(""))!
                let script = #"(() => { const account = \#(identity); return account ? JSON.stringify({account,posts:[]}) : null })()"#
                return try await reader.read(Batch.self, from: url, store: store,
                    ready: { Collection.bookmarks.accepts($0, owner: "") }, script: script, background: true).1
            case .read(let collection, let owner):
                guard handle(owner) == owner else { throw URLError(.badURL) }
                let url = URL(string: origin + collection.path(owner))!
                return try await reader.withPage(from: url, store: store, background: true, scrolling: true) { page in
                    var index = 0
                    while true {
                        let script = collect(collection, owner: owner, page: index, size: next == nil ? 80 : HistoryRequest.savedPageSize)
                        let (_, batch) = try await reader.sample(Batch.self, in: page,
                            ready: { collection.accepts($0, owner: owner) }, script: script, scrolling: true)
                        guard handle(batch.account) == owner else { throw SiteSessionReader.Failure.signedOut }
                        guard let next, batch.hasMore == true else { return batch }
                        try await next(batch)
                        index += 1
                    }
                }
            }
        }
    }

    struct Reply: Codable {
        var batch: Batch?
        var signedOut = false
    }

    @MainActor final class Cursor {
        let check: Check
        private var pages: PageWorker.Pages?

        init(_ collection: Collection, owner: String) { check = .read(collection, owner) }

        func next(in profile: Profile, executable: URL? = Bundle.main.executableURL) async throws -> Batch {
            guard let executable else { throw SiteSessionReader.Failure.unavailable }
            var data = Data()
            if pages?.running != true {
                let store = profile.dataStore
                guard store.isPersistent else { throw SiteSessionReader.Failure.signedOut }
                data = try check.payload(cookies: await store.httpCookieStore.allCookies())
                try Task.checkCancellation()
                pages = PageWorker.Pages()
            }
            guard let pages else { throw CancellationError() }
            do {
                let batch = try check.decode(try await pages.next(data, executable: executable))
                if batch.hasMore != true { stop() }
                return batch
            } catch {
                stop()
                throw error
            }
        }

        func stop() {
            pages?.stop()
            pages = nil
        }
    }

    // Keep the same virtualized feed between requests. While idle the child
    // makes no further scrolls and exits on EOF or after a minute.
    private static func waitForNext(_ batch: Batch) async throws {
        try PageWorker.Pages.write(JSONEncoder().encode(Reply(batch: batch)), to: .standardOutput)
        alarm(60)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { _ = try PageWorker.Pages.read(.standardInput, limit: 0) })
            }
        }
        alarm(45)
    }

    @MainActor static func serve(paged: Bool = false) async -> Never {
        alarm(45)
        let reply: Reply
        do {
            let data = try paged ? PageWorker.Pages.read(.standardInput, limit: PageWorker.maxInput)
                                 : PageWorker.read(.standardInput, limit: PageWorker.maxInput)
            let (check, cookies) = try Check.unpack(data)
            if paged, check == .identify { throw URLError(.badURL) }
            guard !cookies.isEmpty else { throw SiteSessionReader.Failure.signedOut }
            let store = await PageWorker.temporaryStore(cookies)
            let batch: Batch
            if paged {
                batch = try await check.render(in: store) { try await waitForNext($0) }
            } else {
                batch = try await check.render(in: store)
            }
            reply = Reply(batch: batch)
        } catch SiteSessionReader.Failure.signedOut {
            reply = Reply(signedOut: true)
        } catch {
            reply = Reply()
        }
        if !paged { PageWorker.finish(reply) }
        do { try PageWorker.Pages.write(JSONEncoder().encode(reply), to: .standardOutput) }
        catch { exit(1) }
        exit(0)
    }
}
