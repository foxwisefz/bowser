import Foundation

public struct HistorySearchItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let url: String
    public let title: String
    public let snippet: String
    public let seen: Date
    public let image: Data?
    public let profile: String
    public let key: String
    public let isVisit: Bool
    public let encounters: [Date]
    public var localFileLabel: String? {
        guard let file = URL(string: url), file.isFileURL else { return nil }
        return file.lastPathComponent + (file.fragment.map { "#" + $0 } ?? "")
    }
    public init(id: String, url: String, title: String, snippet: String, seen: Date, image: Data?, profile: String = "", key: String? = nil, isVisit: Bool = false, encounters: [Date] = []) {
        self.id = id; self.url = url; self.title = title; self.snippet = snippet; self.seen = seen; self.image = image
        self.profile = profile; self.key = key ?? id; self.isVisit = isVisit; self.encounters = encounters
    }
}
@MainActor public protocol HistoryDisplay: AnyObject {
    var profiles: [ProfileDisplay] { get }
    var selectedProfile: String { get set }
    var enabled: Bool { get }
    var searchError: String? { get }
    var recordingIssue: String? { get }
    var status: String { get }
    var storageText: String { get }
    var storageWarning: String? { get }
    func search()
}

public protocol HistorySettingsPresentation: HistoryDisplay {
    var enabled: Bool { get set }
    var gmailEnabled: Bool { get set }
    var recallEnabled: Bool { get set }
    var includeImages: Bool { get set }
    var retentionDays: Int { get set }
    var excludedSites: String { get set }
    var isDownloading: Bool { get }
    var modelReady: Bool { get }
    func downloadModel()
    func showBrowser()
    func clear()
    func saveExclusions()
}

public protocol HistoryPresentation: HistoryDisplay {
    var query: String { get set }
    var nearby: Date? { get set }
    var recalling: Bool { get set }
    var allProfiles: Bool { get set }
    var dateFilter: String { get set }
    var siteFilter: String { get set }
    var hasMore: Bool { get }
    var lastSaved: Date? { get }
    var captureNotice: String? { get }
    var results: [HistorySearchItem] { get }
    var isSearching: Bool { get }
    func open(_ item: HistorySearchItem)
    func delete(_ items: [HistorySearchItem])
    func loadMore()
    func showSettings()
}

public struct HistorySession: Identifiable, Sendable {
    public let id: String
    public let items: [HistorySearchItem]
    public var latest: Date { items.map(\.seen).max()! }
    public var earliest: Date { items.map(\.seen).min()! }
    public var isVisit: Bool { items[0].isVisit }
    public var topic: String {
        var seen = Set<String>()
        return items.compactMap { item -> String? in
            guard let url = URL(string: item.url) else { return nil }
            return url.isFileURL ? "Local files" : url.host?.replacingOccurrences(of: "www.", with: "")
        }
            .filter { seen.insert($0).inserted }.prefix(3).joined(separator: " · ")
    }
    /// Keep time blocks intact while surfacing the best match in each.
    public static func ranked(_ items: [HistorySearchItem]) -> [Self] {
        let positions = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        func order(_ a: HistorySearchItem, _ b: HistorySearchItem) -> Bool {
            positions[a.id, default: .max] < positions[b.id, default: .max]
        }
        return group(items).map { Self(id: $0.id, items: $0.items.sorted(by: order)) }
            .sorted { order($0.items[0], $1.items[0]) }
    }

    /// Stable time blocks; domain labels never move visits into invented sessions.
    public static func group(_ items: [HistorySearchItem], calendar: Calendar = .current) -> [Self] {
        var groups: [[HistorySearchItem]] = []
        for (_, profileItems) in Dictionary(grouping: items, by: \.profile) {
        var profileGroups: [[HistorySearchItem]] = []
        for item in profileItems.sorted(by: { $0.seen > $1.seen }) {
            if let index = profileGroups.indices.last, let previous = profileGroups[index].last,
               previous.profile == item.profile, previous.isVisit == item.isVisit,
               calendar.isDate(previous.seen, inSameDayAs: item.seen), previous.seen.timeIntervalSince(item.seen) < 30 * 60 {
                profileGroups[index].append(item)
            } else { profileGroups.append([item]) }
        }
        groups += profileGroups
        }
        return groups.map { Self(id: $0[0].id, items: $0) }.sorted { $0.latest > $1.latest }
    }
}
