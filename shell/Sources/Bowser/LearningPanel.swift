import SwiftUI
import WebKit
import Combine

extension BrowserWindowController {
    func toggleLearning() {
        if learningHost != nil { dismissLearning(); return }
        if askHost != nil { dismissAsk() }
        refreshLearning()
    }

    func dismissLearning() {
        guard let host = learningHost else { return }
        host.removeFromSuperview()
        learningHost = nil
        container.learningInset = 0
    }

    func refreshLearning() {
        guard let tab = activeTab, tab.usesPersistentDataStore, let root = window?.contentView,
              tab.profileId == profile.id, askHost == nil else { dismissLearning(); return }
        let panel = LearningPanel(learner: .shared, profile: profile, web: tab.webView,
                                  close: { [weak self] in self?.dismissLearning() },
                                  toggle: { [weak self] in
            if let self { ListSuggestions.shared.toggle(self) }
        }, manage: { [weak self] in
            if let self { ListLearning.shared.command("learned", owner: self) }
        }, run: { [weak self] query in
            if let self { CommandBar.shared.tryLearningQuery(query, owner: self) }
        }, runWorkflow: { [weak self] id in
            if let self { CommandBar.shared.runWorkflow(id, owner: self) }
        }, runList: { [weak self] list in
            if let self { CommandBar.shared.runList(list, owner: self) }
        }, runBriefing: { [weak self] sources in
            if let self { CommandBar.shared.runBriefing(sources, owner: self) }
        }, manageLearning: { [weak self] action in
            guard let self else { return }
            if action == "suggestions" { ListSuggestions.shared.manage(self.profile) }
            else { ListLearning.shared.command(action, owner: self) }
        }, windowID: resourceID)
        learningHost?.removeFromSuperview()
        let host = NSHostingView(rootView: panel)
        host.sizingOptions = []
        learningHost = host
        root.addSubview(host, positioned: .above, relativeTo: nil)
        layoutLearning()
    }

    func layoutLearning() {
        guard let host = learningHost, let bounds = window?.contentView?.bounds else { return }
        let width = min(336, max(0, bounds.width * 0.48))
        container.learningInset = width
        host.frame = NSRect(x: bounds.maxX - width, y: 0, width: width, height: max(0, bounds.height - 48))
    }
}

