import Foundation

struct WatchSource: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: String
    var checked: Date?
    var success: Date?
    var error: String?
    var enabled = true
    var gaps: [WatchReading]?
    var learned: LearnedWatch?

    mutating func failed(_ reason: String, at date: Date) {
        checked = date
        if error != reason {
            gaps = Array(((gaps ?? []) + [WatchReading(at: date, value: reason)]).suffix(100))
        }
        error = reason
    }

    static func validated(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), host.contains("."),
              url.user == nil, url.password == nil, url.port == nil,
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              host.last?.isLetter == true else { return nil }
        if host == "x.com" || host == "www.x.com" {
            let parts = url.pathComponents.dropFirst()
            guard let first = parts.first?.lowercased(), !["messages","i","home","settings","notifications","compose","chat","login","account"].contains(first),
                  (parts.count == 1 || (parts.count == 2 && parts.last == "with_replies") ||
                   (parts.count == 3 && parts.dropFirst().first == "status" && UInt64(parts.last ?? "") != nil)) else { return nil }
        }
        return url
    }

    var social: Bool { ["x.com", "www.x.com"].contains(URL(string: url)?.host?.lowercased() ?? "") }
}

struct WatchReading: Codable, Equatable {
    var at: Date
    var value: String
}

struct WatchEvent: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: String
    var title: String
    var body: String
    var kind: String
    var published: Date?
    var captured: Date
    var image: String?
    var media: [String] = []
    var metrics: [WatchReading] = []
    var note: String?
    var source: String?
    var listState: String?
    var date: Date { published ?? captured }

    // Animated tickers and rolling counters can dominate rendered text.
    // Retain the original for archive, comparison and full-text search.
    var readingText: String {
        guard kind == "Page" else { return body }
        return body.replacingOccurrences(of: #"(?:0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n){2,}"#,
                                         with: "… ", options: .regularExpression)
            .components(separatedBy: "\n").filter { line in
                guard line.count > 120 else { return true }
                let start = String(line.prefix(28))
                return line.components(separatedBy: start).count < 4
            }.joined(separator: "\n")
    }

    var comparableText: String {
        let text = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard URL(string: url)?.host == "x.com", url.contains("/status/") else { return text }
        // X inserts spaces around linked handles in some card layouts.
        return text.replacingOccurrences(of: #"(@\w+) +([.,!?;:])"#, with: "$1$2", options: .regularExpression)
    }

    func matches(_ query: String) -> Bool {
        let text = [title, body, url, kind, note ?? ""].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }
}

struct WatchProject: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var sources: [WatchSource]
    var events: [WatchEvent] = []
    var paused = false
    var intervalMinutes = 60
    // Older archives have no run ledger. Leave existing entries as the baseline.
    var objective: String?
    var runs: [WatchRun]?
    var unreviewed: [UUID]?
    var updates: [UUID]?

    var timeline: [WatchEvent] { events.sorted { $0.date > $1.date } }

    @discardableResult
    mutating func record(_ event: WatchEvent) -> Bool {
        if let index = events.indices.filter({ events[$0].url == event.url }).max(by: {
            events[$0].captured < events[$1].captured
        }) {
            let old = events[index]
            // A profile preview may be shorter than the canonical post. Never
            // replace a full post with a truncated card or count it as an edit.
            let post = URL(string: event.url)?.host == "x.com" && event.url.contains("/status/")
            let a = old.comparableText
            let b = event.comparableText
            let aPreview = a.trimmingCharacters(in: CharacterSet(charactersIn: "… "))
            let bPreview = b.trimmingCharacters(in: CharacterSet(charactersIn: "… "))
            if a == b || (post && (a.hasPrefix(bPreview) || b.hasPrefix(aPreview))) {
                if post && b.count > a.count { events[index].body = event.body }
                if let reading = event.metrics.last, reading.hasChanges(since: old.metrics) {
                    events[index].metrics.append(reading)
                }
                if old.media.isEmpty { events[index].media = event.media }
                return false
            }
        }
        events.append(event)
        return true
    }

    func previous(_ event: WatchEvent) -> WatchEvent? {
        events.filter { $0.url == event.url && $0.captured < event.captured }.max { $0.captured < $1.captured }
    }

    func evidence(for question: String) -> [WatchEvent] {
        let ignore = Set("what when how where which this from that does have they with their were about before after".split(separator: " ").map(String.init))
        let words = Set(question.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count > 2 && !ignore.contains($0) })
        var ranked: [(item: WatchEvent, score: Int)] = []
        for item in events {
            let score = words.filter { item.matches($0) }.count
            if words.isEmpty || score > 0 { ranked.append((item, score)) }
        }
        ranked.sort {
            if $0.score == $1.score { return $0.item.date > $1.item.date }
            return $0.score > $1.score
        }
        return ranked.prefix(8).map { $0.item }
    }

    var markdown: String {
        var output = "# \(name)\n\n## Sources and coverage\n"
        output += "\nSamples only. Headline dates come from the news feed. Website dates show capture time.\n"
        for s in sources {
            output += "\n- <\(s.url)> · last success \(s.success?.ISO8601Format() ?? "never") · \(s.error ?? (s.enabled ? "enabled" : "paused"))"
            for gap in s.gaps ?? [] { output += "\n  - \(gap.at.ISO8601Format()) · \(gap.value)" }
        }
        output += "\n\n## Playbook · observations and hypotheses\n"
        for item in timeline.reversed() {
            if let note = item.note, !note.isEmpty { output += "\n- \(note) [Evidence](\(item.url))\n" }
        }
        output += "\n## Timeline\n"
        for item in timeline.reversed() {
            output += "\n### \(item.date.ISO8601Format()) · \(item.kind) · \(item.title)\n\n<\(item.url)>\n\n"
            if let source = item.source, source != item.url { output += "Found via <\(source)>\n\n" }
            output += "Captured \(item.captured.ISO8601Format())" + (item.published == nil ? " · publication date unknown" : "") + "\n\n"
            output += item.body.split(separator: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n"
            for stat in item.metrics { output += "- \(stat.at.ISO8601Format()) · \(stat.value)\n" }
            for url in item.media { output += "\n[Media](\(url))\n" }
            if let image = item.image { output += "\n[Snapshot](\(image))\n" }
        }
        return output
    }
}

struct WatchArchive {
    let root: URL
    init(home: URL = BowserPaths.home, key: String) {
        root = home.appendingPathComponent("watch").appendingPathComponent(key)
    }

    func load() throws -> [WatchProject] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try decoder.decode(WatchProject.self, from: Data(contentsOf: $0)) }
            .sorted { $0.name < $1.name }
    }

    func save(_ project: WatchProject) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(project).write(to: file(project.id), options: .atomic)
    }

    func file(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".json") }
    func snapshot(_ name: String) -> URL? {
        guard name.hasSuffix(".jpg"), UUID(uuidString: String(name.dropLast(4))) != nil else { return nil }
        return root.appendingPathComponent(name)
    }

    func export(_ project: WatchProject, to directory: URL) throws {
        let folder = directory.appendingPathComponent("Watch-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try project.markdown.write(to: folder.appendingPathComponent("Timeline.md"), atomically: true, encoding: .utf8)
        for name in Set(project.events.compactMap(\.image)) {
            if let url = snapshot(name) { try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name)) }
        }
    }
}
