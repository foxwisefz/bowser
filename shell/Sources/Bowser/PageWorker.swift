import WebKit

/// A separate process bounds the lifetime of WebKit graphics and session data.
/// The parent selects the operation. Neither mode accepts page-provided scripts.
enum PageWorker: String, Sendable {
    case watch = "--bowser-watch-worker"
    case saved = "--bowser-saved-worker"

    static let maxInput = 512 * 1024
    static let maxOutput = 8 * 1024 * 1024

    static func accepts(_ cookie: HTTPCookie, host: String) -> Bool {
        let domain = cookie.domain.lowercased()
        return domain == host || domain == "." + host || (host == "www.x.com" && domain == ".x.com")
    }

    static func properties(_ cookies: [HTTPCookie], host: String) -> [[String: Any]] {
        cookies.filter { accepts($0, host: host) }.compactMap { cookie in
            cookie.properties.map { props in
                Dictionary(uniqueKeysWithValues: props.map { key, value in
                    (key.rawValue, (value as? URL)?.absoluteString ?? value)
                })
            }
        }
    }

    static func restore(_ list: [[String: Any]], host: String) -> [HTTPCookie] {
        list.compactMap { props in
            HTTPCookie(properties: Dictionary(uniqueKeysWithValues: props.map { (HTTPCookiePropertyKey($0.key), $0.value) }))
        }.filter { accepts($0, host: host) }
    }

    func run(_ payload: Data, executable: URL? = Bundle.main.executableURL) async throws -> Data {
        guard let executable else { throw URLError(.cannotLoadFromNetwork) }
        try Task.checkCancellation()
        let process = Process()
        let cancelled = DispatchSemaphore(value: 0)
        let result: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try self.exchange(process, executable, payload, cancelled: cancelled) })
                }
            }
        } onCancel: {
            cancelled.signal()
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        return result
    }

    // Private pipes only. Neither arguments nor files contain profile credentials.
    func exchange(_ process: Process, _ executable: URL, _ data: Data,
                         cancelled: DispatchSemaphore? = nil) throws -> Data {
        guard data.count <= Self.maxInput else { throw URLError(.dataLengthExceedsMaximum) }
        let input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = [rawValue]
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
        let result = try Self.read(output.fileHandleForReading, limit: Self.maxOutput)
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

    static func finish<T: Encodable>(_ reply: T) -> Never {
        guard let data = try? JSONEncoder().encode(reply), data.count <= maxOutput else { exit(1) }
        do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(1) }
        exit(0)
    }
}