struct LearningPanel: View {
    @ObservedObject var learner: ListSuggestions
    let profile: Profile
    let web: WKWebView
    let close: () -> Void
    let toggle: () -> Void
    let manage: () -> Void
    let run: (String) -> Void
    var runWorkflow: (String) -> Void = { _ in }
    var runList: (LearnedList) -> Void = { _ in }
    var runBriefing: ([ListBriefing.Source]) -> Void = { _ in }
    var manageLearning: (String) -> Void = { _ in }
    var windowID: String = ""
    @State private var page: URL?
    @State private var workflowError = false
    @State private var resetFlows = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Color.accentColor)
                Text("Learning Activity").font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close learning activity")
            }.padding(16)
            Divider()
            if let page, let host = page.host, page.scheme == "https" {
                site(host, page: page).id(host)
            } else {
                ContentUnavailableView("Open a website", systemImage: "globe",
                                       description: Text("Auto-learn works on HTTPS pages in a regular tab."))
            }
            Divider()
            RankingActivity(account: profile.siteAccount).id(profile.siteAccount)
            Divider()
            HStack {
                Menu("Manage") {
                    Button("Learn this list…") { manageLearning("learn") }
                    Button("Teach a filter…") { manageLearning("teach") }
                    Button("Stop teaching") { manageLearning("stop-learning") }
                    Divider()
                    Button("Saved lists…", action: manage)
                    Button("Auto-learn sites and suggestions…") { manageLearning("suggestions") }
                }.menuStyle(.borderlessButton).fixedSize()
                Spacer()
                Text(profile.name).foregroundStyle(.secondary).lineLimit(1)
            }.font(.callout).padding(14)
        }
        .background(.regularMaterial)
        .overlay(alignment: .leading) { Divider() }
        .alert("Reset predictions and workflows?", isPresented: $resetFlows) {
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                do { try learner.resetWorkflows(profile.siteAccount) } catch { workflowError = true }
            }
        } message: { Text("Clears usage patterns, item comparisons and dismissals for this profile. Your saved lists stay available.") }
        .alert("Couldn’t update workflows", isPresented: $workflowError) { Button("OK") {} }
        .onReceive(web.publisher(for: \.url).removeDuplicates()) { page = $0 }
    }

    private func briefing(_ sources: [ListBriefing.Source], account: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Briefing", systemImage: "newspaper").font(.headline)
                Spacer()
                Button("Catch me up") { runBriefing(sources) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
            ForEach(sources) { source in
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: source.attention > 0 ? "exclamationmark.circle.fill" :
                          (source.changed ? "circle.fill" : "circle"))
                        .foregroundStyle(source.attention > 0 ? Color.orange :
                            (source.changed ? Color.accentColor : Color.secondary))
                        .font(.caption).frame(width: 12, height: 16)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.list.name).fontWeight(.medium)
                        if let date = source.date {
                            if source.attention > 0 {
                                Text(source.attention == 1 ? "1 needs attention" : "\(source.attention) need attention").foregroundStyle(.orange)
                            }
                            Text(source.summary ?? "First check saved").font(.callout)
                            HStack(spacing: 4) {
                                Text(source.list.page.host ?? "").lineLimit(1)
                                Text("·")
                                Text(date.formatted(.relative(presentation: .numeric)))
                            }.font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("No checks yet · " + (source.list.page.host ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Menu {
                        Button("Check this list") { runList(source.list) }
                        Button("Hide from briefing and predictions for 14 days") {
                            do { try learner.mute(source.list, account: account) }
                            catch { workflowError = true }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(source.list.name + " options")
                }
            }
        }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func site(_ host: String, page: URL) -> some View {
        let account = profile.siteAccount
        let enabled = learner.enabled(host, account: account)
        let eligible = ListSuggestions.eligible(page)
        let workflows = learner.routines(account)
        let next = learner.prediction(account, host: host, window: windowID)
        let sources = learner.briefing(account, host: host, predicted: next?.list.id)
        let events = learner.events(host: host, account: account)
        let lists = learner.saved(host: host, account: account)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host).font(.body.weight(.semibold)).lineLimit(2)
                        Text(enabled ? "Auto-learn on" : "Auto-learn off").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Auto-learn", isOn: Binding(get: { enabled }, set: { _ in toggle() }))
                        .toggleStyle(.switch).labelsHidden().disabled(!eligible && !enabled)
                }
                if !eligible {
                    Text("This address is excluded. Open a list without search terms, pagination or a fragment.")
                        .foregroundStyle(.secondary)
                } else if !enabled {
                    Text("Turn on Auto-learn for this site in \(profile.name) to discover commands as you browse.")
                        .foregroundStyle(.secondary)
                }
                if !sources.isEmpty {
                    briefing(sources, account: account)
                } else if enabled {
                    Label("Your briefing", systemImage: "newspaper").font(.headline)
                    Text("Open a list and choose Learn in ⌘K, or revisit it for Auto-learn. Verified lists appear here unless hidden or awaiting review.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let next {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("Up next", systemImage: "sparkles").font(.headline)
                            Spacer()
                            Button("Hide for 14 days") {
                                do { try learner.mute(next.list, account: account) }
                                catch { workflowError = true }
                            }.buttonStyle(.link).font(.caption)
                        }
                        Button { runList(next.list) } label: {
                            HStack {
                                Text(next.list.name).fontWeight(.medium)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Text(next.reason + " · " + (next.list.page.host ?? "")).font(.callout).foregroundStyle(.secondary)
                    }.padding(12).background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
                if enabled || !workflows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Workflows", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                            Spacer()
                            Menu {
                                Button("Reset predictions and workflows…", role: .destructive) { resetFlows = true }
                            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                                .accessibilityLabel("Manage workflows")
                        }
                        if workflows.isEmpty {
                            Text("Run two learned lists in order within 10 minutes in this window. After three rounds in 14 days, Bowser suggests one command. Both sites need Auto-learn on.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        ForEach(workflows) { flow in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Used together \(flow.count) times").font(.caption).foregroundStyle(.secondary)
                                ForEach([flow.first, flow.second]) { list in
                                    HStack {
                                        Image(systemName: list.id == flow.first.id ? "1.circle" : "2.circle")
                                        VStack(alignment: .leading) {
                                            Text(list.name).fontWeight(.medium)
                                            Text(list.page.host ?? "").foregroundStyle(.secondary).font(.caption)
                                        }
                                    }
                                }
                                HStack {
                                    Button("Run both") { runWorkflow(flow.id) }.buttonStyle(.borderedProminent)
                                    Spacer()
                                    Button("Dismiss") {
                                        do { try learner.dismissWorkflow(flow, account: account) }
                                        catch { workflowError = true }
                                    }.buttonStyle(.link)
                                }
                            }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                if !lists.isEmpty {
                    Text("Ask in ⌘K").font(.headline)
                    ForEach(lists.filter { !$0.needsReview }.suffix(5)) { list in
                        Button { runList(list) } label: {
                            HStack {
                                Text(list.name).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer()
                                Text(list.operation?.direct != nil ? "Direct" : list.feed != nil ? "Feed" : "Page")
                                    .font(.caption).foregroundStyle(.secondary)
                                Image(systemName: "arrow.up.right")
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                if !ListOperation.reviewSources(lists).isEmpty {
                    Button("Which PRs need my review?") { run("Which PRs need my review?") }.buttonStyle(.link)
                }
                if let query = learner.prompt(host: host, account: account) {
                    Button { run(query) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Try in ⌘K", systemImage: "sparkles").font(.callout.weight(.semibold))
                            HStack {
                                Text(query).multilineTextAlignment(.leading)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }
                        }.padding(12).background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                }
                if enabled {
                    Text("This session").font(.headline)
                    if events.isEmpty {
                        Text("Follow a link or change a filter. When you visit the same list twice, Bowser checks a fresh copy before saving it.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(events) { event in LearningEventRow(event: event) }
                }
                if !lists.isEmpty {
                    Divider()
                    Text("Saved on this site · \(lists.count)").font(.headline)
                    ForEach(lists.reversed()) { recipe in
                        HStack {
                            Button { runList(recipe) } label: {
                                Label(recipe.name, systemImage: recipe.needsReview ? "exclamationmark.circle" :
                                      (recipe.operation == nil ? "list.bullet" : "network"))
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer()
                            if WatchSource.validated(recipe.page.absoluteString) != nil {
                                Button { WatchCenter.shared.watchList(recipe, profile: profile) } label: {
                                    Image(systemName: "bell").padding(4)
                                }.help("Watch " + recipe.name).accessibilityLabel("Watch " + recipe.name)
                            }
                        }.buttonStyle(.plain).disabled(recipe.needsReview)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }
}

private struct LearningEventRow: View {
    let event: ListSuggestions.Event
    private var style: (String, String, Color) {
        switch event.stage {
        case .noticed: ("First visit", "eye", .secondary)
        case .checking: ("Checking", "arrow.triangle.2.circlepath", .blue)
        case .saved: ("Saved", "checkmark.circle.fill", .green)
        case .skipped: ("Skipped", "minus.circle", .secondary)
        case .retry: ("Needs another visit", "exclamationmark.circle", .orange)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: style.1).foregroundStyle(style.2).frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(style.0).fontWeight(.medium)
                    Spacer()
                    Text(event.time, style: .time).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
                Text(event.title).fontWeight(.medium).lineLimit(2)
                Text(event.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct RankingActivity: View {
    let account: String
    @State private var expanded = false
    @State private var confirming = false
    @State private var failed = false
    @State private var lists = LocalRanking.Stats()
    @State private var pages = LocalRanking.Stats()

    var body: some View {
        DisclosureGroup("Personalization on this Mac", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Your choices help rank suggestions in this profile.").foregroundStyle(.secondary)
                Text("Learned commands").bold()
                Text("First choice \(lists.first) of \(lists.choices) · \(lists.corrections) alternate picks")
                Text("\(lists.successes) verified · \(lists.failures) failed · \(lists.ignored) dismissed")
                Text("History and Recall").bold()
                Text("First choice \(pages.first) of \(pages.choices) · \(pages.corrections) alternate picks")
                if failed { Text("Couldn’t reset all preferences. Try again.").foregroundStyle(.red) }
                Button("Reset ranking…") { confirming = true }.buttonStyle(.link)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        }.font(.callout).padding(12)
        .task(id: expanded) {
            guard expanded else { return }
            await refresh()
            for await _ in NotificationCenter.default.notifications(named: LocalRanking.changed) {
                await refresh()
            }
        }
        .alert("Reset ranking for this profile?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                Task {
                    failed = false
                    do {
                        try await LocalRanking.shared.reset(account, kind: .list)
                        try await LocalRanking.shared.reset(account, kind: .history)
                    } catch { failed = true }
                    await refresh()
                }
            }
        } message: { Text("Clears learned preferences and counts. Your lists and browsing history stay saved.") }
    }

    private func refresh() async {
        lists = await LocalRanking.shared.stats(account, kind: .list)
        pages = await LocalRanking.shared.stats(account, kind: .history)
    }
}
