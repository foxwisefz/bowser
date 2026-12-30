import WebKit

/// One social check per process. WKWebViews in the same application share a GPU
/// process, even across process pools and ephemeral stores. End the graphics
/// lifetime with the job, including failed loads and cancelled checks.
enum WatchWorker {
    struct Reply: Codable {
        var events: [WatchEvent]?
        var error: String?
    }

    static func request(_ url: URL, cookies: [HTTPCookie]) throws -> Data {
        guard let host = url.host?.lowercased(), WatchSource.validated(url.absoluteString) == url,
              WatchSource(url: url.absoluteString).social else { throw URLError(.badURL) }
        let scoped = PageWorker.properties(cookies, host: host)
        return try PropertyListSerialization.data(fromPropertyList: ["url": url.absoluteString, "cookies": scoped],
                                                   format: .binary, options: 0)
    }

    static func unpack(_ data: Data) throws -> (URL, [HTTPCookie]) {
        guard data.count <= PageWorker.maxInput,
              let body = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let raw = body["url"] as? String, let target = WatchSource.validated(raw),
              let host = target.host?.lowercased(), WatchSource(url: raw).social,
              let list = body["cookies"] as? [[String: Any]] else { throw URLError(.badURL) }
        let cookies = PageWorker.restore(list, host: host)
        return (target, cookies)
    }

    @MainActor static func collect(_ url: URL, store: WKWebsiteDataStore) async throws -> [WatchEvent] {
        let payload = try request(url, cookies: await store.httpCookieStore.allCookies())
        let result = try await PageWorker.watch.run(payload)
        let reply = try JSONDecoder().decode(Reply.self, from: result)
        guard let events = reply.events, !events.isEmpty else {
            throw WatchCollector.CheckError(message: reply.error ?? "Watch could not read the page.")
        }
        return events
    }

    @MainActor static func serve() async -> Never {
        // Never open a persistent profile in a second application instance.
        alarm(60)
        let reply: Reply
        do {
            let (url, cookies) = try unpack(PageWorker.read(.standardInput, limit: PageWorker.maxInput))
            let store = await PageWorker.temporaryStore(cookies)
            let source = WatchSource(url: url.absoluteString)
            let (events, _) = try await WatchCollector(target: url).render(source, store: store)
            reply = Reply(events: events)
        } catch {
            reply = Reply(error: error.localizedDescription)
        }
        PageWorker.finish(reply)
    }
}
