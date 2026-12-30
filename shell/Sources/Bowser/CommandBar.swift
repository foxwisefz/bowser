import AppKit
import BowserSurfaceKit

@MainActor final class CommandBar: NSObject {
    enum Invocation {
        case commands, location, newTab(EngineView)
    }
    static let shared = CommandBar()
    typealias TabCandidate = CommandPaletteState.TabCandidate
    typealias Result = CommandPaletteState.Result
    static func suggestions(query: String, tabs: [TabCandidate], profile: String, active: UInt64?) -> [Result] {
        PaletteSuggestions.suggestions(query: query, tabs: tabs, profile: profile, active: active)
    }
    var results: [Result] { state.results }
    private let state = CommandPaletteState()
    private var context: BrowserScreenContext?
    private var panel: CommandBarPanel?
    private weak var target: BrowserWindowController?
    private weak var destinationTab: EngineView?
    private weak var blankTabPrompt: EngineView?
    private var targetURL = ""
    private var previewedList: (recipe: LearnedList, check: ListInsights.Check?, host: String?)?
    private var briefingSources = [ListBriefing.Source]()
    private var prediction: ListInsights.Prediction?
    private var intentLists = [LearnedList]()
    private var offered: (account: String, query: String, first: String)?
    private func dismissOffer() {
        guard let offer = offered else { return }
        offered = nil
        Task {
            await LocalRanking.shared.record(offer.account, kind: .list, query: offer.query,
                                             first: offer.first, chosen: nil)
        }
    }
    private var intentTask: Task<Void, Never>?
    private var variants = [ListVariant]()
    private var historyQuery: String?
    private var historyTask: Task<Void, Never>?
    private var recommendationsTask: Task<Void, Never>?
    private var recommendationsReady = false
    private var preparing = false

