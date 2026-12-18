import AppKit
import SwiftUI
import HistoryCore

@MainActor final class SavedLibrary: ObservableObject {
    static let command = "Saved — Search likes and bookmarks"
    private static var libraries = [String: SavedLibrary]()
    private static var checking = false
    private static func key(_ profile: Profile) -> String {
        HistoryRecord.digest(BowserPaths.home.path + "/" + profile.id + "/" + (profile.uuid ?? ""))
    }
    private static func library(_ profile: Profile) -> SavedLibrary {
        let id = key(profile)
        if let library = libraries[id] { return library }
        let library = SavedLibrary(profile)
        libraries[id] = library
        return library
    }

    // Reuse periodic browser maintenance. No extra task or timer at launch,
    // and never start a WebKit session in response to memory pressure.
    static func checkDueProfiles() async {
        guard !checking, NSApp.isActive, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        checking = true
        defer { checking = false }
        for profile in Profile.all {
            let preference = "saved.x." + key(profile)
            guard UserDefaults.standard.string(forKey: preference) != nil,
                  !UserDefaults.standard.bool(forKey: preference + ".paused") else { continue }
            let source = library(profile)
            if NSApp.isActive && Date().timeIntervalSince(source.lastAttempt) >= 900 {
                await source.refresh()
            }
        }
    }

    static func show(_ profile: Profile) {
        let library = library(profile)
        if library.window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 710, height: 590),
                                  styleMask: [.titled,.closable,.resizable,.miniaturizable], backing: .buffered, defer: false)
            window.title = "Saved — " + profile.name
            window.contentView = NSHostingView(rootView: SavedView(source: library))
            window.isReleasedWhenClosed = false
            window.center()
            library.window = window
        }
        library.window?.makeKeyAndOrderFront(nil)
        library.search()
    }

    let profile: Profile
    private var window: NSWindow?
    private let worker = HistoryWorkerClient(directory: BowserPaths.home.appendingPathComponent("saved"),
                                             model: HistoryModelDownload.file, saved: true)
    private var lastAttempt = Date.distantPast
    private var lookup: Task<Void, Never>?
    private var indexing: Task<Void, Never>?
    private var accountKey: String { "saved.x." + Self.key(profile) }
    private var partition: String { Self.key(profile) + "/x/" + account }
    @Published private(set) var account: String
    @Published var paused: Bool {
        didSet { UserDefaults.standard.set(paused, forKey: accountKey + ".paused") }
    }
    @Published var query = "" { didSet { search() } }
    @Published private(set) var items = [HistoryHit]()
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var count = 0
    @Published private(set) var pending = 0
    @Published private(set) var searchError = false

    init(_ profile: Profile) {
        self.profile = profile
        let key = "saved.x." + Self.key(profile)
        account = UserDefaults.standard.string(forKey: key) ?? ""
        paused = UserDefaults.standard.bool(forKey: key + ".paused")
    }

    func connect(_ name: String) async {
        guard account.isEmpty, let handle = SavedX.handle(name) else { return }
        account = handle
        UserDefaults.standard.set(handle, forKey: accountKey)
        paused = false
        await refresh()
    }

    private func send(_ op: String, item: HistoryRecord? = nil, text: String? = nil) async throws -> HistoryResponse {
        let response = try await worker.send(HistoryRequest(op, profile: partition, record: item, query: text))
        guard response.error == nil else { throw HistoryStore.Failure.database }
        return response
    }

    func refresh() async {
        guard !busy, !account.isEmpty, Profile.all.contains(where: { Self.key($0) == Self.key(profile) }) else { return }
        busy = true
        defer { busy = false }
        lastAttempt = Date()
        var failed = [String]()
        var imported = Set<String>()
        for collection in SavedX.Collection.allCases {
            status = collection == .likes ? "Checking likes…" : "Checking bookmarks…"
            do {
                let records = try await SavedX.read(collection, owner: account, profile: profile)
                for record in records.reversed() {
                    _ = try await send("archive", item: record)
                    imported.insert(record.url)
                }
            } catch SiteSessionReader.Failure.signedOut {
                paused = true
                status = "Sign in to X as @\(account), then sync again."
                search()
                return
            } catch { failed.append(collection == .likes ? "likes" : "bookmarks") }
        }
        status = failed.isEmpty ? "Checked \(imported.count) recent posts at \(Date().formatted(date: .omitted, time: .shortened))"
            : "Couldn’t refresh " + failed.joined(separator: " or ") + ". Check your X session."
        search()
        index()
    }

    func index() {
        guard indexing == nil, HistoryModelDownload.shared.ready, !account.isEmpty else { return }
        indexing = Task {
            defer { indexing = nil }
            do {
                while !Task.isCancelled {
                    let response = try await send("index")
                    try Task.checkCancellation()
                    pending = response.stats?.pending ?? 0
                    if !response.indexed { break }
                    try await Task.sleep(for: .milliseconds(150))
                }
                if !Task.isCancelled { search() }
            } catch {
                if !Task.isCancelled { status = "Indexing paused. Sync to retry." }
            }
        }
    }

    func search() {
        lookup?.cancel()
        guard !account.isEmpty else { return }
        lookup = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
                let result = try await send("search", text: query)
                try Task.checkCancellation()
                items = result.hits
                count = result.stats?.records ?? 0
                pending = result.stats?.pending ?? 0
                searchError = false
                if pending > 0, !busy { index() }
            } catch { if !Task.isCancelled { searchError = true } }
        }
    }

    func disconnect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        lookup?.cancel()
        indexing?.cancel()
        paused = true
        do {
            _ = try await send("delete")
            UserDefaults.standard.removeObject(forKey: accountKey)
            account = ""
            items = []
            query = ""
            count = 0
            pending = 0
            status = ""
        } catch { status = "Couldn’t erase Saved. Please retry." }
    }
}

