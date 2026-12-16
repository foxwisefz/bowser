import Foundation

struct WatchRun: Identifiable, Codable, Equatable {
    var id = UUID()
    var source: String
    var started: Date
    var finished: Date
    var manual: Bool
    var batch: UUID?
    var analysis: String?
    var error: String?
    var sampled = 0
    var added = [UUID]()
    var updated = [UUID]()
    var earlier = 0

    var outcome: String {
        if let error { return error }
        var parts = [String]()
        if !added.isEmpty { parts.append("\(added.count) collected") }
        if earlier > 0 { parts.append("\(earlier) previously published") }
        if !updated.isEmpty { parts.append("\(updated.count) updated") }
        if parts.isEmpty { parts.append("No changes") }
        return parts.joined(separator: " · ")
    }
}

extension WatchProject {
    var activeSources: [WatchSource] { paused ? [] : sources.filter(\.enabled) }

    func due(_ source: WatchSource) -> Date {
        source.checked?.addingTimeInterval(Double(intervalMinutes) * 60) ?? .distantPast
    }

    var nextCheck: Date? { activeSources.map(due).min() }

    var pendingItems: [WatchEvent] {
        let ids = Set(unreviewed ?? [])
        return events.filter { ids.contains($0.id) }
    }

    var digest: String {
        let groups = Dictionary(grouping: pendingItems) { item in
            (updates ?? []).contains(item.id) ? "updated" : item.kind.lowercased()
        }
        if groups.isEmpty { return "All caught up" }
        return groups.keys.sorted().map { key in
            let count = groups[key]!.count
            let name = key == "press" ? "article" : key
            return "\(count) " + name + (count == 1 || key == "updated" ? "" : "s")
        }.joined(separator: " · ")
    }

    mutating func reviewed() {
        unreviewed = []
        updates = []
    }

    mutating func finishCheck(index: Int, started: Date, finished: Date = Date(), manual: Bool,
                              items: [WatchEvent], error: String? = nil, batch: UUID? = nil) -> WatchRun {
        let source = sources[index]
        var run = WatchRun(source: source.url, started: started, finished: finished, manual: manual,
                           batch: batch, error: error, sampled: items.count)
        if let error {
            sources[index].failed(error, at: finished)
        } else {
            sources[index].checked = finished
            sources[index].success = finished
            sources[index].error = nil
            for item in items {
                let old = events.filter { $0.url == item.url }.max { $0.captured < $1.captured }
                if record(item) {
                    run.added.append(item.id)
                    if let last = source.success, let published = item.published, published < last {
                        run.earlier += 1
                    }
                } else if let old, let latest = events.first(where: { $0.id == old.id }), latest != old {
                    run.updated.append(old.id)
                }
            }
            let previous = Set(unreviewed ?? [])
            updates = Array(Set(updates ?? []).union(Set(run.updated).subtracting(previous)))
            unreviewed = Array(previous.union(run.added).union(run.updated))
        }
        runs = Array(((runs ?? []) + [run]).suffix(500))
        return run
    }
}

extension WatchReading {
    var fields: [String: String] {
        var result = [String: String]()
        for part in value.components(separatedBy: " · ") {
            let words = part.split(separator: " ", maxSplits: 1)
            guard words.count == 2 else { continue }
            let label = String(words[1]).lowercased()
            let key = ["reply": "replies", "like": "likes", "view": "views",
                       "repost": "reposts", "bookmark": "bookmarks"][label] ?? label
            result[key] = String(words[0])
        }
        return result
    }

    // Profile cards may omit fields that appear on the full post.
    func hasChanges(since history: [WatchReading]) -> Bool {
        guard let last = history.last else { return true }
        if last.value == value { return false }
        let observed = fields
        return observed.isEmpty || observed.contains { key, count in
            history.reversed().lazy.compactMap { $0.fields[key] }.first != count
        }
    }
}

extension WatchEvent {
    var engagementChange: String? {
        guard metrics.count > 1, let latest = metrics.last else { return nil }
        let counts = latest.fields
        var summary = [String]()
        for key in ["views", "likes", "reposts", "replies", "bookmarks"] {
            guard let current = counts[key],
                  let previous = metrics.dropLast().reversed().lazy.compactMap({ $0.fields[key] }).first,
                  let now = Int(current.replacingOccurrences(of: ",", with: "")),
                  let then = Int(previous.replacingOccurrences(of: ",", with: "")),
                  then >= 0, now >= 0, now != then else { continue }
            summary.append((now > then ? "+" : "") + (now - then).formatted() + " " + (abs(now - then) == 1 ? (key == "replies" ? "reply" : String(key.dropLast())) : key))
        }
        return summary.isEmpty ? nil : summary.joined(separator: " · ")
    }
}

extension WatchProject {
    func status(checking: WatchSource?) -> String {
        if paused { return "Paused" }
        if let checking { return "Checking " + checking.label }
        if activeSources.isEmpty { return "No active sources" }
        return "Monitoring \(activeSources.count) " + (activeSources.count == 1 ? "source" : "sources")
    }
}
