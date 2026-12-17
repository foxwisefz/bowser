import Foundation
import BowserSurfaceKit
import WebKit

/// The vocabulary and the possible values come from verified examples in
/// one profile. No words from the prompt are interpolated into a request.
@MainActor struct ListVariant {
    typealias Live = CommandPaletteState.Live
    let recipe: LearnedList
    let expected: [String: String]
    let examples: Set<UUID>
    var scope: String { (recipe.page.host ?? "") + recipe.page.path + (recipe.heading.isEmpty ? "" : " · " + recipe.heading) }
    var summary: String {
        expected.keys.sorted().map { expected[$0]! }.joined(separator: " · ")
    }

    private static let keys: Set<String> = ["state","status","author","user_filter","assignee","type","category","tag","label"]
    private static let people: Set<String> = ["author","user_filter","assignee"]
    private struct Example {
        let list: LearnedList
        let family: String
        let parameters: [String: String]
    }

    private static func example(_ list: LearnedList) -> Example? {
        guard !list.needsReview, ListSuggestions.eligible(list.page),
              var parts = URLComponents(url: list.page, resolvingAgainstBaseURL: false),
              let query = parts.queryItems, !query.isEmpty,
              Set(query.map { $0.name.lowercased() }).count == query.count else { return nil }
        var params = [String:String]()
        for item in query where keys.contains(item.name) {
            guard let value = item.value, !value.isEmpty else { return nil }
            params[item.name] = value
        }
        guard !params.isEmpty else { return nil }
        parts.queryItems = query.filter { !keys.contains($0.name) }.sorted { $0.name < $1.name }
        guard let base = parts.string else { return nil }
        let family = [base, list.kind, list.heading, list.route, params.keys.sorted().joined(separator: ",")].joined(separator: "\u{0}")
        return Example(list: list, family: family, parameters: params)
    }