    func prepareWhenIdle(for owner: BrowserWindowController) {
        guard panel == nil, !preparing, SiteAppConfiguration.current == nil else { return }
        preparing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak owner] in
            guard let self else { return }
            self.preparing = false
            guard self.panel == nil, owner?.window?.isVisible == true else { return }
            let hidden = self.ensurePanel()
            hidden.contentView?.layoutSubtreeIfNeeded()
            self.state.focus()
        }
    }

    private func prepareRecommendations(_ controller: BrowserWindowController) {
        guard !recommendationsReady else { return }
        recommendationsReady = true
        let source = controller.activeTab
        state.suggestedCommand = !state.opensInCurrentTab && source?.usesPersistentDataStore == true &&
            BitbucketReads.service.accepts(source?.webView.url, host: BitbucketReads.service.website) ? "prs" : nil
        if !state.opensInCurrentTab, source?.usesPersistentDataStore == true {
            let suggestions = ListSuggestions.shared.suggestions(controller.profile.siteAccount)
            if let flow = ListSuggestions.shared.routines(controller.profile.siteAccount).first(where: {
                $0.first.page.host == source?.webView.url?.host || $0.second.page.host == source?.webView.url?.host
            }) { state.suggestedCommand = flow.id }
            let local = suggestions.first { $0.recipe.page.host == source?.webView.url?.host }
            if let item = local ?? suggestions.first { state.suggestedCommand = item.command }
            prediction = ListSuggestions.shared.prediction(controller.profile.siteAccount,
                host: source?.webView.url?.host, window: controller.resourceID)
            briefingSources = ListSuggestions.shared.briefing(controller.profile.siteAccount,
                host: source?.webView.url?.host, predicted: prediction?.list.id)
            if briefingSources.count > 1, state.suggestedCommand == nil { state.suggestedCommand = "briefing" }
            if let prediction { state.suggestedCommand = prediction.command }
        }
        if !state.opensInCurrentTab, ListLearning.shared.teaching(source) { state.suggestedCommand = "learn" }
    }

    func show(for controller: BrowserWindowController, invocation: Invocation = .commands) {
        guard SiteAppConfiguration.current == nil, controller.window != nil else { return }
        previewedList = nil
        prediction = nil
        briefingSources = []
        let panel = ensurePanel()
        target = controller
        panel.browserOwner = controller
        let source: EngineView?
        blankTabPrompt = nil
        switch invocation {
        case .commands:
            source = controller.activeTab
            destinationTab = nil
            state.query = ""
        case .location:
            source = controller.activeTab
            destinationTab = source
            let location = source?.currentURLString ?? ""
            state.query = location == "about:blank" ? "" : location
        case .newTab(let tab):
            if tab.currentURLString == nil || tab.currentURLString == "about:blank" {
                blankTabPrompt = tab
            }
            source = tab
            destinationTab = tab
            state.query = ""
        }
        targetURL = source?.currentURLString ?? ""
        state.modScope.reset(url: targetURL, faviconPath: source?.faviconPath)
        state.opensInCurrentTab = destinationTab != nil
        state.scope = .all
        state.selected = 0
        state.results = []
        state.profile = controller.profile.id; state.active = source?.webviewId
        historyQuery = nil
        state.liveResults = nil
        state.suggestedCommand = nil
        recommendationsReady = false
        recommendationsTask?.cancel()
        intentTask?.cancel()
        intentLists = []
        variants = []
        state.siteResults = []
        state.historyResults = []
        state.historyLoading = false
        state.historyMessage = nil
        historyTask?.cancel()
        state.placeholder = state.opensInCurrentTab ? "Search or enter an address" : "Search, go somewhere, or ask a question"
        state.refresh()
        panel.makeKeyAndOrderFront(nil)
        state.focus()
        guard !state.opensInCurrentTab, source?.usesPersistentDataStore == true else { return }
        recommendationsTask = Task { [weak self, weak controller, weak source] in
            // Let AppKit paint and take input before consulting learned lists.
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            guard let self, !self.recommendationsReady, let controller, self.target === controller,
                  self.isVisible, controller.activeTab === source, self.state.profile == controller.profile.id,
                  self.state.query.isEmpty, self.state.scope == .all, self.state.liveResults == nil else { return }
            self.prepareRecommendations(controller)
            if self.state.suggestedCommand != nil { self.state.refresh() }
        }
    }
    var isVisible: Bool { panel?.isVisible == true }

    var isKey: Bool { panel?.isKeyWindow == true }

    // Intercept before WebKit and the File menu can target the underlying page.
    func handleCloseShortcut(_ event: NSEvent) -> Bool {
        guard isKey, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        _ = panel?.performKeyEquivalent(with: event)
        return true
    }

    private func closeTab(_ id: UInt64) {
        guard isVisible, let target, let host = BrowserWindowController.host(of: id),
              host.profile.id == target.profile.id, host.profile.id == state.profile,
              let tab = host.tabs.first(where: { $0.webviewId == id }), !tab.isKept,
              state.results.contains(where: { $0.tab?.id == id }) else { return }
        host.closeTab(tab)
    }

    // Wait for the actual removal. WebKit can veto a close and coordinated
    // tabs may be removed on a later turn by the backend.
    func tabRemoved(_ id: UInt64, from host: BrowserWindowController) {
        guard isVisible, let target, host.profile.id == state.profile else { return }
        if host === target && host.tabs.isEmpty { hide(); return }
        if state.active == id {
            let successor = target.activeTab
            state.active = successor?.webviewId
            targetURL = successor?.currentURLString ?? ""
            state.modScope.reset(url: targetURL, faviconPath: successor?.faviconPath)
            if state.opensInCurrentTab { destinationTab = successor }
            blankTabPrompt = nil
        }
        state.refresh()
    }

    /// Send the second physical shortcut straight to WebKit, bypassing Bowser's
    /// local event monitor and menu equivalents. Sites decide whether to handle it.
    @discardableResult
    func handShortcutToPage(_ event: NSEvent, for controller: BrowserWindowController) -> Bool {
        guard isVisible, target === controller, let window = controller.window,
              let page = controller.activeTab?.webView else { return false }
        hide()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(page)
        guard let forwarded = NSEvent.keyEvent(with: event.type, location: .zero,
            modifierFlags: event.modifierFlags, timestamp: event.timestamp,
            windowNumber: window.windowNumber, context: nil,
            characters: event.characters ?? "k", charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "k",
            isARepeat: false, keyCode: event.keyCode) else { return true }
        page.keyDown(with: forwarded)
        return true
    }

    /// A restored or externally navigated blank tab no longer needs the
    /// initial prompt. Never dismiss a command search or a draft in progress.
    func pageCommitted(in tab: EngineView) {
        guard blankTabPrompt === tab else { return }
        blankTabPrompt = nil
        guard isVisible, let target, target.activeTab === tab, let window = target.window,
              state.query.isEmpty, state.scope == .all, state.selected == 0, state.liveResults == nil else { return }
        if let editor = panel?.firstResponder as? NSTextView,
           editor.hasMarkedText() || !editor.string.isEmpty { return }
        let returnFocus = panel?.isKeyWindow == true
        hide()
        if returnFocus { window.makeKey() }
        window.makeFirstResponder(tab.webView)
    }

    func hide() {
        blankTabPrompt = nil
        recommendationsTask?.cancel()
        dismissOffer()
        intentTask?.cancel()
        historyTask?.cancel()
        state.modScope.freeze()
        panel?.orderOut(nil)
    }
    func receiveScope(id: String, choice: String) {
        state.modScope.receive(id: id, choice: choice)
    }
    private func ensurePanel() -> CommandBarPanel {
        if let panel { return panel }
        let panel = CommandBarPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 94),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating; panel.backgroundColor = .clear; panel.isOpaque = false
        panel.hasShadow = true; panel.isReleasedWhenClosed = false
        panel.onDismiss = { [weak self] in self?.hide() }
        state.dismiss = { [weak self] in self?.hide() }
        state.closeTab = { [weak self] id in self?.closeTab(id) }
        state.choose = { [weak self] in self?.choose($0) }
        state.searchHistory = { [weak self] query in self?.searchHistory(query) }
        state.command = { [weak self] text in
            if text == "passwords", let owner = self?.target { BrowserSignIn.show(owner); return }
            if text == "print", let owner = self?.target { owner.activeTab?.printPage(); return }
            if let owner = self?.target, owner.activeTab?.usesPersistentDataStore == true {
                if text == "briefing", let self, self.state.profile == owner.profile.id {
                    if self.briefingSources.isEmpty {
                        if owner.learningHost == nil { owner.toggleLearning() }
                    } else {
                        self.runBriefing(self.briefingSources, owner: owner)
                    }
                    return
                }
                if let recipe = ListLibrary.shared.lists(owner.profile.siteAccount).first(where: { "watch-list-" + $0.id.uuidString == text }) {
                    WatchCenter.shared.watchList(recipe, profile: owner.profile)
                    return
                }
                if let self, let prediction = self.prediction, text == "mute-" + prediction.command,
                   self.state.profile == owner.profile.id, self.state.suggestedCommand == prediction.command {
                    do {
                        try ListSuggestions.shared.mute(prediction.list, account: owner.profile.siteAccount)
                        self.briefingSources.removeAll { $0.id == prediction.list.id }
                        self.prediction = nil
                        self.state.suggestedCommand = nil
                        self.state.refresh()
                    } catch { NSAlert(error: error).runModal() }
                    return
                }
                if text.hasPrefix("workflow-") {
                    self?.runWorkflow(text, owner: owner)
                    return
                }
                if text == "learning" { owner.toggleLearning(); return }
                if text == "auto-learn" { ListSuggestions.shared.toggle(owner); return }
                if text == "suggestions" { ListSuggestions.shared.manage(owner.profile); return }
                if text.hasPrefix("suggest-") {
                    if let item = ListSuggestions.shared.suggestions(owner.profile.siteAccount).first(where: { $0.command == text }) {
                        self?.verify(item, owner: owner)
                    }
                    return
                }
            }
            if let owner = self?.target, ["learn","teach","learned","stop-learning"].contains(text) {
                ListLearning.shared.command(text, owner: owner)
                return
            }
            if let owner = self?.target, text.hasPrefix("list-"),
               let recipe = ListLibrary.shared.lists(owner.profile.siteAccount).first(where: { "list-" + $0.id.uuidString == text }) {
                self?.runList(recipe, owner: owner)
                return
            }
            if text == "prs" || text == "bitbucket", let owner = self?.target {
                self?.showPRs(owner)
                return
            }
            if text == "recall", let owner = self?.target {
                (NSApp.delegate as? AppDelegate)?.showRecall(in: owner)
                return
            }
            if text == "watch", let owner = self?.target {
                WatchCenter.shared.show(profile: owner.profile, suggested: owner.activeTab?.currentURLString)
                return
            }
            if ["keep", "unkeep"].contains(text) {
                guard let id = self?.state.active, let owner = self?.target,
                      let tab = owner.tabs.first(where: { $0.webviewId == id }) else { return }
                tab.setKept(text == "keep")
                SurfaceManager.shared.pulseDock()
                return
            }
            if text == "saved", let owner = self?.target, owner.activeTab?.usesPersistentDataStore == true {
                self?.hide()
                SavedLibrary.show(owner.profile)
                return
            }
            if text == "history", let owner = self?.target {
                (NSApp.delegate as? AppDelegate)?.openHistory(forProfile: owner.profile.id)
                return
            }
            let requestText = text == "ask-page" ? "ask " + (self?.state.query ?? "") : text
            if let request = PaletteRequest(command: requestText) {
                if request.kind == "task" {
                    guard let id = self?.state.active, let owner = BrowserWindowController.host(of: id) else { return }
                    if owner.activeTab?.webviewId != id { owner.activateTab(id: id) }
                    guard owner.activeTab?.webviewId == id else { return }
                    owner.showAsk(draft: request.draft, start: request.start)
                    return
                }
                let workspace = ModSmithWindow.shared
                workspace.model.targetWebview = self?.state.active
                workspace.model.targetURL = self?.targetURL ?? ""
                workspace.show(captureTarget: false)
                workspace.model.prepareNewDraft(request.draft,
                    scope: self?.state.modScope.selected ?? "site", start: request.start)
                return
            }
            ChromeSurface.emit(["op": "event", "event": "omnibar_command", "text": text,
                "profile": self?.target?.profile.id ?? "default", "webview": self?.target?.activeTab?.webviewId ?? 0])
        }
        state.modScope.request = { id, text, host in
            BrainBridge.shared.send(["op": "event", "event": "modsmith_scope", "request_id": id, "text": text, "host": host])
        }
        state.commands = { [weak self] in
            guard let owner = self?.target else { return [:] }
            if let self, self.state.scope == .all, self.state.query.isEmpty {
                var home = ["ask": "Ask about this page — ⌘J", "history": "History — Search pages and posts"]
                if owner.activeTab?.usesPersistentDataStore == true { home["saved"] = SavedLibrary.command }
                guard self.recommendationsReady, owner.activeTab?.usesPersistentDataStore == true else { return home }
                let account = owner.profile.siteAccount
                if !self.briefingSources.isEmpty { home["briefing"] = ListBriefing.label(self.briefingSources) }
                if let next = self.prediction {
                    home[next.command] = next.list.name + " — " + next.reason
                } else if let key = self.state.suggestedCommand {
                    if key == "learn" { home[key] = "Learn this list" }
                    else if key == "prs" { home[key] = "Open pull requests — Bitbucket" }
                    else if let flow = ListSuggestions.shared.routines(account).first(where: { $0.id == key }) {
                        home[key] = flow.title + " — " + flow.sources
                    } else if let item = ListSuggestions.shared.suggestions(account).first(where: { $0.command == key }) {
                        home[key] = item.recipe.name + " — Verify and save"
                    }
                }
                return home
            }
            var commands = ChromeSurface.commands(for: owner.profile.id)
            if owner.activeTab?.usesPersistentDataStore == true { commands["saved"] = SavedLibrary.command }
            commands["history"] = "History — Search pages and posts you saw"
            commands["passwords"] = "Passwords & Passkeys — 1Password and AutoFill settings"
            commands["print"] = "Print page… — ⌘P"
            if owner.activeTab?.usesPersistentDataStore == true {
                let account = owner.profile.siteAccount
                if let page = owner.activeTab?.webView.url, let host = page.host, ListSuggestions.eligible(page) {
                    let enabled = ListSuggestions.shared.enabled(host, account: account)
                    commands["auto-learn"] = (enabled ? "Stop auto-learning" : "Auto-learn") + " — " + host
                }
                commands["learning"] = "Learning — " + (owner.learningHost == nil ? "Learn lists and manage workflows" : "Close Learning Activity")
                commands["suggestions"] = "Suggestions — Manage automatic list learning"
                if self?.state.opensInCurrentTab == false {
                    if let sources = self?.briefingSources, !sources.isEmpty {
                        commands["briefing"] = ListBriefing.label(sources)
                    } else if let query = self?.state.query, PaletteSuggestions.isBriefing(query) {
                        commands["briefing"] = "Set up a briefing — Open Learning Activity to enable Auto-learn on a list"
                    }
                    for flow in ListSuggestions.shared.routines(account) {
                        commands[flow.id] = flow.title + " — Workflow · " + flow.sources
                    }
                }
                for item in ListSuggestions.shared.suggestions(account) {
                    commands[item.command] = item.recipe.name + " — " + (item.recipe.page.host ?? "") + " · Verify and save"
                }
                let teaching = ListLearning.shared.teaching(owner.activeTab)
                commands["learn"] = teaching ? "Learn — Verify this filtered list" : "Learn — Turn this list into a command"
                commands["learned"] = "Learned lists — Manage saved commands"
                if teaching { commands["stop-learning"] = "Stop learning — Discard this demonstration" }
                else { commands["teach"] = "Teach Bowser — Demonstrate a list filter" }
                for recipe in ListLibrary.shared.lists(owner.profile.siteAccount) {
                    if !recipe.needsReview, WatchSource.validated(recipe.page.absoluteString) != nil {
                        commands["watch-list-" + recipe.id.uuidString] = "Watch " + recipe.name + " — Notify me of changes"
                    }
                    commands["list-" + recipe.id.uuidString] = recipe.name + " — " + (recipe.page.host ?? "")
                }
                if let prediction = self?.prediction, self?.state.query.isEmpty == true,
                   self?.state.suggestedCommand == prediction.command, commands[prediction.command] != nil {
                    commands[prediction.command] = prediction.list.name + " — " + prediction.reason + " · " + (prediction.list.page.host ?? "")
                }
                commands["prs"] = "Show my open PRs — Bitbucket"
                commands["bitbucket"] = "Bitbucket — Show my open PRs"
            }
            if SiteAppConfiguration.current == nil { commands["recall"] = "Recall — Find posts you scrolled past" }
            if SiteAppConfiguration.current == nil { commands["watch"] = "Watch — Track a launch, website or X account" }
            if let id = self?.state.active, let tab = owner.tabs.first(where: { $0.webviewId == id }) {
                if tab.isKept {
                    commands["unkeep"] = "Unkeep Tab — Allow navigation and closing"
                } else {
                    commands["keep"] = "Keep Tab — Pin this page to prevent navigation and closing"
                }
            }
            return commands
        }
        state.tabs = { [weak self] in
            guard let owner = self?.target else { return [] }
            let windows = [owner] + BrowserWindowController.all.filter { $0 !== owner && $0.profile.id == owner.profile.id }
            let quick = self?.state.scope == .all && self?.state.query.isEmpty == true
            var result = [TabCandidate]()
            for window in windows {
                let tabs = Dictionary(uniqueKeysWithValues: window.tabs.map { ($0.webviewId, $0) })
                let recent = window.focusedTabIDs.compactMap { tabs[$0] }
                let seen = Set(window.focusedTabIDs)
                for tab in recent + window.tabs.filter({ !seen.contains($0.webviewId) }) {
                    result.append(TabCandidate(id: tab.webviewId, title: tab.currentTitle, url: tab.currentURLString ?? "",
                                               profile: window.profile.id, favicon: tab.faviconPath))
                    if quick && result.count == 7 { return result }
                }
            }
            return result
        }
        state.resize = { [weak panel] height in
            guard let panel, let window = panel.browserOwner?.window else { return }
            panel.fit(to: window, height: height)
        }
        let context = BrowserScreenContext(kind: "palette", model: state)
        self.context = context; BrowserScreenContext.contexts[context.id] = context
        let slot = NativeModuleSlot(fallback: CommandPaletteRenderer(state: state), kind: .surfaces)
        slot.setSnapshot(try! JSONSerialization.data(withJSONObject: ["screen": context.id]))
        panel.contentView = slot
        self.panel = panel
        return panel
    }
  func choose(_ result: Result) {
    guard let target else { return hide() }
    if let live = result.live {
      guard state.liveResults?.contains(live) == true, state.profile == target.profile.id else { return }
      switch live.action {
      case .variant(let index):
        guard let key = historyQuery else { return }
        if intentLists.indices.contains(index) {
            let recipe = intentLists[index]
            guard ListLibrary.shared.lists(target.profile.siteAccount).contains(where: { $0.id == recipe.id && !$0.needsReview }) else { return hide() }
            let choice = offered
            offered = nil
            loadSaved(recipe, owner: target, key: key, choice: choice)
            state.refresh()
            return
        }
        guard variants.indices.contains(index) else { return }
        loadVariant(variants[index], owner: target, key: key)
        state.refresh()
      case .learning:
        hide()
        if target.learningHost == nil { target.toggleLearning() }
      case .saved:
        guard target.activeTab?.usesPersistentDataStore == true,
              let phrase = PaletteSuggestions.savedText(state.query) else { return hide() }
        hide()
        SavedLibrary.show(target.profile, query: phrase)
      case .savedPost(let url):
        guard target.activeTab?.usesPersistentDataStore == true else { return hide() }
        hide()
        SavedLibrary.library(target.profile).open(url)
      case .watch:
        hide()
        WatchCenter.shared.show(profile: target.profile, suggested: nil)
      case .waiting: return
      case .open(let url), .repository(let url), .item(let url), .source(let url):
        if case .item = live.action, let preview = previewedList, target.activeTab?.usesPersistentDataStore == true {
            ListSuggestions.shared.remember(preview.check, list: preview.recipe, account: target.profile.siteAccount,
                                            host: preview.host, train: true)
            ListSuggestions.shared.completed(preview.recipe, account: target.profile.siteAccount, window: target.resourceID)
            previewedList = nil
        }
        hide()
        if let tab = target.tabs.first(where: { $0.currentURLString == url && !$0.isKept }) {
            target.activate(tab)
        } else { target.openTab().load(urlString: url) }
      }
      return
    }
    if let tab = result.tab {
      guard let controller = BrowserWindowController.host(of: tab.id),
        controller.profile.id == target.profile.id
      else {
        state.refresh()
        return
      }
      hide()
      controller.activateTab(id: tab.id)
      controller.window?.makeKeyAndOrderFront(nil)
    } else {
      hide()
      guard BrowserWindowController.all.contains(where: { $0 === target }) else { return }
      if result.history == nil && result.query.lowercased().hasPrefix("recall:") {
        (NSApp.delegate as? AppDelegate)?.showRecall(in: target, query: String(result.query.dropFirst(7)).trimmingCharacters(in: .whitespaces))
        return
      }
      if let item = result.history, target.activeTab?.usesPersistentDataStore == true {
        HistoryController.shared.recordChoice(item, query: state.query, results: state.historyResults)
      }
      let url = result.history?.url ?? BrowserWindowController.normalize(result.query)
      if let destinationTab, target.tabs.contains(where: { $0 === destinationTab }) {
        if target.activeTab !== destinationTab { target.activate(destinationTab) }
        destinationTab.load(urlString: url, fromAddressField: result.history == nil)
      } else {
        target.openTab().load(urlString: url, fromAddressField: result.history == nil)
      }
    }
  }

    private func verify(_ item: ListSuggestions.Suggestion, owner: BrowserWindowController) {
        guard let source = owner.activeTab, source.usesPersistentDataStore else { return }
        let profile = owner.profile
        let store = source.webView.configuration.websiteDataStore
        show(for: owner)
        state.query = item.recipe.name
        let key = profile.id + "\n" + state.scope.rawValue + "\n" + state.query
        historyQuery = key
        state.liveResults = [.init("Verifying " + state.query + "…", item.recipe.page.host ?? "", "Suggested", .waiting)]
        state.refresh()
        state.focus()
        historyTask = Task { [weak self] in
            let rows = await ListSuggestions.shared.use(item, profile: profile, store: store)
            guard !Task.isCancelled, let self, self.historyQuery == key, self.target?.profile.siteAccount == item.account else { return }
            self.state.liveResults = rows
            self.state.refresh()
        }
    }

    func tryLearningQuery(_ query: String, owner: BrowserWindowController) {
        show(for: owner)
        state.query = query
        state.refresh()
        state.focus()
    }

    private func showPRs(_ owner: BrowserWindowController) {
        show(for: owner)
        state.query = "Show my open PRs"
        state.refresh()
        state.focus()
    }

    private func loadPRs(_ profile: Profile, key: String) {
        guard let source = target?.activeTab, source.profileId == profile.id else { return }
        let store = source.webView.configuration.websiteDataStore
        let dashboard = BitbucketReads.dashboardURL(targetURL)
        state.liveResults = [.init("Checking open PRs…", "Bitbucket · " + profile.name, "Live", .waiting)]
        historyTask = Task { [weak self] in
            let results = await BitbucketReads.results(profile, store: store, dashboard: dashboard)
            guard !Task.isCancelled, let self, self.historyQuery == key else { return }
            self.state.liveResults = results
            self.state.refresh()
        }
    }

    private func loadVariant(_ variant: ListVariant, owner: BrowserWindowController, key: String) {
        let profile = owner.profile
        guard let source = owner.activeTab, source.usesPersistentDataStore, source.profileId == profile.id else { return }
        let store = source.webView.configuration.websiteDataStore
        historyTask?.cancel()
        state.liveResults = [.init("Checking " + variant.summary + "…", variant.scope, "Live", .waiting)]
        historyTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            @MainActor func valid() -> Bool {
                let saved = ListLibrary.shared.lists(profile.siteAccount).filter { !$0.needsReview }
                guard !Task.isCancelled, let self, self.historyQuery == key else { return false }
                guard self.target?.profile.siteAccount == profile.siteAccount, self.target?.activeTab === source,
                      source.usesPersistentDataStore, variant.examples.isSubset(of: Set(saved.map(\.id))) else {
                    self.hide()
                    return false
                }
                return true
            }
            guard valid() else { return }
            let rows = await variant.results(profile: profile, store: store)
            guard !Task.isCancelled, valid(), let self else { return }
            self.state.liveResults = rows
            self.state.refresh()
        }
    }

    private func loadReviews(_ lists: [LearnedList], owner: BrowserWindowController, key: String) {
        guard let tab = owner.activeTab else { return }
        let account = owner.profile.siteAccount
        let store = tab.webView.configuration.websiteDataStore
        state.liveResults = [.init("Checking review requests…", owner.profile.name, "Live", .waiting)]
        historyTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            var results = [CommandPaletteState.Live]()
            var sources = [CommandPaletteState.Live]()
            var seen = Set<URL>()
            for list in lists {
                guard !Task.isCancelled, self?.historyQuery == key, self?.target?.activeTab === tab,
                      self?.target?.profile.siteAccount == account,
                      ListLibrary.shared.lists(account).contains(where: { $0.id == list.id }) else { return }
                let region = try? await list.liveRegion(store)
                guard !Task.isCancelled else { return }
                let requested = region?.rows.filter { $0.needsReview == true } ?? []
                for row in requested where seen.insert(row.url).inserted {
                    results.append(.init(row.title, list.name, "Review", .item(row.url.absoluteString)))
                }
                let title = region == nil ? "Couldn’t verify " + list.name :
                    (requested.isEmpty ? "No reviews requested in " : "Open ") + list.name
                sources.append(.init(title, list.page.host ?? "", "Source", .source(list.page.absoluteString)))
            }
            guard let self, self.historyQuery == key, self.target?.profile.siteAccount == account,
                  self.target?.activeTab === tab else { return }
            self.state.liveResults = results + sources
            self.state.refresh()
        }
    }

    func runList(_ recipe: LearnedList, owner: BrowserWindowController) {
        guard owner.activeTab?.usesPersistentDataStore == true,
              ListLibrary.shared.lists(owner.profile.siteAccount).contains(where: { $0.id == recipe.id && $0.page == recipe.page }) else { return }
        show(for: owner)
        state.query = recipe.name
        let key = owner.profile.id + "\n" + state.scope.rawValue + "\n" + state.query
        historyQuery = key
        loadSaved(recipe, owner: owner, key: key, explicit: true)
        state.refresh()
        state.focus()
    }

    func runBriefing(_ sources: [ListBriefing.Source], owner: BrowserWindowController) {
        let profile = owner.profile
        let account = profile.siteAccount
        let learner = ListSuggestions.shared
        guard let tab = owner.activeTab, tab.profileId == profile.id, tab.usesPersistentDataStore else { return }
        guard learner.canBrief(sources, account: account) else {
            if owner.learningHost == nil { owner.toggleLearning() }
            return
        }
        let store = tab.webView.configuration.websiteDataStore
        guard store.isPersistent, store.identifier == profile.dataStore.identifier else { return }
        show(for: owner)
        state.query = "Catch me up"
        let key = profile.id + "\n" + state.scope.rawValue + "\n" + state.query
        historyQuery = key
        state.liveResults = [.init("Preparing briefing…", profile.name, "Briefing", .waiting)]
        state.refresh()
        state.focus()
        historyTask = Task { [weak self] in
            guard let self else { return }
            let report = await ListBriefing.run(sources, account: account, learner: learner, authorized: {
                self.historyQuery == key && self.target === owner && owner.profile.siteAccount == account &&
                    owner.activeTab === tab && tab.usesPersistentDataStore &&
                    tab.webView.configuration.websiteDataStore === store && learner.canBrief(sources, account: account)
            }, progress: { number, list in
                self.state.liveResults = [.init("Checking " + list.name + "…", list.page.host ?? "",
                                                "\(number) of \(sources.count)", .waiting)]
                self.state.refresh()
            }, read: { try await ListBriefing.read($0, profile: profile) })
            guard !Task.isCancelled, self.historyQuery == key else { return }
            guard let report else { self.hide(); return }
            for (list, check) in report.checks {
                learner.remember(check, list: list, account: account, host: nil, train: false)
            }
            learner.objectWillChange.send()
            self.state.liveResults = report.results
            self.state.refresh()
        }
    }

    func runWorkflow(_ id: String, owner: BrowserWindowController) {
        let profile = owner.profile
        let account = profile.siteAccount
        let learner = ListSuggestions.shared
        guard let source = owner.activeTab, source.usesPersistentDataStore, source.profileId == profile.id,
              let flow = learner.routines(account).first(where: { $0.id == id }) else { return }
        let store = source.webView.configuration.websiteDataStore
        show(for: owner)
        state.query = flow.title
        let key = profile.id + "\n" + state.scope.rawValue + "\n" + state.query
        historyQuery = key
        state.liveResults = [.init("Refreshing both lists…", flow.sources, "Workflow", .waiting)]
        state.refresh()
        state.focus()
        learner.completed(nil, account: account, window: owner.resourceID)
        historyTask = Task { [weak self] in
            guard let self else { return }
            @MainActor func active() -> Bool {
                self.target === owner && owner.profile.siteAccount == account && owner.activeTab === source &&
                    source.usesPersistentDataStore && source.webView.configuration.websiteDataStore === store
            }
            var checks = [(LearnedList, ListInsights.Check)]()
            let rows = await ListWorkflows.run(flow, authorized: {
                active() && self.historyQuery == key && learner.routines(account).contains(where: { $0.id == id })
            }, read: { list in
                guard ListLibrary.shared.lists(account).contains(list) else { return [] }
                let started = Date()
                var check: ListInsights.Check?
                let results = await ListLibrary.shared.results(list, profile: profile, store: store) { items in
                    check = learner.compare(items, list: list, account: account, started: started)
                }
                if let check { checks.append((list, check)) }
                return check?.display(results) ?? results
            })
            guard !Task.isCancelled, self.historyQuery == key else { return }
            guard active(), let rows else { self.hide(); return }
            if rows.contains(where: { if case .item = $0.action { return true }; return false }) {
                for (list, check) in checks {
                    learner.remember(check, list: list, account: account, host: nil, train: false)
                }
                learner.objectWillChange.send()
            }
            self.state.liveResults = rows
            self.state.refresh()
        }
    }

    private func loadSaved(_ recipe: LearnedList, owner: BrowserWindowController, key: String,
                           choice: (account: String, query: String, first: String)? = nil, explicit: Bool = false) {
        let profile = owner.profile
        guard let source = owner.activeTab, source.profileId == profile.id, source.usesPersistentDataStore else { return }
        let store = source.webView.configuration.websiteDataStore
        historyTask?.cancel()
        state.liveResults = [.init("Refreshing " + recipe.name + "…", recipe.page.host ?? "", "Live", .waiting)]
        historyTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard self?.historyQuery == key, self?.target?.activeTab === source,
                  self?.target?.profile.siteAccount == profile.siteAccount else { return }
            let started = Date(), host = source.webView.url?.host
            var check: ListInsights.Check?
            let rows = await ListLibrary.shared.results(recipe, profile: profile, store: store) { items in
                check = ListSuggestions.shared.compare(items, list: recipe, account: profile.siteAccount, started: started)
            }
            guard !Task.isCancelled, let self, self.historyQuery == key, self.target?.activeTab === source,
                  self.target?.profile.siteAccount == profile.siteAccount else { return }
            let success = rows.contains { if case .item = $0.action { return true }; return false }
            if let choice, choice.account == profile.siteAccount {
                await LocalRanking.shared.record(choice.account, kind: .list, query: choice.query,
                                                 first: choice.first, chosen: recipe.id.uuidString, verified: success)
                guard !Task.isCancelled, self.historyQuery == key else { return }
            }
            guard self.target?.activeTab === source, self.target?.profile.siteAccount == profile.siteAccount else { return }
            if explicit || choice != nil {
                ListSuggestions.shared.remember(check, list: recipe, account: profile.siteAccount, host: host, train: true)
                ListSuggestions.shared.completed(success ? recipe : nil, account: profile.siteAccount, window: owner.resourceID)
            } else if success {
                self.previewedList = (recipe, check, host)
            }
            self.state.liveResults = check?.display(rows) ?? rows
            self.state.refresh()
        }
    }

    private func suggestLists(_ query: String, owner: BrowserWindowController, key: String) {
        let account = owner.profile.siteAccount
        guard ListIntent.accepts(query), let source = owner.activeTab, source.usesPersistentDataStore,
              !ListLibrary.shared.lists(account).isEmpty else { return }
        intentTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let found = await ListIntent.resolve(query, lists: ListLibrary.shared.lists(account), account: account)
            guard !Task.isCancelled, let self, self.historyQuery == key, self.target?.activeTab === source,
                  self.target?.profile.siteAccount == account, self.state.liveResults == nil else { return }
            let valid = Set(ListLibrary.shared.lists(account).filter { !$0.needsReview }.map(\.id))
            self.intentLists = found.filter { valid.contains($0.id) }
            guard let first = self.intentLists.first else { return }
            self.offered = (account, query, first.id.uuidString)
            self.state.liveResults = self.intentLists.enumerated().map { index, list in
                .init(list.name, (list.page.host ?? "") + " · " + owner.profile.name, "Learned", .variant(index))
            }
            self.state.refresh()
        }
    }

    static func savedResults(in library: SavedLibrary, for phrase: String) async -> [CommandPaletteState.Live] {
        let result = try? await library.results(for: phrase)
        let rows: [CommandPaletteState.Live] = (result?.hits ?? []).prefix(5).map { hit in
            let post = hit.record
            let text = post.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return .init(text.isEmpty ? "Media post" : String(text.prefix(160)),
                         post.title + " · " + post.appearance, "Saved", .savedPost(post.url))
        }
        let label = result == nil ? "Search unavailable" : rows.isEmpty ? "No matches in Saved" : "Show all in Saved"
        return rows + [.init(label, phrase, "Library", .saved)]
    }

    private func searchSaved(_ phrase: String, owner: BrowserWindowController, key: String) {
        guard let tab = owner.activeTab, tab.usesPersistentDataStore else {
            state.liveResults = [.init("Saved is private to your profile", "Open Saved in a regular tab.", "Saved", .waiting)]
            return
        }
        let library = SavedLibrary.library(owner.profile)
        let action = CommandPaletteState.Live("Saved", "Search X likes and bookmarks · Try saved: topic", "Library", .saved)
        guard !phrase.isEmpty, library.connection != nil else {
            state.liveResults = [action]
            return
        }
        // The query is for the local archive. Even while typing or if search
        // fails, Return must never send it to a search engine.
        state.liveResults = [.init("Search Saved", phrase, "Library", .saved)]
        let account = library.account
        historyTask = Task { [weak self, weak tab] in
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            let rows = await Self.savedResults(in: library, for: phrase)
            guard !Task.isCancelled, let self, self.historyQuery == key,
                  self.target?.activeTab === tab, tab?.usesPersistentDataStore == true,
                  self.target?.profile.id == library.profile.id, library.account == account else { return }
            self.state.liveResults = rows
            self.state.refresh()
        }
    }

    private func searchHistory(_ query: String) {
        let scope = state.scope
        let key = state.profile + "\n" + scope.rawValue + "\n" + query
        guard historyQuery != key else { return }
        dismissOffer()
        previewedList = nil
        historyQuery = key
        historyTask?.cancel()
        intentTask?.cancel()
        intentLists = []
        variants = []
        state.siteResults = []
        state.historyResults = []
        state.historyMessage = nil
        state.historyLoading = false
        state.liveResults = nil
        if scope == .all && (query.isEmpty || query.hasPrefix(":") && !BitbucketReads.matches(query)) { return }
        if scope == .all, let owner = target,
           !state.opensInCurrentTab || query.lowercased().hasPrefix("saved:"),
           let phrase = PaletteSuggestions.savedText(query) {
            searchSaved(phrase, owner: owner, key: key)
            return
        }
        if scope == .all && !state.opensInCurrentTab && PaletteSuggestions.asksAboutPage(query) { return }
        let recall = state.opensInCurrentTab ? nil : PaletteSuggestions.recallText(query)
        let historyText = recall.map { "recall: " + $0 } ?? query
        if let owner = target, !state.opensInCurrentTab, (scope == .commands || PaletteSuggestions.isBriefing(query)) {
            prepareRecommendations(owner)
        }
        if scope == .all, !state.opensInCurrentTab, target?.activeTab?.usesPersistentDataStore == true,
           PaletteSuggestions.isBriefing(query) { return }
        if scope == .all, !state.opensInCurrentTab, let owner = target, owner.activeTab?.usesPersistentDataStore == true,
           let changes = WatchCenter.shared.recentChanges(query, profile: owner.profile) {
            state.liveResults = changes
            return
        }
        if scope == .all, !state.opensInCurrentTab, ListOperation.reviewQuery(query),
           let owner = target, owner.activeTab?.usesPersistentDataStore == true {
            let sources = ListOperation.reviewSources(ListLibrary.shared.lists(owner.profile.siteAccount))
            if sources.isEmpty {
                state.liveResults = [.init("No verified review list yet", "Learn a PR list that reports your review requests.", "Learn", .learning)]
            } else {
                loadReviews(sources, owner: owner, key: key)
            }
            return
        }
        if scope == .all, !state.opensInCurrentTab, BitbucketReads.matches(query),
           let owner = target, owner.activeTab?.usesPersistentDataStore == true {
            loadPRs(owner.profile, key: key)
            return
        }
        if scope == .all, recall == nil, !state.opensInCurrentTab, !query.hasPrefix(":"), let owner = target,
           let source = owner.activeTab, source.usesPersistentDataStore,
           let recipe = ListLibrary.shared.lists(owner.profile.siteAccount).first(where: { $0.matches(query) }) {
            loadSaved(recipe, owner: owner, key: key)
            return
        }
        if scope == .all, recall == nil, !state.opensInCurrentTab, !query.hasPrefix(":"), let owner = target,
           owner.activeTab?.usesPersistentDataStore == true {
            variants = ListVariant.resolve(query, lists: ListLibrary.shared.lists(owner.profile.siteAccount))
            if variants.count == 1 {
                loadVariant(variants[0], owner: owner, key: key)
                return
            }
            if !variants.isEmpty {
                state.liveResults = variants.enumerated().map { index, variant in
                    .init(variant.summary, variant.scope, "Choose", .variant(index))
                }
                return
            }
        }
        if scope == .all, !state.opensInCurrentTab, let owner = target { suggestLists(query, owner: owner, key: key) }
        guard scope == .history || (scope == .all && query.count >= 2 && !query.hasPrefix(":")) else { return }
        let profile = state.profile
        let personalize = target?.activeTab?.usesPersistentDataStore == true
        state.historyLoading = true
        historyTask = Task { [weak self] in
            if scope == .all && recall == nil {
                let sites = await HistoryController.shared.sites(profile: profile, query: query)
                guard !Task.isCancelled, self?.historyQuery == key else { return }
                if !sites.isEmpty {
                    self?.state.siteResults = sites
                    self?.state.refresh()
                }
            }
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            let found = await HistoryController.shared.search(profile: profile, query: historyText, personalize: personalize) { matches in
                guard !Task.isCancelled, self.historyQuery == key, !matches.isEmpty else { return }
                self.state.historyResults = matches
                self.state.refresh()
            }
            guard !Task.isCancelled, self.historyQuery == key else { return }
            self.state.historyLoading = false
            self.state.historyResults = found
            if scope == .history && found.isEmpty && query.isEmpty {
                self.state.historyMessage = "No saved pages in this profile"
            }
            self.state.refresh()
        }
    }

}
private final class CommandBarPanel: NSPanel, BrowserOwnedPanel {
  weak var browserOwner: BrowserWindowController?
  var onDismiss: (() -> Void)?
  override var canBecomeKey: Bool { true }
  func fit(to owner: NSWindow, height: CGFloat) {
    let screen = owner.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? owner.frame
    let area = screen.insetBy(dx: 8, dy: 8)
    let width = min(640, area.width, max(320, owner.frame.width - 32))
    let height = min(height, area.height)
    let x = min(max(area.minX, owner.frame.midX - width / 2), area.maxX - width)
    let top = min(area.maxY, owner.frame.maxY - min(90, owner.frame.height * 0.14))
    let next = NSRect(x: x, y: max(area.minY, top - height), width: width, height: height)
    if frame != next { setFrame(next, display: false) }
  }
  override func resignKey() {
    super.resignKey()
    onDismiss?()
  }
}
