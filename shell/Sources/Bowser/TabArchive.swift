import Foundation

struct ArchivedTab: Codable, Identifiable, Sendable {
    let id: UUID
    let url: URL
    let title: String
    let archivedAt: Date
}

struct TabArchiveListing: Sendable {
    var tabs: [ArchivedTab] = []
    var unreadable = 0
}

/// One atomic record per closed tab. Archiving a tab never rewrites older entries.
struct TabArchiveStore: Sendable {
    static let shared = TabArchiveStore(directory: BowserPaths.home.appendingPathComponent("archived-tabs", isDirectory: true))
    static let didChange = Notification.Name("BowserTabArchiveDidChange")
    let directory: URL

    static func profileKey(_ profile: Profile) -> String {
        profile.id == "default" ? "default" : Profile.storeUUID(id: profile.id, uuid: profile.uuid).uuidString
    }

    private func folder(for profile: Profile) -> URL {
        directory.appendingPathComponent(Self.profileKey(profile), isDirectory: true)
    }

    static func canReopen(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }

    @MainActor func archive(url: URL, title: String, profile: Profile) throws {
        guard Self.canReopen(url) else { throw URLError(.unsupportedURL) }
        let folder = folder(for: profile)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tab = ArchivedTab(id: UUID(), url: url, title: title, archivedAt: Date())
        let file = folder.appendingPathComponent(tab.id.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(tab).write(to: file, options: .atomic)
        NotificationCenter.default.post(name: Self.didChange, object: Self.profileKey(profile))
    }

    func contents(for profile: Profile) throws -> TabArchiveListing {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder(for: profile),
                includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        } catch CocoaError.fileReadNoSuchFile { return TabArchiveListing() }
        let decoder = JSONDecoder()
        var listing = TabArchiveListing()
        for file in files where file.pathExtension == "json" {
            try Task.checkCancellation()
            do { listing.tabs.append(try read(file, using: decoder)) }
            catch CocoaError.fileReadNoSuchFile { continue }
            catch { listing.unreadable += 1 }
        }
        listing.tabs.sort { $0.archivedAt > $1.archivedAt }
        return listing
    }

    private func read(_ file: URL, using decoder: JSONDecoder) throws -> ArchivedTab {
        let entry = try decoder.decode(ArchivedTab.self, from: Data(contentsOf: file))
        guard entry.id.uuidString == file.deletingPathExtension().lastPathComponent,
              Self.canReopen(entry.url) else { throw CocoaError(.fileReadCorruptFile) }
        return entry
    }

    func archivedURL(_ id: UUID, profile: Profile) throws -> URL {
        let file = folder(for: profile).appendingPathComponent(id.uuidString).appendingPathExtension("json")
        return try read(file, using: JSONDecoder()).url
    }

    @MainActor func remove(_ id: UUID, profile: Profile) throws {
        let file = folder(for: profile).appendingPathComponent(id.uuidString).appendingPathExtension("json")
        try FileManager.default.removeItem(at: file)
        NotificationCenter.default.post(name: Self.didChange, object: Self.profileKey(profile))
    }
}
