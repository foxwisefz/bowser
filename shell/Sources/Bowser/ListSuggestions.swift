import AppKit
import BowserSurfaceKit
import Combine
import CryptoKit
import WebKit

/// Opt-in per exact host and browser profile. Before verification only the
/// permission and salted digests of visits/dismissals survive a restart.
@MainActor final class ListSuggestions: ObservableObject {
    struct Event: Identifiable {
        enum Stage { case noticed, checking, saved, skipped, retry }
        let id = UUID()
        let time = Date()
        let account: String
        let host: String
        let stage: Stage
        let title: String
        let detail: String
        let fingerprint: String?
    }
    @Published private var history: [Event] = []

    func events(host: String, account: String) -> [Event] {
        Array(history.lazy.filter { $0.host == host && $0.account == account }.prefix(16))
    }

    func saved(host: String, account: String) -> [LearnedList] {
        library.lists(account).filter { $0.page.host == host }
    }

    func prompt(host: String, account: String) -> String? {
        let lists = library.lists(account)
        for list in lists.reversed() where list.page.host == host && !list.needsReview {
            if let prompt = ListVariant.prompt(for: list, lists: lists) { return prompt }
        }
        return nil
    }

    private func note(_ stage: Event.Stage, _ title: String, _ detail: String,
                      host: String, account: String, key: String? = nil) {
        guard enabled(host, account: account) else { return }
        if let key, stage == .saved || stage == .retry {
            history.removeAll { $0.fingerprint == key && $0.account == account && $0.stage == .checking }
        }
        history.insert(Event(account: account, host: host, stage: stage, title: title,
                             detail: detail, fingerprint: key), at: 0)
        if history.count > 100 { history.removeLast() }
    }

    static let shared = ListSuggestions(library: .shared)
    private let library: ListLibrary
    private lazy var workflows = ListWorkflows(root: library.root.appendingPathComponent("workflows"))

    private lazy var insights = ListInsights(root: library.root.appendingPathComponent("insights"))

    private func eligible(_ list: LearnedList, account: String) -> Bool {
        enabled(list.page.host ?? "", account: account) && library.lists(account).contains {
            $0.id == list.id && $0.page == list.page && !$0.needsReview
        }
    }

    func prediction(_ account: String, host: String?, window: String) -> ListInsights.Prediction? {
        let candidates = library.lists(account).filter { enabled($0.page.host ?? "", account: account) }
        guard !candidates.isEmpty else { return nil }
        return insights.predict(candidates, account: account, host: host,
                                after: workflows.lastStep(account, window: window), flows: routines(account))
    }

    func briefing(_ account: String, host: String?, predicted: UUID?) -> [ListBriefing.Source] {
        let lists = library.lists(account).filter {
            enabled($0.page.host ?? "", account: account) && LearnedList.permitted($0.page, from: $0.page)
        }
        guard !lists.isEmpty else { return [] }
        return insights.briefing(lists, account: account, predicted: predicted, host: host)
    }

    func canBrief(_ sources: [ListBriefing.Source], account: String) -> Bool {
        let lists = library.lists(account)
        return !sources.isEmpty && sources.allSatisfy { source in
            lists.contains(source.list) && eligible(source.list, account: account) &&
                insights.current(source, account: account)
        }
    }

    func mute(_ list: LearnedList, account: String) throws {
        guard eligible(list, account: account) else { return }
        try insights.mute(list.id, account: account)
        objectWillChange.send()
    }

    func compare(_ rows: [LearnedList.Row], list: LearnedList, account: String, started: Date) -> ListInsights.Check? {
        guard eligible(list, account: account) else { return nil }
        return insights.compare(rows, list: list, account: account, now: started)
    }

    func remember(_ check: ListInsights.Check?, list: LearnedList, account: String, host: String?, train: Bool) {
        guard let check, eligible(list, account: account) else { return }
        do { try insights.remember(check, list: list, account: account, host: host, train: train) }
        catch { NSLog("Could not save local list observations") }
    }

    func routines(_ account: String) -> [ListWorkflows.Suggestion] {
        workflows.suggestions(account, available: library.lists(account).filter {
            enabled($0.page.host ?? "", account: account)
        })
    }

    func completed(_ recipe: LearnedList?, account: String, window: String) {
        let eligible = recipe.flatMap { list in
            library.lists(account).first { $0.id == list.id && $0.page == list.page && !$0.needsReview &&
                enabled($0.page.host ?? "", account: account) }
        }
        do { try workflows.record(eligible?.id, account: account, window: window) }
        catch { NSLog("Could not persist learned workflow") }
        objectWillChange.send()
    }

