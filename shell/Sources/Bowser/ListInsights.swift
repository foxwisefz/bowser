import BowserSurfaceKit
import CryptoKit
import Foundation

/// Local, profile-scoped observations for explicitly opened lists. Only the
/// latest fingerprints survive a check. No titles, URLs or query text on disk.
@MainActor final class ListInsights {
    typealias Live = CommandPaletteState.Live
    struct Prediction {
        let list: LearnedList
        let reason: String
        var command: String { "list-" + list.id.uuidString }
    }
    struct Check {
        fileprivate let account: String
        fileprivate let generation: Int
        fileprivate let id: UUID
        fileprivate let snapshot: Snapshot
        let badges: [String: String]
        let summary: String?

        func display(_ results: [Live]) -> [Live] {
            guard let summary else { return results }
            var changed = [Live](), rest = [Live]()
            for row in results {
                switch row.action {
                case .item(let url):
                    if let badge = badges[url] {
                        changed.append(.init(row.title, row.detail, badge, row.action))
                    } else { rest.append(row) }
                case .source:
                    rest.append(.init(row.title, summary + " · " + row.detail, row.badge, row.action))
                default: rest.append(row)
                }
            }
            var displayed = changed + rest
            if let first = displayed.first, case .item = first.action {
                displayed[0] = Live(first.title, summary + " · " + first.detail, first.badge, first.action)
            }
            return displayed
        }
    }
    fileprivate struct Snapshot: Codable {
        let date: Date
        let items: [String: String]
        // Derived counts only. Optional fields keep older baselines readable.
        var summary: String?
        var attention: Int?
        var changed: Bool?
    }
    private struct Visit: Codable {
        let date: Date
        let hour: Int
        let sameSite: Bool
    }
    private struct Entry: Codable {
        var visits = [Visit]()
        var latest: Snapshot?
        var mutedUntil: Date?
    }
    private let root: URL
    private var generations = [String: Int]()
    private var cache = [String: [UUID: Entry]]()
    private let fortnight: TimeInterval = 14 * 86400
    init(root: URL) { self.root = root }

