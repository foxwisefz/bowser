import AppKit
import BowserSurfaceKit
import UserNotifications

struct LearnedWatch: Codable, Equatable {
    let recipeID: UUID
    let titleContains: String
    let status: String

    func events(_ rows: [LearnedList.Row], source: WatchSource, at date: Date) -> [WatchEvent] {
        rows.map { row in
            let state = (row.state.map { "\nStatus: " + $0 } ?? "") +
                (row.needsReview.map { $0 ? "\nYour review requested" : "\nNo review requested from you" } ?? "")
            return WatchEvent(url: row.url.absoluteString, title: row.title, body: row.title + state,
                              kind: source.success == nil ? "Initial list" : "List update",
                              captured: date, source: source.url, listState: row.state)
        }
    }

    func shouldNotify(_ event: WatchEvent, previous: WatchEvent?) -> Bool {
        guard event.kind == "List update",
              titleContains.isEmpty || event.title.localizedCaseInsensitiveContains(titleContains) else { return false }
        return status.isEmpty || (event.listState == status.lowercased() && previous?.listState != event.listState)
    }
}

extension WatchProject {
    func listSummary(_ item: WatchEvent) -> String {
        guard item.kind == "List update" || item.kind == "Initial list" else { return item.readingText }
        let prior = item.kind == "Initial list" ? nil : previous(item)
        var lines = [String]()
        if let old = prior?.listState, let current = item.listState, old != current {
            lines.append(old.capitalized + " → " + current.capitalized)
        } else if let current = item.listState {
            lines.append("Status: " + current.capitalized)
        }
        if let previousTitle = prior?.title, previousTitle != item.title {
            lines.append("Previously “" + previousTitle + "”")
        }
        if item.body.hasSuffix("\nYour review requested") { lines.append("Your review requested") }
        if item.body.hasSuffix("\nNo review requested from you") { lines.append("No review requested from you") }
        if lines.isEmpty { return item.kind == "Initial list" ? "First check" : "New to this view" }
        return lines.joined(separator: "\n")
    }
}

extension WatchLibrary {
    func readList(_ rule: LearnedWatch, source: WatchSource) async throws -> [WatchEvent] {
        let account = profile.siteAccount
        func recipe() -> LearnedList? {
            ListLibrary.shared.lists(account).first { $0.id == rule.recipeID && $0.page.absoluteString == source.url }
        }
        guard let list = recipe() else { throw WatchCollector.CheckError(message: "List forgotten. Remove this source.") }
        let region: LearnedList.Candidate
        if (list.filters ?? [:]).keys.allSatisfy({ ["state", "status"].contains($0) }) {
            region = try await list.liveRegion(profile.dataStore)
        } else {
            region = try await list.renderedRegion(profile.dataStore)
        }
        try Task.checkCancellation()
        guard recipe() != nil, !region.rows.isEmpty,
              (list.filters ?? [:]).allSatisfy({ region.filters?[$0.key] == $0.value }),
              rule.status.isEmpty || region.rows.allSatisfy({ $0.state != nil }) else {
            throw WatchCollector.CheckError(message: "List or filters could not be verified.")
        }
        return rule.events(region.rows, source: source, at: Date())
    }

    func changes(since date: Date) -> [CommandPaletteState.Live] {
        let events = projects.flatMap { project in
            project.events.filter { $0.kind == "List update" && $0.captured >= date }.map { (project.name, $0) }
        }.sorted { $0.1.captured > $1.1.captured }
        return events.prefix(20).map { name, event in
            let state = event.listState.map { $0.capitalized + " · " } ?? ""
            return .init(event.title, state + name + " · " + event.captured.formatted(date: .abbreviated, time: .shortened),
                         "Watch", .item(event.url))
        }
    }
}

extension WatchCenter {
    func watchList(_ list: LearnedList, profile: Profile) {
        start()
        let key = TabArchiveStore.profileKey(profile)
        guard let library = libraries[key], WatchSource.validated(list.page.absoluteString) != nil,
              ListLibrary.shared.lists(profile.siteAccount).contains(where: { $0.id == list.id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Watch “" + list.name + "”?"
        alert.informativeText = "Bowser will check this list every hour while running, using your " + profile.name +
            " session. Watch saves visible titles, links and statuses. Only new or changed items in this view can trigger alerts. The first check is silent."
        let title = NSTextField(string: "")
        title.placeholderString = "Notify when the title contains…"
        title.setAccessibilityLabel("Title contains")
        let state = NSTextField(string: "")
        state.placeholderString = "When status becomes… (e.g. merged)"
        state.setAccessibilityLabel("Status becomes")
        let fields = NSStackView(views: list.operation?.state == nil ? [title] : [title,state])
        fields.orientation = .vertical
        fields.frame = NSRect(x: 0,y: 0,width: 356,height: list.operation?.state == nil ? 26 : 58)
        for field in fields.arrangedSubviews { field.widthAnchor.constraint(equalToConstant: 356).isActive = true }
        alert.accessoryView = fields
        alert.addButton(withTitle: "Watch and notify")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let rule = LearnedWatch(recipeID: list.id, titleContains: title.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                status: state.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let existing = library.projects.first { $0.sources.contains { $0.learned == rule } }
        let project = existing ?? WatchProject(name: list.name, sources: [WatchSource(url: list.page.absoluteString, learned: rule)])
        if existing == nil {
            library.put(project)
            guard library.projects.contains(where: { $0.id == project.id }) else { return }
            library.refresh(project)
        }
        library.focusedProject = project.id
        show(profile: profile, suggested: nil)
        if Bundle.main.bundleURL.pathExtension == "app" {
            Task {
                let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if granted != true { library.warning = "Notifications are off. Changes will still appear in Watch." }
            }
        }
    }

    func recentChanges(_ query: String, profile: Profile) -> [CommandPaletteState.Live]? {
        let phrase = LearnedList.normalize(query).trimmingCharacters(in: .punctuationCharacters)
        guard ["what changed since yesterday","changes since yesterday","what changed today","changes today"].contains(phrase) else { return nil }
        guard let library = libraries[TabArchiveStore.profileKey(profile)],
              library.projects.contains(where: { $0.sources.contains { $0.learned != nil } }) else {
            return [.init("No learned lists are being watched", "Choose a list’s bell in Learning Activity.", "Learn", .learning)]
        }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let since = phrase.hasSuffix("today") ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let results = library.changes(since: since)
        let label = results.isEmpty ? "No recorded list changes" : "Open all runs in Watch"
        return results + [.init(label, "Watched lists · " + profile.name, "Watch", .watch)]
    }
}
