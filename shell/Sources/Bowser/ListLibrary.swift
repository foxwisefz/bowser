import AppKit
import BowserSurfaceKit
import CryptoKit
import WebKit

@MainActor final class ListLibrary {
    static let shared = ListLibrary(root: BowserPaths.home.appendingPathComponent("learned-lists"))
    let root: URL
    init(root: URL) { self.root = root }
    private var cache = [String: [LearnedList]]()

    private func file(_ account: String) -> URL {
        let key = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key + ".json")
    }

    func lists(_ account: String) -> [LearnedList] {
        if let value = cache[account] { return value }
        let data = try? Data(contentsOf: file(account))
        let lists = data.flatMap { try? JSONDecoder().decode([LearnedList].self, from: $0) } ?? []
        cache[account] = lists
        return lists
    }

    func replace(_ lists: [LearnedList], for account: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = file(account)
        if lists.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            try JSONEncoder().encode(lists).write(to: url, options: .atomic)
        }
        cache[account] = lists
    }

    func save(_ recipe: LearnedList, account: String) throws {
        let others = lists(account).filter { $0.id != recipe.id }
        guard !others.contains(where: { $0.matches(recipe.name) || recipe.matches($0.name) }) else {
            throw Failure.name
        }
        try replace(others + [recipe], for: account)
    }

    enum Failure: LocalizedError {
        case name, mismatch, missing, unsafe, changed, unchanged
        var errorDescription: String? {
            switch self {
            case .name: "Choose a different name of up to 50 characters."
            case .mismatch: "A fresh load didn’t reproduce that list. Use a view whose filters survive a reload."
            case .missing: "No list found. Look for a table or list with at least two same-site links."
            case .unsafe: "Choose a regular HTTPS list page without account links or sensitive parameters."
            case .unchanged: "The list hasn’t changed. Apply a filter, then use Learn on the result."
            case .changed: "The tab changed. Start again from the list you want."
            }
        }
    }

    func verify(_ sample: LearnedList.Candidate, page: URL, name: String, store: WKWebsiteDataStore,
                feed: URL?) async throws -> LearnedList {
        let route = LearnedList.route(sample.rows)
        var result = LearnedList(id: UUID(), name: name, page: page, kind: sample.kind, heading: sample.heading,
                                 route: route, verified: Date())
        guard let region = try? await result.renderedRegion(store), LearnedList.agrees(sample.rows, region.rows) else {
            throw Failure.mismatch
        }
        result.filters = region.filters
        result.operation = region.operation
        let rows = region.rows
        if let feed, !Task.isCancelled,
           let data = try? await LearnedFeed.fetch(feed, page: page),
           let schema = try? LearnedFeed.infer(data: data, url: feed, page: page, sample: sample.rows),
           let second = try? await schema.read(page: page, route: route), LearnedList.agrees(rows, second) {
            result.feed = schema
        }
        try Task.checkCancellation()
        return result
    }

    func results(_ recipe: LearnedList, profile: Profile, store: WKWebsiteDataStore,
                 verified: (([LearnedList.Row]) -> Void)? = nil) async -> [CommandPaletteState.Live] {
        let account = profile.siteAccount
        guard store.isPersistent, store.identifier == profile.dataStore.identifier,
              lists(account).contains(where: { $0.id == recipe.id && $0.page == recipe.page }) else { return [] }
        var discovered: ListOperation?
        let rows: [LearnedList.Row]?
        if recipe.feed == nil || recipe.operation?.direct != nil {
            let region = try? await recipe.liveRegion(store)
            rows = region?.rows
            discovered = region?.operation
        } else { rows = try? await recipe.run(store) }
        guard !Task.isCancelled, var current = lists(account).first(where: { $0.id == recipe.id }) else { return [] }
        if let rows, !rows.isEmpty {
            if recipe.feed == nil || recipe.operation?.direct != nil { current.operation = discovered }
            current.runs += 1
            current.verified = Date()
            current.needsReview = false
        } else { current.needsReview = true }
        try? save(current, account: account)
        if let rows, !rows.isEmpty { verified?(rows) }
        return Self.liveRows(rows ?? [], recipe: recipe, profile: profile)
    }

    static func liveRows(_ rows: [LearnedList.Row], recipe: LearnedList, profile: Profile) -> [CommandPaletteState.Live] {
        typealias Live = CommandPaletteState.Live
        let host = recipe.page.host ?? ""
        var results = rows.map { Live($0.title, ($0.state.map { $0.capitalized + " · " } ?? "") + host + "  ·  " + profile.name, "Live", .item($0.url.absoluteString)) }
        results.append(Live(results.isEmpty ? "Couldn’t verify this list" : "Open " + recipe.name,
                            results.isEmpty ? "Open the source to check sign-in or filters" : host,
                            "Source", .source(recipe.page.absoluteString)))
        return results
    }
}