    func dismissWorkflow(_ flow: ListWorkflows.Suggestion, account: String) throws {
        try workflows.dismiss(flow, account: account)
        objectWillChange.send()
    }

    func resetWorkflows(_ account: String) throws {
        try insights.forget(account)
        try workflows.forget(account)
        objectWillChange.send()
    }

    private let foreground: @MainActor (NSWindow) -> Bool
    typealias Reader = @MainActor (LearnedList, WKWebsiteDataStore) async throws -> LearnedList.Candidate
    private let read: Reader
    init(library: ListLibrary, read: @escaping Reader = { try await $0.renderedRegion($1) },
         foreground: @escaping @MainActor (NSWindow) -> Bool = { NSApp.isActive && $0.isKeyWindow }) {
        self.library = library
        self.read = read
        self.foreground = foreground
    }

    private struct Permission: Codable {
        let salt: UUID
        var visits: [String: Date] = [:]
        var ignored: [String] = []
    }
    struct Suggestion {
        let id: UUID
        let account: String
        let fingerprint: String
        let recipe: LearnedList
        let evidence: String
        let recorded: Date
        var command: String { "suggest-" + id.uuidString }
    }

    private var cache: [String: [String: Permission]] = [:]
    private var pending: [Suggestion] = []
    private var queue: [(Suggestion, WKWebsiteDataStore)] = []
    private var checks: [UUID: Task<Void, Never>] = [:]
    private func cancelChecks(where matches: (Suggestion) -> Bool) {
        for item in pending where matches(item) { checks[item.id]?.cancel() }
        queue.removeAll { matches($0.0) }
        pending.removeAll(where: matches)
    }

