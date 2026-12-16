import Foundation

/// Infer field names by comparing published JSON records with visible titles
/// and destinations. Only fetch an advertised alternate without authentication.
struct LearnedFeed: Codable, Equatable, Sendable {
    let url: URL
    let collection: String?
    let titleField: String
    let linkField: String

    private static func records(_ data: Data) throws -> [(String?, [[String: Any]])] {
        let root = try JSONSerialization.jsonObject(with: data)
        if let rows = root as? [[String: Any]] { return [(nil, rows)] }
        return (root as? [String: Any] ?? [:]).sorted { $0.key < $1.key }.prefix(32).compactMap { name, value in
            guard validKey(name), let rows = value as? [[String: Any]] else { return nil }
            return (name, rows)
        }
    }

    private static func validKey(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z_0-9-]{0,48}$"#, options: .regularExpression) != nil
    }

    @MainActor private func extract(_ records: [[String: Any]], page: URL, route: String) -> [LearnedList.Row] {
        let rows = records.prefix(80).compactMap { item -> LearnedList.Row? in
            guard let raw = item[linkField] as? String, let title = item[titleField] as? String,
                  let destination = URL(string: raw, relativeTo: url)?.absoluteURL else { return nil }
            return .init(title: title.split(whereSeparator: \.isWhitespace).joined(separator: " "), url: destination)
        }
        return LearnedList.clean(rows, page: page, route: route)
    }

    @MainActor static func infer(data: Data, url: URL, page: URL, sample: [LearnedList.Row]) throws -> Self? {
        guard sample.count >= 2, LearnedList.permitted(url, from: page) else { return nil }
        for (key, rows) in try records(data) {
            for item in rows.prefix(12) {
                let fields = item.keys.sorted().filter(validKey).prefix(40)
                guard let link = fields.first(where: { key in
                    guard let raw = item[key] as? String else { return false }
                    return sample.contains { $0.url == URL(string: raw, relativeTo: url)?.absoluteURL }
                }), let title = fields.first(where: { key in
                    guard let raw = item[key] as? String else { return false }
                    return sample.contains { LearnedList.normalize($0.title) == LearnedList.normalize(raw) }
                }), link != title else { continue }
                let recipe = Self(url: url, collection: key, titleField: title, linkField: link)
                let result = recipe.extract(rows, page: page, route: LearnedList.route(sample))
                let paired = result.filter { row in sample.contains {
                    $0.url == row.url && LearnedList.normalize($0.title) == LearnedList.normalize(row.title)
                }}
                if paired.count >= 2 && LearnedList.agrees(sample, result) { return recipe }
            }
        }
        return nil
    }

    @MainActor static func fetch(_ url: URL, page: URL) async throws -> Data {
        guard LearnedList.permitted(url, from: page) else { throw SiteActionError.permission }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpShouldHandleCookies = false
        request.setValue("application/json, application/feed+json", forHTTPHeaderField: "Accept")
        let (data, status) = try await SiteConnection.fetch(request)
        guard status == 200 else { throw SiteActionError.unavailable }
        return data
    }

    @MainActor func read(page: URL, route: String) async throws -> [LearnedList.Row] {
        let data = try await Self.fetch(url, page: page)
        return try decode(data, page: page, route: route)
    }

    @MainActor func decode(_ data: Data, page: URL, route: String) throws -> [LearnedList.Row] {
        guard let rows = try Self.records(data).first(where: { $0.0 == collection }) else { throw SiteActionError.incomplete }
        return extract(rows.1, page: page, route: route)
    }
}
