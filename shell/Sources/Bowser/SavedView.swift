import AppKit
import SwiftUI
import HistoryCore

struct SavedView: View {
    @ObservedObject var source: SavedLibrary
    @ObservedObject private var model = HistoryModelDownload.shared
    @State private var collections = Set(SavedX.Collection.allCases)
    @State private var automatic = true
    @State private var confirming = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var removal: HistoryHit?
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if let connection = source.connection {
                VStack(spacing: 0) {
                    controls
                    Divider()
                    status(connection)
                    results
                    Divider()
                    footer
                }
            } else {
                setup
            }
        }
        .frame(minWidth: 570, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if let window = note.object as? NSWindow { source.windowClosing(window) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onChange(of: source.focusID) { focused = true }
        .onChange(of: model.ready) { _, ready in if ready { source.index() } }
        .alert("Erase Saved from this Mac?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect and erase", role: .destructive) { Task { await source.disconnect() } }
        } message: {
            Text("All local copies for @\(source.account) in \(source.profile.name) will be deleted. Your likes and bookmarks on X will stay unchanged.")
        }
        .alert("Forget this post?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { hit in
            Button("Cancel", role: .cancel) {}
            Button("Forget post", role: .destructive) { Task { await source.forget(hit) } }
        } message: { _ in
            Text("Bowser will remove the local copy and skip this post on future checks. Nothing changes on X.")
        }
    }

    private var setup: some View {
        VStack(spacing: 18) {
            ZStack {
                Image(systemName: "heart.fill").foregroundStyle(.pink.gradient)
                    .font(.system(size: 44)).rotationEffect(.degrees(-15)).offset(x: -18, y: -5)
                Image(systemName: "bookmark.fill").foregroundStyle(.blue.gradient)
                    .font(.system(size: 54)).rotationEffect(.degrees(12)).offset(x: 16, y: 3)
            }.frame(height: 66).accessibilityHidden(true)
            if let handle = source.detected {
                Text("Save from @\(handle)").font(.title.bold())
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(SavedX.Collection.allCases, id: \.self) { category in
                        Toggle(category.title, isOn: Binding(get: { collections.contains(category) }, set: { selected in
                            if selected { collections.insert(category) } else { collections.remove(category) }
                        }))
                    }
                    Divider()
                    Toggle("Check automatically while Bowser runs", isOn: $automatic)
                    Text("Every 15 minutes, or hourly in Low Power Mode.")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 18)
                }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 12))
                Text("Checks import up to 80 recent posts per collection. Scroll down in Saved to import older posts. Local copies stay here after History cleanup or if you unsave a post on X.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Import from X") { Task { await source.connect(collections, automatic: automatic) } }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    .disabled(collections.isEmpty || source.busy)
                HStack(spacing: 16) {
                    Button("Switch account on X") { source.open("https://x.com/home") }
                    Button("Check again") { Task { await source.identify() } }.disabled(source.busy)
                }.buttonStyle(.link)
            } else {
                Text("Find what you saved").font(.largeTitle.bold())
                Text("Like or bookmark a post on X from your phone. Find it here later, even if you only remember the idea.")
                    .font(.title3).foregroundStyle(.secondary).lineSpacing(3)
                if let progress = source.progress {
                    HStack { ProgressView().controlSize(.small); Text(progress) }
                } else {
                    Button(source.warning == nil ? "Find my X account" : "Try again") { Task { await source.identify() } }
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    Button("Open X in \(source.profile.name)") { source.open("https://x.com/home") }.buttonStyle(.link)
                }
                if let warning = source.warning {
                    Text(warning).foregroundStyle(.orange)
                } else {
                    Label("Uses your X sign-in in this profile. You’ll choose what to import before anything is saved on this Mac.",
                          systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .multilineTextAlignment(.center).frame(maxWidth: 370).padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search posts, authors or ideas", text: $source.query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { if !source.searching, let first = source.items.first { source.open(first.record.url) } }
                if !source.query.isEmpty {
                    Button { source.query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                Button { focused = true } label: { Text("⌘F").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("Focus search")
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(focused ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: focused ? 2 : 1))
            HStack {
                Picker("Collection", selection: $source.collection) {
                    Text("All").tag(SavedX.Collection?.none)
                    ForEach(SavedX.Collection.allCases, id: \.self) { kind in
                        Text(kind.title).tag(Optional(kind))
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if source.busy || source.searching { ProgressView().controlSize(.small) }
                if source.loadingOlder {
                    Button("Stop loading") { source.stopPaging() }.keyboardShortcut(.cancelAction)
                } else {
                    Button { Task { await source.refresh(keepingPlace: true) } } label: { Label("Sync now", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r").disabled(source.busy)
                }
                Menu {
                    Toggle(lowPower ? "Check hourly in Low Power Mode" : "Check every 15 minutes", isOn: $source.automatic)
                    if let selected = source.connection?.collections {
                        Section("Import from X") {
                            ForEach(SavedX.Collection.allCases, id: \.self) { kind in
                                Toggle(kind.title, isOn: Binding(get: { selected.contains(kind) },
                                    set: { source.select(kind, enabled: $0) }))
                                .disabled(source.busy || (selected.count == 1 && selected.contains(kind)))
                            }
                        }
                    }
                    Divider()
                    Button("Open X") { source.open("https://x.com/home") }
                    Button("Disconnect and erase…", role: .destructive) { confirming = true }.disabled(source.busy)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Manage Saved")
            }
        }.padding(18)
    }

    private func status(_ connection: SavedLibrary.Connection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("X · @\(connection.account)").fontWeight(.semibold)
                Text("\(source.count) saved locally").foregroundStyle(.secondary)
                    .help("Unique posts on this Mac across all collections. Scroll down to load older posts from X.")
                Spacer()
                if let message = source.progress {
                    Text(message)
                } else if let date = connection.lastSuccess {
                    if connection.newCount > 0, !connection.needsSignIn, connection.failed.isEmpty {
                        Text("\(connection.newCount) new").foregroundStyle(.tint)
                    }
                    Text("Synced \(date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened))").foregroundStyle(.secondary)
                        .help(date.formatted())
                }
            }
            if let warning = source.warning {
                Text(warning).foregroundStyle(.orange)
            } else if connection.needsSignIn {
                HStack {
                    Text("Sync paused. Sign in as @\(connection.account), then sync again.")
                    Button("Open X") { source.open("https://x.com/home") }.buttonStyle(.link)
                }
            } else if !connection.failed.isEmpty && !source.busy {
                Label("Couldn’t check " + connection.failed.map(\.title).joined(separator: " or ") + ". Your saved posts are still here.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }.font(.callout).padding(.horizontal, 18).padding(.vertical, 12)
    }

    @ViewBuilder private var results: some View {
        if source.searchError {
            ContentUnavailableView {
                Label("Search unavailable", systemImage: "exclamationmark.circle")
            } actions: { Button("Try again") { source.search() } }
        } else if source.items.isEmpty {
            if source.busy || source.searching {
                ContentUnavailableView("Looking for posts…", systemImage: "bookmark")
            } else if source.query.isEmpty, let kind = source.collection, source.connection?.collections.contains(kind) == false {
                ContentUnavailableView {
                    Label("\(kind.title) are turned off", systemImage: "bookmark")
                } actions: {
                    Button("Import \(kind.title)") {
                        source.select(kind, enabled: true)
                        Task { await source.refresh(keepingPlace: true) }
                    }
                }
            } else if source.query.isEmpty {
                ContentUnavailableView {
                    Label("No posts here yet", systemImage: "bookmark")
                } description: {
                    Text("Like or bookmark a post on X, then choose Sync now.")
                } actions: {
                    if source.canLoadOlder { pageFooter }
                }
            } else {
                ContentUnavailableView.search(text: source.query)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(source.items) { hit in
                        row(hit).padding(.horizontal, 4).padding(.vertical, 4)
                        Divider()
                    }
                    pageFooter.padding(.vertical, 16)
                }.padding(.horizontal, 16)
            }
            .onScrollGeometryChange(for: ScrollPosition.self) { geometry in
                ScrollPosition(y: geometry.visibleRect.minY, remaining: geometry.contentSize.height - geometry.visibleRect.maxY,
                               viewport: geometry.containerSize)
            } action: { old, new in
                // A short list appearing, a query, or a resize must not start a network read.
                if old.viewport == new.viewport, new.y > max(0, old.y), new.remaining < 420, !source.pageError {
                    source.loadNext()
                }
            }
            .id([source.collection?.rawValue ?? "", source.query])
        }
    }

    private struct ScrollPosition: Equatable {
        let y, remaining: CGFloat
        let viewport: CGSize
    }

    @ViewBuilder private var pageFooter: some View {
        if source.loadingOlder || (source.more && source.searching) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(source.progress ?? "Loading more…").foregroundStyle(.secondary)
            }
        } else if source.pageError {
            HStack {
                Text("Couldn’t load older posts from X.").foregroundStyle(.secondary)
                Button("Try again") { source.loadNext() }.buttonStyle(.link)
            }
        } else if source.more || source.canLoadOlder {
            let kind = source.collection?.title.lowercased() ?? "posts"
            Button(source.more ? "Load more" : "Load older \(kind) from X") { source.loadNext() }
                .buttonStyle(.link).disabled(source.busy || source.searching)
        } else if source.query.isEmpty && !source.busy && !source.searching && source.connection?.needsSignIn == false {
            Text("End of saved posts").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func row(_ hit: HistoryHit) -> some View {
        let item = hit.record
        return HStack(spacing: 10) {
            Button { source.open(item.url) } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.title).fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        if item.appearance.contains("Liked") {
                            Image(systemName: "heart.fill").foregroundStyle(.pink).accessibilityLabel("Liked")
                        }
                        if item.appearance.contains("Bookmarked") {
                            Image(systemName: "bookmark.fill").foregroundStyle(.blue).accessibilityLabel("Bookmarked")
                        }
                        Text(item.seen.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption).foregroundStyle(.secondary).help("First imported " + item.seen.formatted())
                    }
                    Text(verbatim: item.text.isEmpty ? "Open media on X" : item.text)
                        .lineLimit(5).lineSpacing(2).multilineTextAlignment(.leading)
                }.padding(.vertical, 10).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Open post on X")
            Menu {
                Button("Open on X") { source.open(item.url) }
                Button("Copy link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.url, forType: .string)
                }
                Divider()
                Button("Forget post…", role: .destructive) { removal = hit }.disabled(source.busy)
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Post actions")
        }
    }

    private var footer: some View {
        HStack {
            if source.indexError || source.keywordFallback {
                Text("Using keyword search")
                Button("Retry indexing") { source.index(); source.search() }.buttonStyle(.link)
            } else if model.ready {
                Label(source.pending > 0 ? "\(source.pending) waiting to index" : "On-device semantic search", systemImage: "sparkles")
            } else {
                Button(model.downloading ? "Downloading…" : "Enable semantic search · 388 MB") { model.download() }
                    .disabled(model.downloading)
                Text(model.error ?? "Keyword search is ready.")
            }
            Spacer()
            if !source.automatic || source.connection?.needsSignIn == true {
                Text("Auto-sync paused")
            } else if lowPower {
                Text("Hourly in Low Power Mode")
            } else {
                Text("⌘K → saved: topic")
            }
        }.font(.caption).foregroundStyle(.secondary).padding(12)
    }
}
