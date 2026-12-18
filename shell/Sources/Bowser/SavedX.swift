import Foundation
import HistoryCore
import WebKit

/// Collection URLs and post destinations are constructed here, never supplied
/// by page scripts. Read only the signed-in user's own collection.
enum SavedX {
    enum Collection: String, CaseIterable {
        case likes = "Liked", bookmarks = "Bookmarked"
        func path(_ handle: String) -> String {
            self == .likes ? "/\(handle)/likes" : "/i/bookmarks"
        }
    }

    static func handle(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { value.removeFirst() }
        guard value.range(of: #"^[a-zA-Z0-9_]{1,15}$"#, options: .regularExpression) != nil else { return nil }
        return value.lowercased()
    }

    struct Batch: Decodable {
        let account: String
        let posts: [Post]
        struct Post: Decodable {
            let id, author, name, text: String
        }
        func records(for owner: String, collection: Collection) throws -> [HistoryRecord] {
            guard SavedX.handle(account) == owner else { throw SiteSessionReader.Failure.signedOut }
            return posts.prefix(100).compactMap { post in
                guard let author = SavedX.handle(post.author),
                      post.id.range(of: #"^[0-9]{1,22}$"#, options: .regularExpression) != nil else { return nil }
                let record = HistoryRecord(url: "https://x.com/i/status/" + post.id,
                    title: "\(post.name.prefix(100)) @\(author)", text: String(post.text.prefix(2800)),
                    appearance: collection.rawValue)
                return record.validated()
            }
        }
    }

    static func extract(_ collection: Collection) -> String {
        let marker = collection == .likes ? "unlike" : "removeBookmark"
        return #"""
        (() => {
          const account = document.querySelector('a[data-testid="AppTabBar_Profile_Link"]')?.pathname.slice(1);
          const column = document.querySelector('[data-testid="primaryColumn"]');
          if (!account || !column) return null;
          const posts = [];
          for (const card of column.querySelectorAll('article[data-testid="tweet"]')) {
            if (card.querySelector('[data-testid="placementTracking"]')) continue;
            if (!card.querySelector('[data-testid="\#(marker)"]')) continue;
            const link = card.querySelector('time')?.closest('a');
            const match = link?.pathname.match(/^\/([\w]+)\/status\/(\d+)$/);
            if (!match || link.origin !== location.origin) continue;
            const text = card.querySelector('[data-testid="tweetText"]')?.innerText || '';
            const alt = Array.from(card.querySelectorAll('[data-testid="tweetPhoto"] img[alt]'), i => i.alt);
            const name = card.querySelector('[data-testid="User-Name"] span')?.textContent || '';
            posts.push({id:match[2],author:match[1],name:name.slice(0,100),text:[text,...alt].join('\n').slice(0,2800)});
            if (posts.length >= 40) break;
          }
          if (!posts.length && !column.querySelector('[data-testid="emptyState"]')) return null;
          return JSON.stringify({account,posts});
        })()
        """#
    }

    // SiteSessionReader polls this isolated world every 250 ms. Keep items
    // before X recycles the DOM and stop after a bounded number of screens.
    static func collect(_ collection: Collection, owner: String) -> String {
        guard handle(owner) == owner else { return "null" }
        return #"""
        (() => {
          const sample = \#(extract(collection));
          if (!sample) return null;
          const {account,posts} = JSON.parse(sample);
          if (account.toLowerCase() !== "\#(owner)") return JSON.stringify({account,posts:[]});
          const state = globalThis.savedFeed ??= {rows:new Map(),steps:0,idle:0};
          const before = state.rows.size;
          for (const post of posts) {
            if (state.rows.size >= 80) break;
            state.rows.set(post.id,post);
          }
          state.idle = state.rows.size === before ? state.idle + 1 : 0;
          if (posts.length && state.steps < 12 && state.rows.size < 80 && state.idle < 4) {
            state.steps++;
            window.scrollBy(0, Math.max(300, window.innerHeight * 0.75));
            return null;
          }
          return JSON.stringify({account,posts:[...state.rows.values()]});
        })()
        """#
    }

    @MainActor static func read(_ collection: Collection, owner: String, profile: Profile) async throws -> [HistoryRecord] {
        guard handle(owner) == owner, profile.dataStore.isPersistent else { throw SiteSessionReader.Failure.signedOut }
        let reader = SiteSessionReader(service: SiteService(website: "x.com", api: "x.com")) {
            $0.path.hasPrefix("/i/flow/") || $0.path == "/login"
        }
        let path = collection.path(owner)
        let (_, batch) = try await reader.read(Batch.self, from: URL(string: "https://x.com" + path)!,
            store: profile.dataStore, ready: { $0.path.lowercased() == path }, script: collect(collection, owner: owner))
        return try batch.records(for: owner, collection: collection)
    }
}
