import Foundation

extension WatchSource {
    static func newsURL(_ query: String) -> URL? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        var parts = URLComponents(string: "https://news.google.com/rss/search")!
        parts.queryItems = [URLQueryItem(name: "q", value: term),
                            URLQueryItem(name: "hl", value: "en-US"),
                            URLQueryItem(name: "gl", value: "US"),
                            URLQueryItem(name: "ceid", value: "US:en")]
        return parts.url
    }

    var label: String {
        guard let address = URL(string: url) else { return url }
        if address.host == "news.google.com" || social && address.path == "/search" {
            let term = URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
            return (social ? "X · " : "News · ") + (term ?? "Search")
        }
        if social, let author = address.pathComponents.dropFirst().first {
            if address.path.contains("/status/") { return "@\(author) · …" + address.lastPathComponent.suffix(4) }
            return "@" + author + (address.path.hasSuffix("/with_replies") ? " · replies" : "")
        }
        return url.replacingOccurrences(of: "https://", with: "")
    }
}

/// Public headline metadata. Publication dates are supplied by the feed.
final class WatchNews: NSObject, XMLParserDelegate {
    private var events = [WatchEvent]()
    private var fields = [String: String]()
    private var field = ""
    private let source: String
    private let formatter = DateFormatter()

    init(source: String) {
        self.source = source
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
    }

    static func fetch(_ url: URL) async throws -> [WatchEvent] {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 25))
        guard response.url?.host == "news.google.com", (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try WatchNews(source: url.absoluteString).parse(data)
    }

    func parse(_ data: Data) throws -> [WatchEvent] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse(), !events.isEmpty else { throw URLError(.cannotParseResponse) }
        return events
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "item" { fields = [:] }
        field = elementName
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if ["title", "link", "pubDate", "source"].contains(field) { fields[field, default: ""] += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        field = ""
        guard elementName == "item", let link = fields["link"], let url = URL(string: link),
              url.scheme == "https", url.host == "news.google.com", let title = fields["title"] else { return }
        events.append(WatchEvent(url: link, title: fields["source"] ?? "Google News",
            body: title, kind: "Headline", published: fields["pubDate"].flatMap(formatter.date),
            captured: Date(), source: source))
    }
}
