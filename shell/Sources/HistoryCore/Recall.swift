import Foundation

/// Shared by the command bar, History and the disposable embedding worker.
public struct RecallQuery: Sendable {
    public let text: String
    public let visual: String
    public var isEmpty: Bool { text.isEmpty && visual.isEmpty }
    public init?(_ raw: String) {
        let raw = String(raw.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("recall:") else { return nil }
        let value = String(raw.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        let split = value.range(of: "avatar:", options: .caseInsensitive)
        let phrase = split.map { String(value[..<$0.lowerBound]) } ?? value
        let image = split.map { String(value[$0.upperBound...]) } ?? ""
        // Also accept “physical devices from someone with a Shakespeare profile pic”.
        if split == nil, let range = phrase.range(of: #"(?i)\s+(?:from\s+(?:that\s+)?(?:guy|someone|the author)\s+)?with\s+(?:a |the )?(.+?)\s+(?:avatar|profile (?:pic|picture|photo))\b"#, options: .regularExpression) {
            text = String(phrase[..<range.lowerBound])
            visual = String(phrase[range]).replacingOccurrences(of: #"(?i)^.*?with\s+(?:a |the )?|\s+(?:avatar|profile (?:pic|picture|photo))$"#, with: "", options: .regularExpression)
        } else {
            text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            visual = image.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var terms: [String] {
        let ignore = Set("i the that this what when where did was saw see tweet tweets post about from on twitter with of and".split(separator: " ").map(String.init))
        let all = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let useful = all.filter { !ignore.contains($0) }
        return Array((useful.isEmpty ? all : useful).prefix(16))
    }
}

extension HistoryRecord {
    public var isPost: Bool { appearance == "X post" || appearance == "Feed post" || appearance == "Gmail thread" }
}

extension HistoryPolicy {
    public static func allowsFeed(_ url: URL, gmail: Bool = false) -> Bool {
        guard let host = url.host?.lowercased(), url.scheme == "https" else { return false }
        if host == "mail.google.com" { return gmail && url.port == nil && url.path.hasPrefix("/mail/u/") }
        if ["mail.proton.me", "outlook.live.com", "outlook.office.com"].contains(host) { return false }
        if host == "x.com" || host == "www.x.com" {
            let first = url.pathComponents.dropFirst().first?.lowercased() ?? ""
            return !["messages", "settings", "account", "chat", "login", "i", "compose"].contains(first)
        }
        return true
    }
}
