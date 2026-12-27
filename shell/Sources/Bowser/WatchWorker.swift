import WebKit

/// One social check per process. WKWebViews in the same application share a GPU
/// process, even across process pools and ephemeral stores. End the graphics
/// lifetime with the job, including failed loads and cancelled checks.
enum WatchWorker {
    static let argument = "--bowser-watch-worker"
    static let maxInput = 512 * 1024
    static let maxOutput = 8 * 1024 * 1024

    struct Reply: Codable {
        var events: [WatchEvent]?
        var error: String?
    }

    static func accepts(_ cookie: HTTPCookie, host: String) -> Bool {
        let domain = cookie.domain.lowercased()
        return domain == host || domain == "." + host || (host == "www.x.com" && domain == ".x.com")
    }

    static func request(_ url: URL, cookies: [HTTPCookie]) throws -> Data {
        guard let host = url.host?.lowercased(), WatchSource.validated(url.absoluteString) == url,
              WatchSource(url: url.absoluteString).social else { throw URLError(.badURL) }
        let scoped = cookies.filter { accepts($0, host: host) }.compactMap { cookie in
            cookie.properties.map { props in
                Dictionary(uniqueKeysWithValues: props.map { key, value in
                    (key.rawValue, (value as? URL)?.absoluteString ?? value)
                })
            }
        }
        return try PropertyListSerialization.data(fromPropertyList: ["url": url.absoluteString, "cookies": scoped],
                                                   format: .binary, options: 0)
    }

    static func unpack(_ data: Data) throws -> (URL, [HTTPCookie]) {
        guard data.count <= maxInput,
              let body = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let raw = body["url"] as? String, let target = WatchSource.validated(raw),
              let host = target.host?.lowercased(), WatchSource(url: raw).social,
              let list = body["cookies"] as? [[String: Any]] else { throw URLError(.badURL) }
        let cookies = list.compactMap { props in
            HTTPCookie(properties: Dictionary(uniqueKeysWithValues: props.map { (HTTPCookiePropertyKey($0.key), $0.value) }))
        }.filter { accepts($0, host: host) }
        return (target, cookies)
    }

    @MainActor static func collect(_ url: URL, store: WKWebsiteDataStore) async throws -> [WatchEvent] {
        guard let executable = Bundle.main.executableURL else { throw URLError(.cannotLoadFromNetwork) }
        let payload = try request(url, cookies: await store.httpCookieStore.allCookies())
        try Task.checkCancellation()
        let process = Process()
        let cancelled = DispatchSemaphore(value: 0)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try exchange(process, executable, payload, cancelled: cancelled) })
                }
            }
        } onCancel: {
            cancelled.signal()
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        let reply = try JSONDecoder().decode(Reply.self, from: result)
        guard let events = reply.events, !events.isEmpty else {
            throw WatchCollector.CheckError(message: reply.error ?? "Watch could not read the page.")
        }
        return events
    }

    // Private pipes only. Neither arguments nor files contain profile credentials.
    static func exchange(_ process: Process, _ executable: URL, _ data: Data,
                         cancelled: DispatchSemaphore? = nil) throws -> Data {
        guard data.count <= maxInput else { throw URLError(.dataLengthExceedsMaximum) }
        let input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = [argument]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw URLError(.cannotOpenFile) }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // A cancellation may arrive before run() has published the child PID.
        if cancelled?.wait(timeout: .now()) == .success { throw CancellationError() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 65) { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        try writer.write(contentsOf: data)
        try writer.close()
        let result = try read(output.fileHandleForReading, limit: maxOutput)
        process.waitUntilExit()
        guard process.terminationStatus == 0, !result.isEmpty else { throw URLError(.cannotDecodeContentData) }
        return result
    }

    static func read(_ handle: FileHandle, limit: Int) throws -> Data {
        var data = Data()
        while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
            guard data.count + chunk.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(chunk)
        }
        return data
    }

    @MainActor static func temporaryStore(_ cookies: [HTTPCookie]) async -> WKWebsiteDataStore {
        let store = WKWebsiteDataStore.nonPersistent()
        for cookie in cookies { await store.httpCookieStore.setCookie(cookie) }
        return store
    }

    @MainActor static func serve() async -> Never {
        // Never open a persistent profile in a second application instance.
        alarm(60)
        let reply: Reply
        do {
            let (url, cookies) = try unpack(read(.standardInput, limit: maxInput))
            let store = await temporaryStore(cookies)
            let source = WatchSource(url: url.absoluteString)
            let (events, _) = try await WatchCollector(target: url).render(source, store: store)
            reply = Reply(events: events)
        } catch {
            reply = Reply(error: error.localizedDescription)
        }
        guard let data = try? JSONEncoder().encode(reply), data.count <= maxOutput else { exit(1) }
        do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(1) }
        exit(0)
    }
}
