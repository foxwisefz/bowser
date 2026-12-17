import BowserSurfaceKit
import CryptoKit
import Foundation

/// Only explicit, verified learned-list reads enter this detector. The pending
/// step is confined to one window and never survives a browser restart.
@MainActor final class ListWorkflows {
    struct Suggestion: Identifiable {
        let first: LearnedList
        let second: LearnedList
        let count: Int
        var id: String { "workflow-" + first.id.uuidString + "-" + second.id.uuidString }
        var title: String { first.name + " → " + second.name }
        var sources: String { [first, second].compactMap { $0.page.host }.joined(separator: " → ") }
    }
    private struct Pair: Codable {
        let first: UUID
        let second: UUID
        var times: [Date] = []
        var dismissed = false
        func involves(_ ids: Set<UUID>) -> Bool { ids.contains(first) || ids.contains(second) }
    }
    private struct Step {
        let id: UUID
        let time: Date
    }
    private let root: URL
    private var pending = [String: [String: Step]]()
    private var cache = [String: [Pair]]()
    private let lifetime: TimeInterval = 14 * 86400

    init(root: URL) { self.root = root }

    private func file(_ account: String) -> URL {
        let key = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key + ".json")
    }

    private func pairs(_ account: String) -> [Pair] {
        if let saved = cache[account] { return saved }
        let records = (try? JSONDecoder().decode([Pair].self, from: Data(contentsOf: file(account)))) ?? []
        cache[account] = records
        return records
    }

    private func save(_ pairs: [Pair], account: String) throws {
        let url = file(account)
        cache[account] = pairs
        if pairs.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(pairs).write(to: url, options: .atomic)
        }
    }

    private func recent(_ account: String, now: Date) -> [Pair] {
        var records = pairs(account)
        guard records.contains(where: { now.timeIntervalSince($0.times.first ?? now) > lifetime }) else { return records }
        for i in records.indices {
            records[i].times.removeAll { now.timeIntervalSince($0) > lifetime }
        }
        records.removeAll { !$0.dismissed && $0.times.isEmpty }
        do { try save(records, account: account) }
        catch { NSLog("Could not prune expired workflows") }
        return records
    }

    func record(_ id: UUID?, account: String, window: String, now: Date = Date()) throws {
        let previous = pending[account]?[window]
        pending[account] = pending[account]?.filter { now.timeIntervalSince($0.value.time) <= 600 }
        guard let id else { pending[account]?[window] = nil; return }
        pending[account, default: [:]][window] = Step(id: id, time: now)
        guard let previous, previous.id != id, (0...600).contains(now.timeIntervalSince(previous.time)) else { return }
        var records = recent(account, now: now)
        // A B A B A B should not also suggest the return trip B → A.
        if records.contains(where: { $0.first == id && $0.second == previous.id && ($0.dismissed || $0.times.count >= 3) }) { return }
        let index = records.firstIndex { $0.first == previous.id && $0.second == id }
        var pair = index.map { records.remove(at: $0) } ?? Pair(first: previous.id, second: id)
        guard !pair.dismissed else { return }
        pair.times = Array((pair.times + [now]).suffix(32))
        records.append(pair)
        if records.count > 64 { records.remove(at: records.firstIndex { !$0.dismissed } ?? 0) }
        try save(records, account: account)
    }

    func lastStep(_ account: String, window: String, now: Date = Date()) -> UUID? {
        guard let step = pending[account]?[window], (0...600).contains(now.timeIntervalSince(step.time)) else { return nil }
        return step.id
    }

    func suggestions(_ account: String, available: [LearnedList], now: Date = Date()) -> [Suggestion] {
        recent(account, now: now).reversed().compactMap { pair in
            guard !pair.dismissed, let first = available.first(where: { $0.id == pair.first && !$0.needsReview }),
                  let second = available.first(where: { $0.id == pair.second && !$0.needsReview }) else { return nil }
            let count = pair.times.filter { (0...lifetime).contains(now.timeIntervalSince($0)) }.count
            return count >= 3 ? Suggestion(first: first, second: second, count: count) : nil
        }
    }

    func dismiss(_ flow: Suggestion, account: String) throws {
        var records = pairs(account)
        guard let index = records.firstIndex(where: { $0.first == flow.first.id && $0.second == flow.second.id }) else { return }
        records[index].dismissed = true
        records[index].times = []
        records.removeAll { $0.first == flow.second.id && $0.second == flow.first.id }
        try save(records, account: account)
    }

    func forget(_ account: String, ids: Set<UUID>? = nil) throws {
        pending[account] = nil
        try save(ids.map { removed in pairs(account).filter { !$0.involves(removed) } } ?? [], account: account)
    }

    typealias Live = CommandPaletteState.Live
    static func run(_ flow: Suggestion, authorized: () -> Bool,
                    read: (LearnedList) async -> [Live]) async -> [Live]? {
        var groups = [(LearnedList, [Live])]()
        for list in [flow.first, flow.second] {
            guard !Task.isCancelled, authorized() else { return nil }
            let rows = await read(list)
            guard !Task.isCancelled, !rows.isEmpty else { return nil }
            guard rows.contains(where: { if case .item = $0.action { return true }; return false }) else {
                return [.init("Check " + list.name, "Workflow stopped · " + (list.page.host ?? ""),
                              "Source", .source(list.page.absoluteString))]
            }
            guard authorized() else { return nil }
            groups.append((list, rows))
        }
        return combined(groups)
    }

    /// Interleave so a long first list never pushes the second below the fold.
    static func combined(_ groups: [(LearnedList, [Live])]) -> [Live] {
        var rows = [Live]()
        for i in 0..<(groups.map { $0.1.count }.max() ?? 0) {
            for (list, items) in groups where items.indices.contains(i) {
                let row = items[i]
                rows.append(Live(row.title, list.name + " · " + row.detail, row.badge, row.action))
            }
        }
        return rows
    }
}
