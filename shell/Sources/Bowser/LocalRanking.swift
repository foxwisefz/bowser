import BowserSurfaceKit
import CryptoKit
import Foundation
import HistoryCore
import NaturalLanguage

/// Rerank only candidates already authorized by the source. Text and vectors
/// stay in memory. A bounded profile file holds hashed features and counters.
actor LocalRanking {
    static let changed = Notification.Name("BowserRankingChanged")
    static let shared = LocalRanking(root: BowserPaths.home.appendingPathComponent("ranking"))
    enum Kind: String, Codable { case list, history }
    struct Candidate: Sendable {
        let id: String
        let text: String
    }
    struct Stats: Codable, Equatable, Sendable {
        var first = 0, corrections = 0, successes = 0, failures = 0, ignored = 0
        var choices: Int { first + corrections }
    }
    private struct Feedback: Codable {
        var stats = Stats()
        var weights = [String: Double]()
        var recent = [String]()
        mutating func adjust(_ key: String, by change: Double) {
            let weight = weights[key, default: 0]
            weights[key] = max(-2, min(2, 0.75 * weight + change))
            recent.removeAll { $0 == key }
            recent.append(key)
            if recent.count > 512 { weights.removeValue(forKey: recent.removeFirst()) }
        }
    }

    private let root: URL
    private var cache = [URL: Feedback]()
    private var vectors = [String: [Double]]()
    private lazy var embedding = NLEmbedding.sentenceEmbedding(for: .english)
    init(root: URL) { self.root = root }

    private func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    private func file(_ account: String, _ kind: Kind) -> URL {
        root.appendingPathComponent(hash(account) + "-" + kind.rawValue + ".json")
    }
    private func load(_ file: URL) -> Feedback {
        if let saved = cache[file] { return saved }
        let value = (try? JSONDecoder().decode(Feedback.self, from: Data(contentsOf: file))) ?? Feedback()
        cache[file] = value
        return value
    }
    private func features(_ query: String) -> [String] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let skip = ["show","please","which","where","what","find","list","get","the","for","and","from"]
        let terms = words.filter { $0.count > 2 && !skip.contains($0) }
        guard !words.isEmpty else { return [] }
        return ["q:" + words.joined(separator: " ")] + Set(terms.prefix(6)).sorted().map { "w:" + $0 }
    }

    func stats(_ account: String, kind: Kind) -> Stats { load(file(account, kind)).stats }

    func reset(_ account: String, kind: Kind) throws {
        let url = file(account, kind)
        defer { NotificationCenter.default.post(name: Self.changed, object: nil) }
        cache[url] = nil
        vectors.removeAll()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func identity(_ account: String, _ id: String) -> String {
        hash(account + "\0" + id) + "."
    }

    func forget(_ account: String, kind: Kind, ids: Set<String>) {
        let url = file(account, kind)
        vectors.removeAll()
        var state = load(url)
        guard !state.weights.isEmpty else { return }
        let removed = Set(ids.map { identity(account, $0) })
        state.recent.removeAll { key in
            guard removed.contains(String(key.prefix { $0 != "." }) + ".") else { return false }
            state.weights.removeValue(forKey: key)
            return true
        }
        save(state, to: url)
    }

    /// Train on explicit choices. Abandonment is a metric only. A failed
    /// refresh should never teach the browser to prefer a broken command.
    func record(_ account: String, kind: Kind, query: String, first: String,
                chosen: String?, verified: Bool? = nil) {
        guard !query.isEmpty, query.count <= 180 else { return }
        let url = file(account, kind)
        var state = load(url)
        if let chosen {
            if chosen == first { state.stats.first += 1 } else { state.stats.corrections += 1 }
            if verified == true { state.stats.successes += 1 }
            if verified == false { state.stats.failures += 1 }
            if verified != false {
                for feature in features(query) {
                    let key = hash(account + "\0" + feature)
                    state.adjust(identity(account, chosen) + key, by: 1)
                    if first != chosen { state.adjust(identity(account, first) + key, by: -1) }
                }
            }
        } else { state.stats.ignored += 1 }
        save(state, to: url)
    }

    private func save(_ state: Feedback, to url: URL) {
        cache[url] = state
        NotificationCenter.default.post(name: Self.changed, object: nil)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } catch { NSLog("Could not persist local ranking preferences") }
    }

    private func vector(_ text: String, account: String) -> [Double]? {
        let label = String(text.prefix(180))
        let key = hash(account + "\0" + label)
        if let cached = vectors[key] { return cached }
        guard let values = embedding?.vector(for: label) else { return nil }
        let length = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard length > 0 else { return nil }
        let unit = values.map { $0 / length }
        if vectors.count >= 384 { vectors.removeAll(keepingCapacity: true) }
        vectors[key] = unit
        return unit
    }

    func scores(_ account: String, kind: Kind, query: String, candidates: [Candidate]) -> [Double] {
        guard candidates.count <= 96, !Task.isCancelled, (3...180).contains(query.count), !candidates.isEmpty else { return [] }
        let state = load(file(account, kind))
        let keys = features(query).map { hash(account + "\0" + $0) }
        let context = vector(query, account: account)
        var result = [Double]()
        for item in candidates {
            guard !Task.isCancelled else { return [] }
            var score = 0.0
            if let context, let words = vector(item.text, account: account) {
                score = zip(context, words).reduce(0) { $0 + $1.0 * $1.1 }
            }
            if !state.weights.isEmpty {
                let prefix = identity(account, item.id)
                for (i, feature) in keys.enumerated() {
                    let key = prefix + feature
                    score += (state.weights[key] ?? 0) * (i == 0 ? 2 : 0.35 / Double(max(1, keys.count - 1)))
                }
            }
            result.append(score)
        }
        return result
    }

    func history(_ items: [HistorySearchItem], account: String, query: String) -> [HistorySearchItem] {
        let phrase = RecallQuery(query)?.text ?? query
        guard items.count > 1, phrase.count >= 3, !phrase.contains("://") else { return items }
        let top = items.prefix(20)
        let scores = scores(account, kind: .history, query: phrase, candidates: top.map {
            Candidate(id: $0.url, text: $0.title + " " + String($0.snippet.prefix(120)))
        })
        guard scores.count == top.count else { return items }
        // Keep retrieval order as a strong prior, especially for visual Recall.
        let weights = top.indices.map { i in
            scores[i] - Double(i) * 0.12 + (top[i].title.caseInsensitiveCompare(phrase) == .orderedSame ? 10 : 0)
        }
        return top.indices.sorted { weights[$0] == weights[$1] ? $0 < $1 : weights[$0] > weights[$1] }
            .map { top[$0] } + items.dropFirst(top.count)
    }
}
