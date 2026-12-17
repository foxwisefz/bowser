import Foundation
import Security
import WebKit

/// Only browser-owned operations can construct requests. Network observations
/// select a registered operation, never supply its headers, query, or method.
struct SiteService: Hashable, Codable, Sendable {
    let website: String
    let api: String

    func accepts(_ url: URL?, host: String) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == host && url.port == nil && url.user == nil && url.password == nil
    }
}

struct SiteRead<Value: Decodable & Sendable>: Sendable {
    let service: SiteService
    let path: String
    var query = [URLQueryItem]()
}

enum SiteActionError: Error, LocalizedError {
    case permission, keychain, credentials, limited, unavailable, incomplete
    var errorDescription: String? {
        switch self {
        case .permission: "This read isn’t approved for this profile."
        case .keychain: "Couldn’t access the login Keychain."
        case .credentials: "Check the account, token and read permissions."
        case .limited: "Rate limit reached. Try again later."
        case .unavailable: "Check the repository and your connection."
        case .incomplete: "Couldn’t verify the complete result."
        }
    }
}

struct SiteGrant: Codable, Sendable, Equatable {
    let service: SiteService
    let paths: Set<String>
    let observe: Bool

    func allows(_ path: String) -> Bool {
        paths.contains(path) && path.hasPrefix("/") && !path.contains("//") &&
            path.range(of: #"^/[A-Za-z0-9_./-]+$"#, options: .regularExpression) != nil &&
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    /// Sample recent Resource Timing entries only on demand. Only matching
    /// registered path IDs cross the isolated WebKit world boundary.
    @MainActor func observed(in page: WKWebView) async -> Set<String> {
        guard observe, page.configuration.websiteDataStore.isPersistent,
              service.accepts(page.url, host: service.website), let original = page.url else { return [] }
        let script = """
        if (location.origin !== origin) return []
        const hits = new Set()
        for (const entry of performance.getEntriesByType('resource').slice(-256)) {
          if (!['fetch','xmlhttprequest'].includes(entry.initiatorType)) continue
          try {
            const url = new URL(entry.name)
            if (url.origin === api && !url.username && !url.password && paths.includes(url.pathname))
              hits.add(url.pathname)
          } catch {}
        }
        return [...hits]
        """
        let matches: [String] = await withCheckedContinuation { continuation in
            page.callAsyncJavaScript(script, arguments: ["origin":"https://" + service.website,
                "api":"https://" + service.api, "paths":Array(paths)], in: nil, in: .defaultClient) { result in
                continuation.resume(returning: (try? result.get() as? [String]) ?? [])
            }
        }
        return original == page.url ? Set(matches.filter(allows)) : []
    }
}

struct SiteConnection: Sendable {
    private(set) var grant: SiteGrant

    mutating func observe(_ enabled: Bool) {
        grant = SiteGrant(service: grant.service, paths: grant.paths, observe: enabled)
    }

    private let authorization: String
    init(grant: SiteGrant, email: String, token: String) throws {
        guard !email.isEmpty, !email.contains(":"), !token.isEmpty else { throw SiteActionError.credentials }
        self.grant = grant
        authorization = "Basic " + Data((email + ":" + token).utf8).base64EncodedString()
    }
}

extension SiteConnection: Codable {
    func read<T>(_ operation: SiteRead<T>, transport: @Sendable (URLRequest) async throws -> (Data, Int) = Self.fetch) async throws -> T {
        try Task.checkCancellation()
        guard grant.service == operation.service, grant.allows(operation.path) else { throw SiteActionError.permission }
        var url = URLComponents()
        url.scheme = "https"
        url.host = operation.service.api
        url.path = operation.path
        if !operation.query.isEmpty { url.queryItems = operation.query }
        guard let target = url.url, grant.service.accepts(target, host: operation.service.api) else { throw SiteActionError.permission }
        var request = URLRequest(url: target, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, status) = try await transport(request)
        try Task.checkCancellation()
        switch status {
        case 200:
            guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw SiteActionError.incomplete }
            return result
        case 401, 403: throw SiteActionError.credentials
        case 429: throw SiteActionError.limited
        default: throw SiteActionError.unavailable
        }
    }

    static func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 18
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw SiteActionError.unavailable }
        guard http.statusCode == 200 else { return (Data(), http.statusCode) }
        var data = Data()
        for try await byte in stream {
            guard data.count < 2_000_000 else { throw SiteActionError.incomplete }
            data.append(byte)
        }
        return (data, http.statusCode)
    }
}

/// The grant and credential are stored together, never in history or preferences.
actor SiteVault {
    static let shared = SiteVault()

    private func query(_ profile: String, _ service: SiteService) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Bowser") + ".site." + service.api,
         kSecAttrAccount as String: profile]
    }

    func connection(_ profile: String, _ service: SiteService) throws -> SiteConnection? {
        var request = query(profile, service)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(SiteConnection.self, from: data),
              value.grant.service == service else { throw SiteActionError.keychain }
        return value
    }

    func save(_ connection: SiteConnection, profile: String) throws {
        let key = query(profile, connection.grant.service)
        let value = [kSecValueData as String: try JSONEncoder().encode(connection)]
        var status = SecItemUpdate(key as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SiteActionError.keychain }
    }

    func revoke(_ profile: String, _ service: SiteService) throws {
        let status = SecItemDelete(query(profile, service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SiteActionError.keychain }
    }
}

extension Profile {
    var siteAccount: String { id + "." + Self.storeUUID(id: id, uuid: uuid).uuidString }
}
