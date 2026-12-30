import AppKit
import SwiftUI
import HistoryCore

/// Saved has its own consent, storage directory and account partition. It
/// shares the on-device model with History, never its retention policy.
@MainActor final class SavedLibrary: ObservableObject {
    static let command = "Saved — Search X likes and bookmarks"
    static func interval(lowPower: Bool) -> TimeInterval { lowPower ? 3600 : 900 }
    private static var libraries = [String: SavedLibrary]()
    private static var checking = false

    static func key(_ profile: Profile) -> String {
        HistoryRecord.digest(BowserPaths.home.path + "/" + TabArchiveStore.profileKey(profile))
    }

    static func library(_ profile: Profile) -> SavedLibrary {
        let id = key(profile)
        if let library = libraries[id] { return library }
        let library = SavedLibrary(profile)
        libraries[id] = library
        return library
    }

    // Use regular maintenance, including when the browser is in the background.
    // No launch timer, browser tab or network request for unconnected profiles.
    static func checkDueProfiles() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let keys = Set(Profile.all.map { key($0) })
        for id in libraries.keys.filter({ !keys.contains($0) }) {
            libraries.removeValue(forKey: id)?.close()
        }
        for profile in Profile.all {
            guard UserDefaults.standard.data(forKey: preference(profile)) != nil else { continue }
            let source = library(profile)
            if source.due(at: Date(), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) {
                await source.refresh()
            }
        }
    }

    static func show(_ profile: Profile, query: String = "") {
        let source = library(profile)
        if source.window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 630),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: SavedView(source: source))
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 760, height: 630))
            window.center()
            source.window = window
        }
        source.window?.title = "Saved — " + profile.name
        source.window?.deminiaturize(nil)
        source.window?.makeKeyAndOrderFront(nil)
        source.collection = nil
        source.query = query
        source.search()
        source.focusID = UUID()
    }

    struct Connection: Codable {
        let account: String
        var collections: Set<SavedX.Collection>
        var automatic = true
        var needsSignIn = false
        var lastAttempt: Date?
        var lastSuccess: Date?
        var newCount = 0
        var failed: [SavedX.Collection] = []
    }

    private static func preference(_ profile: Profile) -> String { "saved.x.connection." + key(profile) }
    typealias Reader = @MainActor (SavedX.Check, Profile) async throws -> SavedX.Batch

    let profile: Profile
    private var window: NSWindow?
    private let worker: HistoryWorkerClient
    private let defaults: UserDefaults
    private let read: Reader
    private var lookup: Task<Void, Never>?
    private var indexing: Task<Void, Never>?
    private var closed = false
    private var valid: Bool {
        !closed && Profile.all.contains { Self.key($0) == Self.key(profile) }
    }
    var account: String { connection?.account ?? "" }
    var automatic: Bool {
        get { connection?.automatic == true }
        set { connection?.automatic = newValue }
    }
    @Published private(set) var connection: Connection? {
        didSet {
            if let connection, let data = try? JSONEncoder().encode(connection) {
                defaults.set(data, forKey: Self.preference(profile))
            } else {
                defaults.removeObject(forKey: Self.preference(profile))
            }
        }
    }
    @Published private(set) var detected: String?
    @Published private(set) var focusID = UUID()
    @Published var query = "" { didSet { if oldValue != query { search() } } }
    @Published var collection: SavedX.Collection? { didSet { if oldValue != collection { search() } } }
    @Published private(set) var items = [HistoryHit]()
    @Published private(set) var progress: String?
    @Published private(set) var warning: String?
    @Published private(set) var count = 0
    @Published private(set) var pending = 0
    @Published private(set) var more = false
    @Published private(set) var searching = false
    @Published private(set) var searchError = false
    @Published private(set) var indexError = false
    @Published private(set) var keywordFallback = false
    var busy: Bool { progress != nil }

    init(_ profile: Profile, defaults: UserDefaults = .standard, worker: HistoryWorkerClient? = nil,
         read: @escaping Reader = { try await $0.run(in: $1) }) {
        self.profile = profile
        self.defaults = defaults
        self.worker = worker ?? HistoryWorkerClient(directory: BowserPaths.home.appendingPathComponent("saved"),
                                                     model: HistoryModelDownload.file, saved: true)
        self.read = read
        if let data = defaults.data(forKey: Self.preference(profile)),
           let value = try? JSONDecoder().decode(Connection.self, from: data),
           SavedX.handle(value.account) == value.account, !value.collections.isEmpty {
            connection = value
        }
    }

    private func close() {
        closed = true
        lookup?.cancel()
        indexing?.cancel()
        worker.stop()
        window?.close()
        window = nil
    }

    func due(at date: Date, lowPower: Bool) -> Bool {
        guard let connection, !busy, connection.automatic, !connection.needsSignIn, valid else { return false }
        guard let last = connection.lastAttempt else { return true }
        return date < last || date.timeIntervalSince(last) >= Self.interval(lowPower: lowPower)
    }

    func identify() async {
        guard !busy, connection == nil, valid else { return }
        progress = "Checking your X account…"
        defer { progress = nil }
        warning = nil
        detected = nil
        do {
            let batch = try await read(.identify, profile)
            guard valid, let handle = SavedX.handle(batch.account) else { throw SiteSessionReader.Failure.unavailable }
            detected = handle
        } catch SiteSessionReader.Failure.signedOut {
            warning = "Sign in to X in \(profile.name), then try again."
        } catch { warning = "Couldn’t confirm your X account. Open X in this profile and try again." }
    }

    func connect(_ collections: Set<SavedX.Collection>, automatic: Bool) async {
        guard !busy, valid, connection == nil, let detected, !collections.isEmpty else { return }
        connection = Connection(account: detected, collections: collections, automatic: automatic)
        self.detected = nil
        focusID = UUID()
        await refresh()
    }

    // Turning off a source prevents future reads without erasing earlier saves.
    func select(_ collection: SavedX.Collection, enabled: Bool) {
        guard !busy, valid, var current = connection else { return }
        if enabled {
            guard current.collections.insert(collection).inserted else { return }
            current.lastAttempt = nil
        } else {
            guard current.collections.count > 1, current.collections.remove(collection) != nil else { return }
            current.failed.removeAll { $0 == collection }
        }
        connection = current
    }

    private func send(_ op: String, batch: [HistoryRecord]? = nil, key: String? = nil,
                      text: String? = nil, collection: SavedX.Collection? = nil, offset: Int = 0) async throws -> HistoryResponse {
        guard valid, !account.isEmpty else { throw CancellationError() }
        let owner = account
        var request = HistoryRequest(op, profile: Self.key(profile) + "/x/" + owner, query: text, key: key)
        request.batch = batch
        request.collection = collection?.rawValue
        request.offset = offset
        let response = try await worker.send(request)
        guard valid, owner == account else { throw CancellationError() }
        guard response.error == nil else { throw HistoryStore.Failure.database }
        return response
    }

    func refresh() async {
        guard !busy, valid, let current = connection else { return }
        warning = nil
        progress = "Checking X…"
        defer { progress = nil }
        connection?.lastAttempt = Date()
        var failed = [SavedX.Collection]()
        var records = [HistoryRecord]()
        let importedAt = Date()
        for collection in SavedX.Collection.allCases where current.collections.contains(collection) {
            progress = "Checking \(collection.title.lowercased())…"
            do {
                try Task.checkCancellation()
                let batch = try await read(.read(collection, current.account), profile)
                try Task.checkCancellation()
                guard valid, current.account == account else { return }
                records += try batch.records(for: current.account, collection: collection, now: importedAt)
            } catch SiteSessionReader.Failure.signedOut {
                // A switch during a run discards even the preceding collection.
                connection?.needsSignIn = true
                return
            } catch is CancellationError { return }
            catch { failed.append(collection) }
        }
        guard valid, !Task.isCancelled else { return }
        connection?.failed = failed
        guard failed.count < current.collections.count else { return }
        do {
            let result = try await send("archive", batch: records)
            connection?.lastSuccess = Date()
            connection?.newCount = result.inserted ?? 0
            connection?.needsSignIn = false
            count = result.stats?.records ?? 0
            pending = result.stats?.pending ?? 0
            if window?.isVisible == true { search() }
            index()
        } catch { warning = "Couldn’t save these posts on this Mac. Check free space and try again." }
    }

    func index() {
        guard indexing == nil, HistoryModelDownload.shared.ready, connection != nil, pending > 0 else { return }
        indexError = false
        indexing = Task {
            defer { indexing = nil }
            do {
                while !Task.isCancelled {
                    let response = try await send("index")
                    try Task.checkCancellation()
                    pending = response.stats?.pending ?? 0
                    if !response.indexed || pending == 0 { break }
                    try await Task.sleep(for: .milliseconds(150))
                }
                if !Task.isCancelled, window?.isVisible == true, !query.isEmpty { search() }
            } catch {
                if !Task.isCancelled { indexError = true }
            }
        }
    }

    func results(for text: String, collection: SavedX.Collection? = nil, offset: Int = 0) async throws -> HistoryResponse {
        try await send("search", text: String(text.prefix(512)), collection: collection, offset: offset)
    }

    func search(append: Bool = false) {
        lookup?.cancel()
        guard connection != nil else { return }
        searching = true
        searchError = false
        lookup = Task {
            defer { if !Task.isCancelled { searching = false } }
            do {
                if !append && !query.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                let result = try await results(for: query, collection: collection, offset: append ? items.count : 0)
                try Task.checkCancellation()
                let page = result.hits.prefix(HistoryRequest.savedPageSize)
                if append {
                    let existing = Set(items.map(\.id))
                    items += page.filter { !existing.contains($0.id) }
                } else { items = Array(page) }
                more = result.hits.count > HistoryRequest.savedPageSize
                count = result.stats?.records ?? 0
                pending = result.stats?.pending ?? 0
                keywordFallback = result.keywordFallback == true
                if pending > 0, !busy, !indexError { index() }
            } catch { if !Task.isCancelled { searchError = true } }
        }
    }

    func forget(_ hit: HistoryHit) async {
        guard !busy, items.contains(where: { $0.id == hit.id }) else { return }
        progress = "Removing post…"
        defer { progress = nil }
        do {
            _ = try await send("forget", key: hit.record.url)
            items.removeAll { $0.id == hit.id }
            search()
        } catch { warning = "Couldn’t remove this post. Try again." }
    }

    func disconnect() async {
        guard !busy, connection != nil else { return }
        progress = "Erasing Saved…"
        defer { progress = nil }
        lookup?.cancel()
        indexing?.cancel()
        automatic = false
        do {
            _ = try await send("delete")
            connection = nil
            items = []
            query = ""
            collection = nil
            count = 0
            pending = 0
            warning = nil
            more = false
            searching = false
            searchError = false
            indexError = false
            keywordFallback = false
            worker.stop()
        } catch { warning = "Couldn’t erase Saved. Automatic checks are paused. Please retry." }
    }

    func open(_ url: String) {
        guard valid, let app = NSApp.delegate as? AppDelegate,
              let target = ModDestination(url: url, profile: profile.id) else { return }
        target.open(in: app)
    }
}