    private func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8)).prefix(16)).base64EncodedString()
    }
    private func file(_ account: String) -> URL {
        root.appendingPathComponent(digest(account).replacingOccurrences(of: "/", with: "_") + ".json")
    }
    private func entries(_ account: String) -> [UUID: Entry] {
        if let records = cache[account] { return records }
        let records = (try? JSONDecoder().decode([UUID: Entry].self, from: Data(contentsOf: file(account)))) ?? [:]
        cache[account] = records
        return records
    }
    private func save(_ records: [UUID: Entry], account: String) throws {
        cache[account] = records
        let url = file(account)
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(records).write(to: url, options: .atomic)
        }
    }

    func compare(_ rows: [LearnedList.Row], list: LearnedList, account: String, now: Date = Date()) -> Check? {
        guard (1...80).contains(rows.count) else { return nil }
        let salt = account + "\0" + list.id.uuidString + "\0"
        let previous = entries(account)[list.id]?.latest
        var items = [String: String](), badges = [String: String]()
        var added = 0, changed = 0, resolved = 0
        for row in rows {
            let url = row.url.absoluteString
            let key = digest(salt + url)
            guard items[key] == nil else { return nil }
            let state = row.state?.lowercased() ?? ""
            let done = ["resolved", "completed", "fixed"].contains(state)
            let review = row.needsReview.map { $0 ? "yes" : "no" } ?? ""
            let marker = done ? "d" : (state.isEmpty ? "?" : "s")
            let value = marker + digest(salt + row.title + "\0" + state + "\0" + review)
            items[key] = value
            guard let previous else { continue }
            if let prior = previous.items[key] {
                if prior == value { continue }
                if done && prior.hasPrefix("s") { resolved += 1; badges[url] = "Resolved" }
                else { changed += 1; badges[url] = "Changed" }
            } else { added += 1; badges[url] = "New" }
        }
        let gone = previous?.items.keys.filter { items[$0] == nil }.count ?? 0
        let summary = previous.map { _ in
            let parts = [(added,"new"), (changed,"changed"), (resolved,"resolved"), (gone,"left this view")]
                .compactMap { count, label in count > 0 ? "\(count) \(label)" : nil }
            return parts.isEmpty ? "No changes since last check" : parts.joined(separator: " · ")
        }
        return Check(account: account, generation: generations[account, default: 0], id: list.id, snapshot: Snapshot(date: now, items: items,
                     summary: summary, attention: rows.filter { ListBriefing.attention($0) != nil }.count,
                     changed: !badges.isEmpty || gone > 0),
                     badges: badges, summary: summary)
    }

    func remember(_ check: Check, list: LearnedList, account: String, host: String?, train: Bool) throws {
        guard check.account == account, check.generation == generations[account, default: 0], check.id == list.id else { return }
        var records = entries(account)
        var entry = records[list.id] ?? Entry()
        let now = check.snapshot.date
        if let last = entry.latest, last.date >= now { return }
        entry.latest = check.snapshot
        if train {
            entry.visits.removeAll { now.timeIntervalSince($0.date) > fortnight }
            let visit = Visit(date: now, hour: Calendar.current.component(.hour, from: now),
                              sameSite: host != nil && host == list.page.host)
            // Refreshing repeatedly in one sitting counts as one observation.
            if let last = entry.visits.last, now.timeIntervalSince(last.date) < 600 { entry.visits.removeLast() }
            entry.visits = Array((entry.visits + [visit]).suffix(32))
        }
        records[list.id] = entry
        if records.count > 48, let oldest = records.min(by: {
            ($0.value.latest?.date ?? .distantPast) < ($1.value.latest?.date ?? .distantPast)
        })?.key { records[oldest] = nil }
        try save(records, account: account)
    }

    func predict(_ lists: [LearnedList], account: String, host: String?, after previous: UUID?,
                 flows: [ListWorkflows.Suggestion], now: Date = Date()) -> Prediction? {
        var records = entries(account)
        var expired = false
        for (id, record) in records {
            if let first = record.visits.first, now.timeIntervalSince(first.date) > fortnight {
                records[id]?.visits.removeAll { now.timeIntervalSince($0.date) > fortnight }
                expired = true
            }
        }
        if expired {
            do { try save(records, account: account) }
            catch { NSLog("Could not prune old prediction activity") }
        }
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: now)
        var best: (Int, Prediction)?
        for list in lists where !list.needsReview && list.id != previous {
            let entry = records[list.id] ?? Entry()
            guard (entry.mutedUntil ?? .distantPast) <= now else { continue }
            let recent = entry.visits.filter { (0...fortnight).contains(now.timeIntervalSince($0.date)) }
            let site = host != nil && host == list.page.host && recent.filter(\.sameSite).count >= 3
            let similar = recent.filter { abs($0.hour - hour) <= 1 || abs($0.hour - hour) == 23 }
            let routine = similar.count >= 3 && Set(similar.map { calendar.startOfDay(for: $0.date) }).count >= 2
            let pair = flows.first { $0.first.id == previous && $0.second.id == list.id }
            guard pair != nil || site || routine else { continue }
            let score = (pair == nil ? 0 : 100) + (site ? 40 : 0) + (routine ? 35 : 0) + recent.count
            let reason = pair.map { "Usually after " + $0.first.name } ??
                (site ? "Often checked on this site" : "Often checked around this time")
            if score > (best?.0 ?? 0) { best = (score, Prediction(list: list, reason: reason)) }
        }
        return best?.1
    }

    func current(_ source: ListBriefing.Source, account: String) -> Bool {
        let entry = entries(account)[source.id]
        return source.generation == generations[account, default: 0] && entry?.latest?.date == source.date &&
            (entry?.mutedUntil ?? .distantPast) <= Date()
    }

    func briefing(_ lists: [LearnedList], account: String, predicted: UUID?, host: String?,
                  now: Date = Date()) -> [ListBriefing.Source] {
        let records = entries(account)
        var ranked = [(Int, ListBriefing.Source)]()
        for list in lists where !list.needsReview {
            let entry = records[list.id] ?? Entry()
            guard (entry.mutedUntil ?? .distantPast) <= now else { continue }
            let last = entry.latest
            let visits = entry.visits.filter { (0...fortnight).contains(now.timeIntervalSince($0.date)) }
            let source = ListBriefing.Source(generation: generations[account, default: 0], list: list, date: last?.date, summary: last?.summary,
                                            attention: last?.attention ?? 0, changed: last?.changed ?? false)
            var score = visits.count
            if list.id == predicted { score += 100 }
            if host != nil && host == list.page.host { score += 10 }
            if last != nil { score += 5 }
            if let date = last?.date, now.timeIntervalSince(date) < 86400 {
                if source.attention > 0 { score += 35 }
                if source.changed { score += 15 }
            }
            ranked.append((score, source))
        }
        ranked.sort { $0.0 == $1.0 ? $0.1.list.verified > $1.1.list.verified : $0.0 > $1.0 }
        // Give other sites a chance before filling the remaining slots.
        var hosts = Set<String>()
        var unique = [ListBriefing.Source](), rest = [ListBriefing.Source]()
        for (_, source) in ranked {
            if hosts.insert(source.list.page.host ?? "").inserted { unique.append(source) }
            else { rest.append(source) }
        }
        return Array((unique + rest).prefix(4))
    }

    func mute(_ id: UUID, account: String, now: Date = Date()) throws {
        var records = entries(account)
        records[id, default: Entry()].mutedUntil = now.addingTimeInterval(fortnight)
        try save(records, account: account)
    }

    func forget(_ account: String, ids: Set<UUID>? = nil) throws {
        generations[account, default: 0] += 1
        try save(ids.map { removed in entries(account).filter { !removed.contains($0.key) } } ?? [:], account: account)
    }
}
