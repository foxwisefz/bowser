import Foundation

/// The API account, not the tab title or browser profile name, defines "my".
struct BitbucketReads: Sendable {
    static let service = SiteService(website: "bitbucket.org", api: "api.bitbucket.org")
    let repository: String
    var path: String { "/2.0/repositories/\(repository)/pullrequests" }
    var web: String { "https://bitbucket.org/\(repository)/pull-requests" }

    init?(_ repository: String) {
        let parts = repository.components(separatedBy: "/")
        guard parts.count == 2, parts.allSatisfy({
            $0.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
        }) else { return nil }
        self.repository = repository
    }

    init?(grant: SiteGrant) {
        guard grant.service == Self.service,
              let route = grant.paths.first(where: { $0.hasSuffix("/pullrequests") }) else { return nil }
        self.init(route.split(separator: "/").dropFirst(2).dropLast().joined(separator: "/"))
        guard grant.paths == [path, "/2.0/user"] else { return nil }
    }

    static func suggestion(_ address: String) -> String? {
        guard let url = URL(string: address), service.accepts(url, host: service.website) else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.first != "account", parts.first != "dashboard", parts.first != "workspace" else { return nil }
        return Self(parts.prefix(2).joined(separator: "/"))?.repository
    }

    static func matches(_ query: String) -> Bool {
        let text = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.range(of: #"^:?(?:(?:show|list|find)(?: me)? )?(?:my )?(?:open )?(?:prs|pull requests)$"#, options: .regularExpression) != nil
    }

    func grant(observe: Bool) -> SiteGrant {
        SiteGrant(service: Self.service, paths: ["/2.0/user", path], observe: observe)
    }

    struct User: Decodable, Sendable { let uuid: String }
    struct Pull: Decodable, Sendable {
        let id: Int
        let title: String
        let author: User?
        let state: String
        let draft: Bool?
    }
    struct Page: Decodable, Sendable { let values: [Pull]; let next: String? }

    func mine(_ connection: SiteConnection,
              transport: @Sendable (URLRequest) async throws -> (Data, Int) = SiteConnection.fetch) async throws -> [Pull] {
        let me = try await connection.read(SiteRead<User>(service: Self.service, path: "/2.0/user",
            query: [.init(name: "fields", value: "uuid")]), transport: transport)
        guard !me.uuid.isEmpty else { throw SiteActionError.credentials }
        var pulls = [Pull]()
        var seen = Set<Int>()
        for number in 1...10 {
            let operation = SiteRead<Page>(service: Self.service, path: path, query: [
                .init(name: "state", value: "OPEN"), .init(name: "pagelen", value: "50"),
                .init(name: "page", value: String(number)), .init(name: "sort", value: "-updated_on"),
                .init(name: "fields", value: "next,values.id,values.title,values.author.uuid,values.state,values.draft")
            ])
            let page = try await connection.read(operation, transport: transport)
            for pr in page.values where pr.id > 0 && pr.state == "OPEN" && pr.draft != true &&
                pr.author?.uuid == me.uuid && seen.insert(pr.id).inserted {
                pulls.append(pr)
            }
            guard let next = page.next else { return pulls }
            // Rebuild each request locally. Never send credentials to a response URL.
            guard let components = URLComponents(string: next), components.path == path,
                  Self.service.accepts(components.url, host: Self.service.api),
                  components.queryItems?.contains(URLQueryItem(name: "page", value: String(number + 1))) == true
            else { throw SiteActionError.incomplete }
        }
        throw SiteActionError.incomplete
    }
}
