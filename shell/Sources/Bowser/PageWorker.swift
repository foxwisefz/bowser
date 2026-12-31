import WebKit

/// A separate process bounds the lifetime of WebKit graphics and session data.
/// The parent selects the operation. No mode accepts page-provided scripts.
enum PageWorker: String, Sendable {
    case watch = "--bowser-watch-worker"
    case saved = "--bowser-saved-worker"
    case savedPages = "--bowser-saved-pages"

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
    private func launch(_ process: Process, _ executable: URL, input: Pipe, output: Pipe) throws {
        process.executableURL = executable
        process.arguments = [rawValue]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw URLError(.cannotOpenFile) }
        try process.run()
    }

    func exchange(_ process: Process, _ executable: URL, _ data: Data,
                  cancelled: DispatchSemaphore? = nil) throws -> Data {
        guard data.count <= Self.maxInput else { throw URLError(.dataLengthExceedsMaximum) }
        let input = Pipe(), output = Pipe()
        try launch(process, executable, input: input, output: output)
        let writer = input.fileHandleForWriting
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

    // Only foreground sync and scrolling keep a worker between pages.
    // Send the scoped session once. After that an empty frame means "continue".
    final class Pages: Sendable {
        private let process = Process()
        private let input = Pipe(), output = Pipe()
        private let cancelled = DispatchSemaphore(value: 0)
        private let queue = DispatchQueue(label: "Bowser.Saved.pages", qos: .utility)
        var running: Bool { process.isRunning }
        deinit { stop() }
        func stop() {
            cancelled.signal()
            if process.isRunning { process.terminate() }
        }

        func next(_ payload: Data, executable: URL) async throws -> Data {
            try Task.checkCancellation()
            let result: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async { [self] in
                        do {
                            guard payload.count <= PageWorker.maxInput else { throw URLError(.dataLengthExceedsMaximum) }
                            if !payload.isEmpty {
                                try PageWorker.savedPages.launch(process, executable, input: input, output: output)
                            }
                            guard cancelled.wait(timeout: .now()) != .success, running else { throw CancellationError() }
                            let timeout = DispatchWorkItem { [weak self] in self?.stop() }
                            DispatchQueue.global().asyncAfter(deadline: .now() + 50, execute: timeout)
                            defer { timeout.cancel() }
                            try Self.write(payload, to: input.fileHandleForWriting)
                            let data = try Self.read(output.fileHandleForReading, limit: PageWorker.maxOutput)
                            continuation.resume(returning: data)
                        } catch {
                            stop()
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: { stop() }
            try Task.checkCancellation()
            return result
        }

        static func write(_ data: Data, to handle: FileHandle) throws {
            guard data.count <= PageWorker.maxOutput else { throw URLError(.dataLengthExceedsMaximum) }
            var length = UInt32(data.count).bigEndian
            try handle.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
            try handle.write(contentsOf: data)
        }

        static func read(_ handle: FileHandle, limit: Int) throws -> Data {
            func exactly(_ count: Int) throws -> Data {
                var result = Data()
                while result.count < count {
                    guard let part = try handle.read(upToCount: count - result.count), !part.isEmpty else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    result.append(part)
                }
                return result
            }
            let size = try exactly(4).reduce(0) { ($0 << 8) | Int($1) }
            guard size <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            return try exactly(size)
        }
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