    private var observation: Task<Void, Never>?

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ account: String) -> URL {
        library.root.appendingPathComponent("sites-" + Self.digest(account) + ".json")
    }

    private func permissions(_ account: String) -> [String: Permission] {
        if let known = cache[account] { return known }
        let bytes = try? Data(contentsOf: file(account))
        let decoded = bytes.flatMap { try? JSONDecoder().decode([String: Permission].self, from: $0) } ?? [:]
        cache[account] = decoded
        return decoded
    }

    private func persist(_ sites: [String: Permission], account: String) throws {
        if sites.isEmpty {
            if FileManager.default.fileExists(atPath: file(account).path) { try FileManager.default.removeItem(at: file(account)) }
        } else {
            try FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(sites).write(to: file(account), options: .atomic)
        }
        cache[account] = sites
    }

    func enabled(_ host: String, account: String) -> Bool { permissions(account)[host] != nil }

    func set(_ on: Bool, host: String, account: String) throws {
        var sites = permissions(account)
        if on == (sites[host] != nil) { return }
        sites[host] = on ? Permission(salt: UUID()) : nil
        if !on {
            let ids = Set(saved(host: host, account: account).map(\.id))
            try insights.forget(account, ids: ids)
            try workflows.forget(account, ids: ids)
        }
        try persist(sites, account: account)
        history = history.filter { $0.account != account || $0.host != host }
        cancelChecks { $0.account == account && $0.recipe.page.host == host }
        observation?.cancel()
    }

    func clear(_ account: String) throws {
        observation?.cancel()
        cancelChecks { $0.account == account }
        try resetWorkflows(account)
        try persist([:], account: account)
        history.removeAll { $0.account == account }
    }

    static func eligible(_ url: URL) -> Bool {
        guard LearnedList.permitted(url, from: url), url.fragment == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        // Never infer commands from free-text searches, pagination or offsets.
        return !(parts.queryItems ?? []).contains { ["q","search","query","offset","page","limit"].contains($0.name.lowercased()) }
    }

    private static func name(_ list: LearnedList.Candidate, page: URL) -> String {
        let parts = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let path = page.lastPathComponent.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let heading = list.heading.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = ["","summary","name","title","subject","item","status","actions"]
        var label = generic.contains(heading.lowercased()) ? path : heading
        if label.isEmpty { label = page.host ?? "Saved list" }
        if ["blog","news","posts","articles","updates","feed"].contains(label.lowercased()),
           let domain = page.host?.split(separator: ".").first(where: { $0 != "www" }) {
            label = String(domain) + " " + label.lowercased()
        }
        for key in ["status","state","view","label","category"] {
            if let value = parts.first(where: { $0.name.lowercased() == key })?.value,
               value.range(of: #"^[A-Za-z][A-Za-z _-]{0,19}$"#, options: .regularExpression) != nil,
               !label.localizedCaseInsensitiveContains(value) {
                label = value.lowercased() + " " + label
                break
            }
        }
        if parts.contains(where: { ["user_filter","author"].contains($0.name.lowercased()) }) {
            label += " by author"
        } else if parts.contains(where: { $0.name.lowercased() == "assignee" }) {
            label += " by assignee"
        }
        label = label.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: " — ", with: " ")
        if label.isEmpty { label = page.host ?? "Saved list" }
        if BitbucketReads.matches(label) || ["learn","learned","teach","watch","recall","keep","settings","unkeep","mods","ask"].contains(label.lowercased()) || label.hasPrefix(":") {
            label = "List · " + label
        }
        return String((label.prefix(1).uppercased() + label.dropFirst()).prefix(50))
    }

    static func evidence(_ rows: [LearnedList.Row]) -> String {
        digest(rows.map { $0.url.absoluteString }.sorted().joined(separator: "\n"))
    }

    func suggestions(_ account: String, now: Date = Date()) -> [Suggestion] {
        cancelChecks { now.timeIntervalSince($0.recorded) > 1800 }
        let busy = Set(queue.map { $0.0.id }).union(checks.keys)
        return pending.filter { !busy.contains($0.id) && $0.account == account && enabled($0.recipe.page.host ?? "", account: account) }
    }

    func record(from start: URL, page: URL, lists: [LearnedList.Candidate], account: String,
                store: WKWebsiteDataStore? = nil, now: Date = Date()) throws {
        if let store, !store.isPersistent { return }
        guard let host = page.host, start.host == host, Self.eligible(start), Self.eligible(page), start != page,
              var permission = permissions(account)[host] else { return }
        let choices = lists.filter { $0.rows.count >= 2 }
        guard let primary = choices.max(by: { $0.rows.count < $1.rows.count }),
              choices.filter({ $0.rows.count == primary.rows.count }).count == 1 else {
            note(.skipped, "Skipped this view", choices.isEmpty ? "Bowser needs at least two linked items." :
                    "Two lists have the same number of links. Use Learn to choose one.", host: host, account: account)
            return
        }
        let route = LearnedList.route(primary.rows)
        let key = Self.digest([permission.salt.uuidString, page.absoluteString, primary.key, route].joined(separator: "\n"))
        guard !permission.ignored.contains(key), !library.lists(account).contains(where: { $0.page == page && $0.kind == primary.kind && $0.heading == primary.heading }) else { return }
        permission.visits = permission.visits.filter { now.timeIntervalSince($0.value) < 14 * 86400 }
        let prior = permission.visits[key]
        if let prior, now.timeIntervalSince(prior) < 3 { return }
        permission.visits[key] = now
        if permission.visits.count > 64, let oldest = permission.visits.min(by: { $0.value < $1.value }) {
            permission.visits[oldest.key] = nil
        }
        var sites = permissions(account)
        sites[host] = permission
        try persist(sites, account: account)
        guard prior != nil else {
            let title = Self.name(primary, page: page).replacingOccurrences(of: #" by (author|assignee)$"#, with: "", options: .regularExpression)
            note(.noticed, title, "Found \(primary.rows.count) links. A repeat visit within 14 days triggers verification.",
                 host: host, account: account, key: key)
            return
        }
        cancelChecks { $0.account == account && $0.fingerprint == key }
        let id = UUID()
        var recipe = LearnedList(id: id, name: Self.name(primary, page: page), page: page, kind: primary.kind,
                                 heading: primary.heading, route: route, verified: now)
        let saved = library.lists(account) + pending.filter { $0.account == account }.map(\.recipe)
        let base = recipe.name
        var index = 1
        while saved.contains(where: { $0.matches(recipe.name) || recipe.matches($0.name) }) {
            index += 1
            recipe.name = String(base.prefix(44)) + " (\(index))"
        }
        let item = Suggestion(id: id, account: account, fingerprint: key, recipe: recipe,
                              evidence: Self.evidence(primary.rows), recorded: now)
        pending.insert(item, at: 0)
        if pending.count > 24, let oldest = pending.last { cancelChecks { $0.id == oldest.id } }
        guard let store else { return }
        queue.append((item, store))
        startChecks()
    }

    // A new gesture can cancel observation without interrupting a check.
    // Bound the number of hidden WebKit pages across all profiles.
    private func startChecks() {
        while checks.count < 2, !queue.isEmpty {
            let (item, store) = queue.removeFirst()
            checks[item.id] = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.checks[item.id] = nil
                    self.startChecks()
                }
                do {
                    try Task.checkCancellation()
                    self.note(.checking, item.recipe.name, "Comparing links with a fresh copy in this profile.",
                              host: item.recipe.page.host ?? "", account: item.account, key: item.fingerprint)
                    let region = try await self.read(item.recipe, store)
                    try Task.checkCancellation()
                    self.checks[item.id] = nil
                    _ = try self.accept(item, account: item.account, rows: region.rows,
                                        filters: region.filters, operation: region.operation, automatic: true)
                } catch {
                    guard !Task.isCancelled else { return }
                    let reason = (error as? ListLibrary.Failure) == .mismatch
                        ? "The links changed between loads." : "Couldn’t verify a fresh copy."
                    self.note(.retry, item.recipe.name, reason + " Revisit the list to retry.",
                              host: item.recipe.page.host ?? "", account: item.account, key: item.fingerprint)
                }
            }
        }
    }

    func forget(_ recipe: LearnedList, account: String) throws {
        if let host = recipe.page.host, let permission = permissions(account)[host] {
            let key = Self.digest([permission.salt.uuidString, recipe.page.absoluteString,
                                   recipe.kind + "|" + recipe.heading, recipe.route].joined(separator: "\n"))
            try ignore(key, host: host, account: account)
        }
        try insights.forget(account, ids: [recipe.id])
        try workflows.forget(account, ids: [recipe.id])
        try library.replace(library.lists(account).filter { $0.id != recipe.id }, for: account)
        if library === ListLibrary.shared {
            Task { await LocalRanking.shared.forget(account, kind: .list, ids: [recipe.id.uuidString]) }
        }
    }

    func dismiss(_ item: Suggestion) throws {
        guard let host = item.recipe.page.host else { return }
        try ignore(item.fingerprint, host: host, account: item.account)
    }

    private func ignore(_ key: String, host: String, account: String) throws {
        var sites = permissions(account)
        guard var permission = sites[host] else { return }
        permission.ignored = Array((permission.ignored + [key]).suffix(64))
        permission.visits[key] = nil
        sites[host] = permission
        try persist(sites, account: account)
        cancelChecks { $0.account == account && $0.fingerprint == key }
        history.removeAll { $0.account == account && $0.fingerprint == key }
    }

    func accept(_ item: Suggestion, account: String, rows: [LearnedList.Row], filters: [String: String]? = nil, operation: ListOperation? = nil, automatic: Bool = false) throws -> LearnedList {
        guard let active = suggestions(account).first(where: { $0.id == item.id }),
              rows.count >= 2, Self.evidence(rows) == active.evidence else { throw ListLibrary.Failure.mismatch }
        var recipe = active.recipe
        recipe.filters = filters
        recipe.operation = operation
        recipe.verified = Date()
        guard !library.lists(account).contains(where: {
            $0.page == recipe.page && $0.kind == recipe.kind && $0.heading == recipe.heading
        }) else { throw ListLibrary.Failure.mismatch }
        recipe.runs = automatic ? 0 : 1
        recipe.automatic = automatic
        if automatic, let person = filters?["author"] ?? filters?["user_filter"] ?? filters?["assignee"] {
            let named = recipe.name.replacingOccurrences(of: #" by (author|assignee)$"#, with: "", options: .regularExpression)
                + (filters?["assignee"] == nil ? " by " : " assigned to ") + person
            if named.count <= 50, !library.lists(account).contains(where: { $0.matches(named) }) {
                recipe.name = named
            }
        }
        try library.save(recipe, account: account)
        cancelChecks { $0.id == item.id }
        let count = filters?.count ?? 0
        let learned = count == 0 ? "" : (count == 1 ? " Learned one filter." : " Learned \(count) filters.")
        let origin = operation?.direct != nil ? " links verified for direct reads." : operation == nil ? " links matched." : " links matched a JSON response."
        note(.saved, recipe.name, "\(rows.count)" + origin + learned,
             host: recipe.page.host ?? "", account: account, key: item.fingerprint)
        return recipe
    }

    func use(_ item: Suggestion, profile: Profile, store: WKWebsiteDataStore) async -> [CommandPaletteState.Live] {
        let account = profile.siteAccount
        guard store.isPersistent, suggestions(account).contains(where: { $0.id == item.id }) else { return [] }
        do {
            let region = try await item.recipe.renderedRegion(store)
            let rows = region.rows
            try Task.checkCancellation()
            let recipe = try accept(item, account: account, rows: rows, filters: region.filters, operation: region.operation)
            return ListLibrary.liveRows(rows, recipe: recipe, profile: profile)
        } catch {
            return [.init("Couldn’t verify this suggestion", "Open the list again to refresh it", "Source",
                          .source(item.recipe.page.absoluteString))]
        }
    }
}