private struct SavedView: View {
    @ObservedObject var source: SavedLibrary
    @ObservedObject private var model = HistoryModelDownload.shared
    @State private var handle = ""
    @State private var confirming = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if source.account.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "bookmark.square.fill").font(.system(size: 48)).foregroundStyle(.tint)
                    Text("Find the posts you saved").font(.title.bold())
                    Text("Import recent likes and bookmarks from X, including posts saved on your phone. Sign in to X in \(source.profile.name) first.")
                    TextField("@handle", text: $handle).textFieldStyle(.roundedBorder).focused($focused)
                    Button("Import from X") {
                        let name = handle
                        handle = ""
                        Task { await source.connect(name) }
                    }.buttonStyle(.borderedProminent).disabled(SavedX.handle(handle) == nil).keyboardShortcut(.defaultAction)
                    Text("Bowser checks every 15 minutes while active. Copies stay on this Mac after you unlike or unsave a post, until you erase this library.")
                        .foregroundStyle(.secondary).font(.callout)
                }.multilineTextAlignment(.center).frame(maxWidth: 370).padding(28)
            } else {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search saved posts or authors", text: $source.query)
                        .textFieldStyle(.plain).font(.title3).focused($focused)
                    if !source.query.isEmpty {
                        Button { source.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                    if source.busy { ProgressView().controlSize(.small) }
                    Button("Sync now") { Task { await source.refresh() } }.disabled(source.busy)
                    Menu {
                        Toggle("Check every 15 minutes while active", isOn: Binding(get: { !source.paused }, set: { source.paused = !$0 }))
                        Divider()
                        Button("Disconnect and erase…", role: .destructive) { confirming = true }.disabled(source.busy)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Manage Saved")
                }.padding(18)
                Divider()
                HStack {
                    Text("X · @\(source.account)").fontWeight(.semibold)
                    Text("\(source.count) saved").foregroundStyle(.secondary)
                    Spacer()
                    Text(source.status).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }.font(.callout).padding(14)
                Divider()
                if source.searchError {
                    ContentUnavailableView("Search unavailable", systemImage: "exclamationmark.circle", description: Text("Sync again to retry."))
                } else if source.items.isEmpty {
                    ContentUnavailableView(source.busy ? "Checking X…" : source.query.isEmpty ? "No posts yet" : "No matches",
                                           systemImage: "bookmark")
                } else {
                    List(source.items) { hit in
                        Button {
                            (NSApp.delegate as? AppDelegate)?.reopenHistoryPage(hit.record.url, profile: source.profile.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Text(verbatim: hit.record.title).fontWeight(.semibold).lineLimit(1)
                                    Spacer()
                                    Text(hit.record.appearance).font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: "arrow.up.right").foregroundStyle(.tertiary)
                                }
                                if !hit.record.text.isEmpty {
                                    Text(verbatim: hit.record.text).lineLimit(4).multilineTextAlignment(.leading)
                                }
                            }.padding(.vertical, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.listStyle(.inset)
                }
                Divider()
                HStack {
                    if model.ready {
                        Label(source.pending > 0 ? "\(source.pending) waiting to index" : "On-device semantic search", systemImage: "sparkles")
                    } else {
                        Button(model.downloading ? "Downloading…" : "Enable semantic search · 388 MB") { model.download() }
                            .disabled(model.downloading)
                        Text(model.error ?? "Keyword search is available now.")
                    }
                    Spacer()
                    if source.paused { Text("Auto-sync paused") }
                }.font(.caption).foregroundStyle(.secondary).padding(12)
            }
        }
        .frame(minWidth: 540, maxWidth: .infinity, minHeight: 430, maxHeight: .infinity)
        .onAppear { focused = true }
        .onChange(of: model.ready) { _, ready in if ready { source.index() } }
        .alert("Erase saved posts from this Mac?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect and erase", role: .destructive) { Task { await source.disconnect() } }
        } message: { Text("This removes the local archive for @\(source.account). Your likes and bookmarks on X will stay unchanged.") }
    }
}