    private static func words(_ input: String) -> [String] {
        let folded = input.folding(options: [.caseInsensitive,.diacriticInsensitive], locale: .current)
            .lowercased().replacingOccurrences(of: "’s", with: "").replacingOccurrences(of: "'s", with: "")
        return folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private struct Option: Hashable {
        let value: String
        let label: String
    }

    private static func options(_ group: [Example], key: String) -> [Option]? {
        var labels = [String:String]()
        for example in group {
            guard let value = example.parameters[key] else { return nil }
            let label: String
            if let text = example.list.filters?[key], !text.isEmpty {
                label = text
            } else {
                // Previously saved URLs can supply readable literals but never
                // guess a display name for a database ID or UUID.
                guard value.range(of: #"^[\p{L}][\p{L} _-]{0,39}$"#, options: .regularExpression) != nil else { return nil }
                label = value
            }
            if let known = labels[value], words(known) != words(label) { return nil }
            labels[value] = label
        }
        guard Set(labels.values.map { words($0) }).count == labels.count else { return nil }
        return labels.map { Option(value: $0.key, label: $0.value) }.sorted { $0.value < $1.value }
    }

    /// Only suggest a phrase that actually resolves to a new, unambiguous view.
    static func prompt(for recipe: LearnedList, lists: [LearnedList]) -> String? {
        guard let current = example(recipe), let labels = recipe.filters,
              labels.count == current.parameters.count else { return nil }
        let path = words(recipe.page.lastPathComponent)
        let subject = path == ["pull", "requests"] ? "PRs" : path.joined(separator: " ")
        guard !subject.isEmpty else { return nil }
        for other in lists where other.id != recipe.id && example(other)?.family == current.family {
            for key in labels.keys.sorted() where !people.contains(key) {
                guard let value = other.filters?[key], value != labels[key] else { continue }
                var filters = labels
                filters[key] = value
                let parts = filters.keys.sorted().filter { !people.contains($0) }.compactMap { filters[$0]?.lowercased() }
                let names = filters.keys.sorted().filter { people.contains($0) }.compactMap { filters[$0] }
                let query = (["Show"] + parts + [subject] + (names.isEmpty ? [] : ["by"] + names)).joined(separator: " ")
                guard !lists.contains(where: { $0.matches(query) }), !BitbucketReads.matches(query) else { continue }
                let matches = resolve(query, lists: lists)
                if matches.count == 1, !lists.contains(where: { $0.page == matches[0].recipe.page }) { return query }
            }
        }
        return nil
    }

    static func resolve(_ query: String, lists: [LearnedList]) -> [Self] {
        guard lists.count >= 2, (4...160).contains(query.count) else { return [] }
        var tokens = words(query)
        if let first = tokens.first, ["show","list","find","get"].contains(first) {
            tokens.removeFirst()
            if tokens.first == "me" { tokens.removeFirst() }
        }
        guard tokens.count >= 2 else { return [] }
        let families = Dictionary(grouping: lists.compactMap { example($0) }, by: \.family)
        var matches = [Self]()
        for group in families.values where group.count > 1 {
            matches += resolve(tokens, group: group)
        }
        var seen = Set<[String]>()
        return matches.sorted { $0.scope + $0.summary < $1.scope + $1.summary }
            .filter { seen.insert([$0.recipe.page.absoluteString, $0.recipe.kind, $0.recipe.heading, $0.recipe.route]).inserted }
    }

    private static func resolve(_ tokens: [String], group: [Example]) -> [Self] {
        let base = group[0].list
        let path = words(base.page.lastPathComponent)
        var subjects = [path, words(base.heading)]
        if subjects.contains(["pull","requests"]) { subjects.append(["prs"]) }
        var remaining = tokens
        guard let subject = subjects.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count })
            .first(where: { tokens.firstRange(of: $0) != nil }),
              let range = tokens.firstRange(of: subject) else { return [] }
        remaining.removeSubrange(range)
        if let marker = remaining.lastIndex(of: "in") {
            let repo = words(base.page.deletingLastPathComponent().lastPathComponent)
            guard !repo.isEmpty, Array(remaining.dropFirst(marker + 1)) == repo else { return [] }
            remaining.removeSubrange(marker...)
        }
        let parameters = group[0].parameters
        if remaining.contains("by") && people.isDisjoint(with: parameters.keys) { return [] }
        remaining.removeAll { ["by","with","the"].contains($0) }
        let varying = parameters.keys.filter { key in Set(group.compactMap { $0.parameters[key] }).count > 1 }
        guard !varying.isEmpty else { return [] }
        var combinations: [([String], [String:Option])] = [(remaining, [:])]
        for key in parameters.keys.sorted() {
            guard let choices = options(group, key: key) else { return [] }
            var next = [([String],[String:Option])]()
            for (rest, selection) in combinations {
                for option in choices {
                    let label = words(option.label)
                    guard !label.isEmpty else { return [] }
                    var leftover = rest
                    if let match = rest.firstRange(of: label) {
                        leftover.removeSubrange(match)
                    } else if people.contains(key), label.count > 1, let index = rest.firstIndex(of: label[0]) {
                        leftover.remove(at: index)
                    } else if varying.contains(key) { continue }
                    var picked = selection
                    picked[key] = option
                    next.append((leftover,picked))
                    if next.count > 24 { return [] }
                }
            }
            combinations = next
        }
        return combinations.compactMap { rest, selected in
            guard rest.isEmpty, var parts = URLComponents(url: base.page, resolvingAgainstBaseURL: false),
                  let items = parts.queryItems else { return nil }
            parts.queryItems = items.map { item in
                URLQueryItem(name: item.name, value: selected[item.name]?.value ?? item.value)
            }
            guard let page = parts.url, LearnedList.permitted(page, from: base.page) else { return nil }
            let recipe = LearnedList(id: UUID(), name: subject.joined(separator: " "), page: page,
                                     kind: base.kind, heading: base.heading, route: base.route, verified: base.verified)
            return Self(recipe: recipe, expected: selected.mapValues(\.label), examples: Set(group.map { $0.list.id }))
        }
    }

    func checkedRows(_ region: LearnedList.Candidate) throws -> [LearnedList.Row] {
        guard region.kind == recipe.kind, region.heading == recipe.heading, !region.rows.isEmpty,
              expected.allSatisfy({ key, label in
                  guard let observed = region.filters?[key] else { return false }
                  return Self.words(observed) == Self.words(label)
              }) else { throw ListLibrary.Failure.mismatch }
        return region.rows
    }

    func items(_ region: LearnedList.Candidate, profile: Profile) throws -> [Live] {
        try checkedRows(region).map {
            Live($0.title, summary + "  ·  " + profile.name, "Live", .item($0.url.absoluteString))
        }
    }

    func results(profile: Profile, store: WKWebsiteDataStore) async -> [Live] {
        let source = Live("Open filtered page", scope, "Source", .source(recipe.page.absoluteString))
        do {
            try Task.checkCancellation()
            let region = try await recipe.renderedRegion(store)
            return try items(region, profile: profile) + [source]
        } catch {
            return [Live("Couldn’t verify these filters", summary + " · Check the source", "Source", source.action)]
        }
    }
}