extension ListSuggestions {
    // Only a user gesture in the foreground web view can start a sample.
    // No observers or timers are installed in pages.
    func gesture(_ event: NSEvent) {
        guard SiteAppConfiguration.current == nil,
              event.type == .leftMouseDown || (event.type == .keyDown && [36,76].contains(event.keyCode)),
              event.modifierFlags.intersection([.command,.option,.control]).isEmpty,
              let window = event.window, foreground(window),
              let owner = window.windowController as? BrowserWindowController,
              let tab = owner.activeTab, tab.usesPersistentDataStore, !tab.isHistoryPage,
              let start = tab.webView.url, let host = start.host,
              enabled(host, account: owner.profile.siteAccount), Self.eligible(start) else { return }
        let target: NSView?
        if event.type == .keyDown { target = window.firstResponder as? NSView }
        else { target = window.contentView?.hitTest(event.locationInWindow) }
        guard let target, target === tab.webView || target.isDescendant(of: tab.webView) else { return }
        schedule(tab, owner: owner, from: start)
    }

    func schedule(_ tab: EngineView, owner: BrowserWindowController, from start: URL) {
        let account = owner.profile.siteAccount
        observation?.cancel()
        observation = Task { [weak owner, weak tab] in
            for delay in [900, 950, 1600, 2500] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let owner, let tab, let window = owner.window, self.foreground(window),
                      owner.activeTab === tab, owner.profile.siteAccount == account,
                      tab.usesPersistentDataStore, !tab.isHistoryPage, !tab.isSleeping,
                      let page = tab.webView.url, page.host == start.host, Self.eligible(page),
                      self.enabled(page.host ?? "", account: account) else { return }
                guard page != start, !tab.webView.isLoading, tab.inspectionUnavailableReason == nil else { continue }
                guard let snapshot = try? await LearnedList.inspect(tab.webView) else { continue }
                if snapshot.lists.isEmpty && delay != 2500 { continue }
                guard !Task.isCancelled, page == tab.webView.url, owner.activeTab === tab,
                      self.foreground(window) else { return }
                guard owner.profile.siteAccount == account, owner.activeTab?.profileId == owner.profile.id else { return }
                try? self.record(from: start, page: page, lists: snapshot.lists, account: account,
                                 store: tab.webView.configuration.websiteDataStore)
                return
            }
        }
    }

    func toggle(_ owner: BrowserWindowController) {
        let profile = owner.profile
        guard let tab = owner.activeTab, tab.usesPersistentDataStore,
              let page = tab.webView.url, let host = page.host else { return }
        let on = enabled(host, account: profile.siteAccount)
        guard on || Self.eligible(page) else { return }
        let alert = NSAlert()
        alert.messageText = on ? "Stop auto-learning on \(host)?" : "Auto-learn commands on \(host)?"
        alert.informativeText = on
            ? "Forget this site’s suggestion history in \(profile.name). Saved commands stay in Learned lists."
            : "When you revisit a list within 14 days, Bowser checks a fresh copy using your \(profile.name) session. Bowser compares visible items with same-site JSON reads. It saves the page, filters and verified JSON read addresses and field names locally. ⌘K can refresh these lists directly using this profile’s session. Bowser remembers which learned lists you run together on enabled sites for 14 days to suggest workflows. It also stores local item fingerprints and usage times to highlight changes and suggest your next command. Reset these in Learning Activity."
        alert.addButton(withTitle: on ? "Stop and forget" : "Allow on this site")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                try set(!on, host: host, account: profile.siteAccount)
                if !on && owner.learningHost == nil { owner.toggleLearning() }
            }
            catch { NSAlert(error: error).runModal() }
        }
    }

    func manage(_ profile: Profile) {
        let account = profile.siteAccount
        let sites = permissions(account).keys.sorted()
        let items = suggestions(account)
        let alert = NSAlert()
        alert.messageText = "Suggestions · " + profile.name
        guard !sites.isEmpty else {
            alert.informativeText = "Open an HTTPS list page and choose Auto-learn in ⌘K to allow suggestions for that site."
            alert.runModal()
            return
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 410, height: 28), pullsDown: false)
        for item in items { picker.addItem(withTitle: "Dismiss · " + item.recipe.name) }
        for site in sites { picker.addItem(withTitle: "Stop learning · " + site) }
        alert.informativeText = "Dismiss a suggestion or stop learning on a site. Saved commands stay in Learned lists."
        alert.accessoryView = picker
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Apply")
        if alert.runModal() == .alertSecondButtonReturn {
            let index = picker.indexOfSelectedItem
            do {
                if items.indices.contains(index) { try dismiss(items[index]) }
                else { try set(false, host: sites[index - items.count], account: account) }
            } catch { NSAlert(error: error).runModal() }
        }
    }
}
