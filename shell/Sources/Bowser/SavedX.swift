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
    static func collect(_ collection: Collection, owner: String) -> String {
        guard handle(owner) == owner else { return "null" }
        return #"""
        (() => {
          const account = \#(identity);
          if (!account) { delete globalThis.savedFeed; return null; }
          if (account.toLowerCase() !== "\#(owner)") {
            delete globalThis.savedFeed;
            return JSON.stringify({account,posts:[]});
          }
          const sample = \#(extract(collection));
          if (!sample) return null;
          const {posts} = JSON.parse(sample);
          const state = globalThis.savedFeed ??= {rows:new Map(),steps:0,idle:0};
          const before = state.rows.size;
          for (const post of posts) {
            if (state.rows.size >= 80) break;
            state.rows.set(post.id,post);
          }
          state.idle = state.rows.size === before ? state.idle + 1 : 0;
          if (posts.length && state.steps < 12 && state.rows.size < 80 && state.idle < 5) {
            state.steps++;
            window.scrollBy(0, Math.max(300, window.innerHeight * 0.75));
            return null;
          }
          return JSON.stringify({account,posts:[...state.rows.values()]});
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
            let reply = try JSONDecoder().decode(Reply.self, from: result)
            guard !reply.signedOut else { throw SiteSessionReader.Failure.signedOut }
            guard let batch = reply.batch, handle(batch.account) != nil else { throw SiteSessionReader.Failure.unavailable }
            return batch
        }

        @MainActor func render(in store: WKWebsiteDataStore) async throws -> Batch {
            let reader = SiteSessionReader(service: SiteService(website: "x.com", api: "x.com")) {
                $0.path.hasPrefix("/i/flow/") || $0.path == "/login"
            }
            let collection: Collection, owner: String, script: String
            switch self {
            case .identify:
                collection = .bookmarks
                owner = ""
                script = #"(() => { const account = \#(identity); return account ? JSON.stringify({account,posts:[]}) : null })()"#
            case .read(let requested, let account):
                guard handle(account) == account else { throw URLError(.badURL) }
                collection = requested
                owner = account
                script = collect(collection, owner: owner)
            }
            let url = URL(string: "https://x.com" + collection.path(owner))!
            let (_, batch) = try await reader.read(Batch.self, from: url, store: store,
                ready: { collection.accepts($0, owner: owner) }, script: script, background: true)
            if case .read(_, let owner) = self, handle(batch.account) != owner { throw SiteSessionReader.Failure.signedOut }
            return batch
        }
    }

    struct Reply: Codable {
        var batch: Batch?
        var signedOut = false
    }

    @MainActor static func serve() async -> Never {
        alarm(45)
        do {
            let (check, cookies) = try Check.unpack(PageWorker.read(.standardInput, limit: PageWorker.maxInput))
            guard !cookies.isEmpty else { throw SiteSessionReader.Failure.signedOut }
            let store = await PageWorker.temporaryStore(cookies)
            let batch = try await check.render(in: store)
            PageWorker.finish(Reply(batch: batch))
        } catch SiteSessionReader.Failure.signedOut {
            PageWorker.finish(Reply(signedOut: true))
        } catch {
            PageWorker.finish(Reply())
        }
    }
}
