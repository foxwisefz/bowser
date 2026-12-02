import AppKit
import SwiftUI

@MainActor final class ArchivedTabsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private(set) var profile: Profile?

    func show(profile: Profile, reopen: @escaping (URL, Profile) throws -> Void) {
        self.profile = profile
        let window = self.window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        if self.window == nil {
            window.title = "Archived Tabs"
            window.minSize = NSSize(width: 400, height: 280)
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.delegate = self
            window.setFrameAutosaveName("BowserArchivedTabs")
            window.center()
            self.window = window
        }
        window.subtitle = profile.name
        window.contentView = NSHostingView(rootView: ArchivedTabsView(profile: profile, reopen: reopen))
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func profilesDidChange() {
        guard let profile else { return }
        guard let updated = Profile.all.first(where: { TabArchiveStore.profileKey($0) == TabArchiveStore.profileKey(profile) })
        else { window?.close(); return }
        self.profile = updated
        window?.subtitle = updated.name
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        profile = nil
    }
}

private struct ArchivedTabsView: View {
    let profile: Profile
    let reopen: (URL, Profile) throws -> Void
    @State private var listing: TabArchiveListing?
    @State private var loadFailed = false
    @State private var actionError: String?
    @State private var query = ""
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t load archived tabs", systemImage: "archivebox")
                } actions: { Button("Try Again") { revision += 1 } }
            } else if let listing {
                if listing.unreadable > 0 {
                    Text("Some archived tabs couldn’t be read.").foregroundStyle(.secondary).padding(8)
                }
                if listing.tabs.isEmpty {
                    ContentUnavailableView("No archived tabs", systemImage: "archivebox",
                        description: Text("Tabs archived from this profile appear here."))
                } else {
                    TextField("Search archived tabs", text: $query).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search archived tabs").padding(12)
                    Divider()
                    let matches = listing.tabs.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                        || $0.url.absoluteString.localizedCaseInsensitiveContains(query) }
                    if matches.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        List(matches) { tab in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(tab.title.isEmpty ? tab.url.host ?? tab.url.absoluteString : tab.title)
                                        .fontWeight(.medium).lineLimit(1)
                                    Text(tab.url.absoluteString).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }.help(tab.url.absoluteString)
                                Spacer()
                                Text(tab.archivedAt, format: .dateTime.month(.abbreviated).day())
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("Reopen") { restore(tab) }
                                    .accessibilityLabel("Reopen " + (tab.title.isEmpty ? tab.url.absoluteString : tab.title))
                                Button { remove(tab) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Remove from archive")
                                    .help("Remove from archive")
                            }.padding(.vertical, 4)
                        }.listStyle(.inset)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: revision) {
            let read = Task.detached(priority: .userInitiated) { [profile] in try TabArchiveStore.shared.contents(for: profile) }
            do {
                let result = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
                try Task.checkCancellation()
                listing = result
                loadFailed = false
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TabArchiveStore.didChange)) { note in
            if note.object as? String == TabArchiveStore.profileKey(profile) { revision += 1 }
        }
        .alert("Archived Tabs", isPresented: Binding(get: { actionError != nil },
            set: { if !$0 { actionError = nil } })) { Button("OK") {} } message: { Text(actionError ?? "") }
    }

    private func restore(_ tab: ArchivedTab) {
        do { try reopen(TabArchiveStore.shared.archivedURL(tab.id, profile: profile), profile) }
        catch { actionError = error.localizedDescription; revision += 1 }
    }

    private func remove(_ tab: ArchivedTab) {
        do { try TabArchiveStore.shared.remove(tab.id, profile: profile) }
        catch { actionError = error.localizedDescription; revision += 1 }
    }
}
