import SwiftUI

struct WatchWindow: View {
    @ObservedObject var library: WatchLibrary
    @State private var selected: UUID?
    @State private var eventID: UUID?
    @State private var filter = "Timeline"
    @State private var query = ""
    @State private var question = ""
    @State private var answer = ""
    @State private var references = [WatchEvent]()
    @State private var adding = false
    @State private var creating = false
    @State private var deleting = false
    @State private var title = ""
    @State private var address = ""
    @State private var showingRuns = false
    @State private var reviewing = false
    @State private var inspected: WatchRun?
    @State private var oldest = false
    @State private var news = false
    @State private var kind = "All"
    @FocusState private var searching: Bool

    private var project: WatchProject? {
        library.projects.first { $0.id == selected } ?? library.projects.first
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 246).background(.bar)
            Divider()
            if let project {
                VStack(spacing: 0) {
                    activity(project)
                    Divider()
                    HStack(spacing: 0) {
                        timeline(project).frame(width: 367)
                        Divider()
                        detail(project)
                    }
                }
                .sheet(isPresented: $showingRuns) {
                    WatchRunsView(project: project) { run in
                        reset()
                        inspected = run
                        showingRuns = false
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Watch a story unfold", systemImage: "waveform.path.ecg")
                } description: {
                    Text("Start with a website, an X account or a post. Add more sources as the story grows.")
                } actions: {
                    Button("New Watch") { begin(true) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(minWidth: 1010, minHeight: 590)
        .background {
            Button("Find in Watch") {
                if filter == "Ask" { filter = "Timeline" }
                searching = true
            }.keyboardShortcut("f", modifiers: .command).opacity(0)
        }
        .sheet(isPresented: $adding) { editor }
        .alert("Delete this watch and its local evidence?", isPresented: $deleting) {
            Button("Delete", role: .destructive) { if let project { library.remove(project); reset() } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Watch", isPresented: Binding(get: { library.warning != nil }, set: { _ in library.warning = nil })) {
            Button("OK") { library.warning = nil }
        } message: { Text(library.warning ?? "") }
    }

    func reset() {
        reviewing = false
        inspected = nil
        eventID = nil
        query = ""
        kind = "All"
        filter = "Timeline"
        answer = ""
        question = ""
        references = []
    }

    func activity(_ project: WatchProject) -> some View {
        let current = project.activeSources.first { $0.id == library.checking }
        let count = project.unreviewed?.count ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                if current != nil { ProgressView().controlSize(.small) }
                else { Circle().fill(project.nextCheck == nil ? Color.secondary : .green).frame(width: 8, height: 8) }
                Text(project.status(checking: current)).fontWeight(.semibold).lineLimit(1)
                if let last = project.sources.compactMap(\.checked).max() {
                    Text("Last check " + last.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
                if current == nil, let next = project.nextCheck {
                    TimelineView(.periodic(from: Date(), by: 30)) { clock in
                        Text(next <= clock.date ? "Due now" : "Next " + next.formatted(date: .omitted, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Runs") { showingRuns = true }
            }
            HStack {
                if let inspected {
                    Text(WatchSource(url: inspected.source).label + " · " + inspected.finished.formatted()).lineLimit(1)
                    Spacer()
                    Button("Back to timeline") { reset() }
                } else if count > 0 {
                    Text(project.digest).font(.headline).lineLimit(2)
                    Spacer()
                    if reviewing {
                        Button("All entries") { reset() }
                        Button("Mark all reviewed") {
                            var copy = project
                            copy.reviewed()
                            library.put(copy)
                            reset()
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Review changes (\(count))") { reset(); reviewing = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    Text(project.runs == nil ? "Current archive · \(project.events.count) entries. Changes will appear here after each check." :
                            "All caught up · \(project.events.count) entries in the timeline")
                        .foregroundStyle(.secondary)
                }
            }
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    func begin(_ new: Bool) {
        news = false
        creating = new
        address = WatchSource.validated(library.suggestion)?.absoluteString ?? ""
        title = ""
        adding = true
    }

    var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(creating ? "New Watch" : "Add a source").font(.title2.bold())
            if creating { TextField("Project name", text: $title) }
            Picker("Source", selection: $news) {
                Text("Website or X").tag(false)
                Text("News search").tag(true)
            }.pickerStyle(.segmented).onChange(of: news) { address = "" }
            TextField(news ? "Keywords or quoted phrases" : "https://…", text: $address)
            Text(news ? "Sends the query to Google News. Saves matching headlines and links using US English results. Feed timestamps may be approximate." : "Use a public HTTPS page, X profile, search or post. X uses this profile’s sign-in. Other sites open without cookies. Only visible samples are saved locally.").foregroundStyle(.secondary)
            let target = (news ? WatchSource.newsURL(address) : WatchSource.validated(address))?.absoluteString
            let duplicate = !creating && project?.sources.contains { $0.url == target } == true
            if duplicate { Text("Already watching this source.").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { adding = false }.keyboardShortcut(.cancelAction)
                Button(creating ? "Start Watching" : "Add Source") {
                    guard let target else { return }
                    var item = WatchProject(name: title.trimmingCharacters(in: .whitespacesAndNewlines), sources: [])
                    if !creating, let project { item = project }
                    item.sources.append(WatchSource(url: target))
                    library.put(item)
                    selected = item.id
                    if creating { reset() }
                    library.refresh()
                    adding = false
                }.disabled(target == nil || duplicate || (creating && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 440)
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Watch", systemImage: "waveform.path.ecg").font(.title2.bold())
                Spacer()
                Button { begin(true) } label: { Image(systemName: "plus") }.help("New Watch")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(library.projects) { item in
                        Button {
                            selected = item.id
                            reset()
                        } label: {
                            HStack {
                                Text(item.name).lineLimit(1).fontWeight(.medium)
                                Spacer()
                                Text("\(item.events.count)").monospacedDigit()
                            }
                            .padding(9).background(item.id == project?.id ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                    }
                    if let project {
                        Divider().padding(.vertical, 8)
                        HStack {
                            Text("Sources").font(.headline)
                            Spacer()
                            Button { begin(false) } label: { Image(systemName: "plus.circle") }.help("Add source")
                        }.padding(.bottom, 6)
                        ForEach(project.sources) { source in sourceRow(source, project) }
                    }
                }
            }
            if let project {
                Divider()
                controls(project)
            }
        }.padding(15)
    }

    func sourceRow(_ source: WatchSource, _ project: WatchProject) -> some View {
        HStack {
            let checking = library.checking == source.id
            let failed = source.error != nil
            Image(systemName: !source.enabled ? "pause.circle" : checking ? "arrow.triangle.2.circlepath" : failed ? "exclamationmark.triangle" : "globe")
                .foregroundStyle(failed && source.enabled ? Color.orange : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.label).lineLimit(1).truncationMode(.middle)
                Text(!source.enabled ? "Paused" : checking ? "Checking…" : source.error ?? source.success?.formatted() ?? "Pending")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Menu {
                if let gaps = source.gaps, !gaps.isEmpty {
                    Menu("Past gaps") {
                        ForEach(Array(gaps.reversed().enumerated()), id: \.offset) { _, gap in
                            Text(gap.at.formatted() + " · " + gap.value)
                        }
                    }
                }
                Button("Open source") { open(source.url) }
                Button(source.enabled ? "Pause source" : "Resume source") {
                    var update = project
                    if let i = update.sources.firstIndex(of: source) { update.sources[i].enabled.toggle() }
                    library.put(update)
                    library.refresh()
                }
                Button("Remove source", role: .destructive) {
                    var update = project
                    update.sources.removeAll { $0.id == source.id }
                    library.put(update)
                }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }.help(source.url + "\nLast success " + (source.success?.formatted() ?? "never")).padding(.vertical, 3)
    }

    func controls(_ project: WatchProject) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(project.paused ? "Resume" : "Pause") {
                    var update = project
                    update.paused.toggle()
                    library.put(update)
                    library.refresh()
                }
                Button("Check now") { library.refresh(project) }.disabled(project.paused || library.checking != nil)
                Spacer()
                Menu {
                    Button("Export Markdown and images…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            do { try library.archive.export(project, to: url) }
                            catch { library.warning = error.localizedDescription }
                        }
                    }
                    Button("Delete Watch…", role: .destructive) { deleting = true }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            Picker("Check every", selection: Binding(get: { project.intervalMinutes }, set: { value in
                var update = project
                update.intervalMinutes = value
                library.put(update)
            })) {
                Text("15 minutes").tag(15)
                Text("Hour").tag(60)
                Text("6 hours").tag(360)
                Text("Day").tag(1440)
            }
            let gaps = project.activeSources.filter { $0.error != nil }.count
            if gaps > 0 {
                Label("\(gaps) sources need attention", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text(project.paused ? "Collection paused" : "Samples while Bowser is running. Posts may be missed.").font(.caption).foregroundStyle(.secondary)
        }
    }

    func visible(_ project: WatchProject) -> [WatchEvent] {
        if filter == "Ask" { return references }
        let scope: Set<UUID>?
        if let inspected { scope = Set(inspected.added + inspected.updated) }
        else if reviewing { scope = Set(project.unreviewed ?? []) }
        else { scope = nil }
        let items = project.timeline.filter { e in
            (scope?.contains(e.id) ?? true) &&
            (kind == "All" || e.kind == kind) && e.matches(query) && (filter != "Playbook" || !(e.note ?? "").isEmpty)
        }
        return oldest ? Array(items.reversed()) : items
    }

    func timeline(_ project: WatchProject) -> some View {
        let items = visible(project)
        let days = Dictionary(grouping: items) { Calendar.current.startOfDay(for: $0.date) }
        let dates = days.keys.sorted { oldest ? $0 < $1 : $0 > $1 }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 13) {
                Picker("View", selection: $filter) {
                    ForEach(["Timeline", "Playbook", "Ask"], id: \.self) { Text($0) }
                }.labelsHidden().pickerStyle(.segmented)
                    .onChange(of: filter) {
                        if filter != "Timeline" { reviewing = false; inspected = nil }
                    }
                if filter == "Ask" {
                    HStack {
                        TextField("Ask about this watch", text: $question).onSubmit { ask(project) }
                        Button { ask(project) } label: { Image(systemName: "arrow.up.circle.fill") }
                    }
                } else {
                    HStack {
                        TextField("Search posts, pages and notes", text: $query).focused($searching)
                        Menu {
                            Picker("Show", selection: $kind) {
                                Text("All events").tag("All")
                                ForEach(Set(project.events.map(\.kind)).sorted(), id: \.self) { Text($0) }
                            }
                        } label: {
                            if kind == "All" { Image(systemName: "line.3.horizontal.decrease.circle") }
                            else { Text(kind) }
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Filter events")
                        Button { oldest.toggle() } label: { Image(systemName: oldest ? "arrow.up" : "arrow.down") }
                            .help(oldest ? "Oldest first" : "Newest first")
                    }
                }
            }.padding(15)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if filter == "Ask" {
                        if !answer.isEmpty { Text(answer).textSelection(.enabled).padding(10) }
                        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                            row(item, items, prefix: "[\(i+1)] ")
                        }
                    } else {
                        ForEach(dates, id: \.self) { day in
                            Text(day.formatted(date: .long, time: .omitted)).font(.headline)
                                .padding(.leading, 10).padding(.top, 12).padding(.bottom, 4)
                            ForEach(days[day] ?? []) { item in row(item, items) }
                        }
                    }
                }.padding(7)
            }.id(filter + query + String(oldest))
        }.background(Color(nsColor: .controlBackgroundColor))
    }

    func ask(_ project: WatchProject) {
        let prompt = question
        guard !prompt.isEmpty else { return }
        references = project.evidence(for: prompt)
        eventID = nil
        answer = "Checking the evidence…"
        Task {
            let result = await WatchLibrary.answer(prompt, using: references)
            if self.project?.id == project.id && question == prompt { answer = result }
        }
    }

    func row(_ e: WatchEvent, _ items: [WatchEvent], prefix: String = "") -> some View {
        let text = filter == "Playbook" ? e.note ?? "" : e.readingText
        return Button { eventID = e.id } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if project?.unreviewed?.contains(e.id) == true {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7).help("Unreviewed")
                    }
                    Text(prefix + e.title).fontWeight(.semibold).lineLimit(1)
                    Spacer()
                    if !(e.note ?? "").isEmpty { Image(systemName: "bookmark.fill").foregroundStyle(.orange) }
                    Text(e.date, style: .time).monospacedDigit().foregroundStyle(.secondary).font(.caption)
                }
                Text(text.prefix(450).split(whereSeparator: \.isWhitespace).joined(separator: " "))
                    .lineLimit(3).multilineTextAlignment(.leading)
                if let change = e.engagementChange, reviewing {
                    Text(change).font(.caption).foregroundStyle(Color.accentColor)
                }
                Text(e.kind).font(.caption).foregroundStyle(.secondary)
            }.padding(11).contentShape(Rectangle())
                .background((items.first { $0.id == eventID } ?? items.first)?.id == e.id ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
    }

    func open(_ url: String) {
        guard URL(string: url)?.scheme == "https" else { return }
        (NSApp.delegate as? AppDelegate)?.openTab(url: url, profile: library.profile.id)
    }

    @ViewBuilder func detail(_ project: WatchProject) -> some View {
        let items = visible(project)
        if let item = items.first(where: { $0.id == eventID }) ?? items.first {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(item.kind.uppercased()).tracking(1.3).font(.caption.bold()).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open original ↗") { open(item.url) }
                    }
                    Text(item.title).font(.title.bold()).textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 3) {
                        if let date = item.published { Text((item.kind == "Headline" ? "Feed date  " : "Published  ") + date.formatted(date: .long, time: .standard)) }
                        Text("Captured  " + item.captured.formatted(date: .long, time: .standard))
                    }.foregroundStyle(.secondary)
                    snapshot(item)
                    if let source = item.source, source != item.url {
                        Button("Found via " + WatchSource(url: source).label) { open(source) }.buttonStyle(.link)
                    }
                    Text(verbatim: item.readingText).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
                    ForEach(Array(item.media.enumerated()), id: \.offset) { i, link in
                        Button("View media \(i + 1) ↗") { open(link) }.buttonStyle(.link)
                    }
                    if let old = project.previous(item) {
                        DisclosureGroup("Compare with " + old.captured.formatted()) {
                            snapshot(old)
                            let before = old.body.components(separatedBy: "\n")
                            let after = item.body.components(separatedBy: "\n")
                            Text(verbatim: before.filter { !after.contains($0) }.map { "− " + $0 }.joined(separator: "\n")).foregroundStyle(.red)
                            Text(verbatim: after.filter { !before.contains($0) }.map { "+ " + $0 }.joined(separator: "\n")).foregroundStyle(.green)
                        }
                    }
                    if item.body != item.readingText {
                        DisclosureGroup("Original page text") { Text(verbatim: item.body).textSelection(.enabled) }
                    }
                    if !item.metrics.isEmpty {
                        Divider()
                        Text("Engagement").font(.headline)
                        if let change = item.engagementChange {
                            Text("Latest change · " + change).foregroundStyle(Color.accentColor)
                        }
                        ForEach(Array(item.metrics.reversed().enumerated()), id: \.offset) { _, reading in
                            VStack(alignment: .leading) {
                                Text(reading.at.formatted()).font(.caption).foregroundStyle(.secondary)
                                Text(reading.value).monospacedDigit()
                            }
                        }
                    }
                    Divider()
                    Label("Playbook", systemImage: "bookmark").font(.headline)
                    TextField("What would you try? Add an observation…", text: Binding(get: { item.note ?? "" }, set: { value in
                        guard var latest = library.projects.first(where: { $0.id == project.id }),
                              let i = latest.events.firstIndex(where: { $0.id == item.id }) else { return }
                        latest.events[i].note = value
                        library.put(latest)
                        if let j = references.firstIndex(where: { $0.id == item.id }) { references[j].note = value }
                    }), axis: .vertical).lineLimit(3...10)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(26)
            }.id(item.id)
        } else {
            ContentUnavailableView(filter == "Playbook" ? "Add notes to timeline entries" : filter == "Ask" ? "Ask about the evidence" : "No matching events", systemImage: "text.magnifyingglass")
        }
    }

    @ViewBuilder func snapshot(_ event: WatchEvent) -> some View {
        if let name = event.image, let file = library.archive.snapshot(name), let image = NSImage(contentsOf: file) {
            Image(nsImage: image).resizable().scaledToFit().cornerRadius(8)
        }
    }
}

private struct WatchRunsView: View {
    let project: WatchProject
    let inspect: (WatchRun) -> Void
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Runs").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Each source runs independently. Previously published items predate its last successful check.").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if project.runs?.isEmpty != false {
                        Text("Detailed history starts with the next check.").font(.headline)
                        ForEach(project.sources) { source in
                            HStack {
                                Text(source.label).lineLimit(1)
                                Spacer()
                                Text(source.error ?? source.checked?.formatted() ?? "Pending").foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach((project.runs ?? []).reversed()) { run in
                        HStack {
                            Image(systemName: run.error == nil ? "checkmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(run.error == nil ? Color.green : .orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(WatchSource(url: run.source).label).fontWeight(.medium).lineLimit(1).help(run.source)
                                Text(run.outcome)
                                Text("\(run.finished.formatted()) · \(run.manual ? "Manual" : "Automatic") · \(run.sampled) sampled")
                                    .foregroundStyle(.secondary).font(.caption)
                            }
                            Spacer()
                            if !run.added.isEmpty || !run.updated.isEmpty {
                                Button("View changes") { inspect(run) }
                            }
                        }
                        Divider()
                    }
                }
            }
        }.padding(22).frame(width: 570, height: 500)
    }
}
