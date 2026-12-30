import AppKit
import SwiftUI
import BowserSurfaceKit

struct PaletteRequest {
    let draft: String
    let kind: String
    let start: Bool

    init?(command: String) {
        let parts = command.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let name = parts.first, ["ask", "task", "new-task", "do", "do+", "new-mod"].contains(name) else { return nil }
        draft = parts.count == 2 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        kind = ["ask", "task", "new-task"].contains(name) ? "task" : "mod"
        start = !name.hasPrefix("new-") && !draft.isEmpty
    }
}

@MainActor enum PaletteSuggestions {
    typealias TabCandidate = CommandPaletteState.TabCandidate
    typealias Result = CommandPaletteState.Result
    private struct SearchEntry {
        let tab: TabCandidate
        let title: String
        let url: String
        let text: String
        let host: String
    }
    // Keep only the latest snapshot. Keystrokes reuse normalized strings;
    // changed titles, URLs, profiles, ordering or locale rebuild the index.
    private static var indexedTabs: [TabCandidate] = []
    private static var indexedLocale: Locale?
    private static var index: [SearchEntry] = []

    static func suggestions(query: String, tabs: [TabCandidate], profile: String, active: UInt64?, tabsOnly: Bool = false) -> [Result] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.hasPrefix(":") else { return [] }
        if query.isEmpty {
            let locked = SurfaceServices.shared.keptTabs
            return tabs.lazy.filter { $0.profile == profile && ($0.id != active || locked.contains($0.id)) }
                .prefix(tabsOnly ? tabs.count : 6).map { Result(tab: $0, query: "") }
        }
        let locale = Locale.current
        if indexedLocale != locale || indexedTabs != tabs {
            index = tabs.map { tab in
                let title = tab.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
                let url = tab.url.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
                let host = URL(string: url)?.host ?? ""
                return SearchEntry(tab: tab, title: title, url: url, text: title + " " + url,
                                   host: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
            }
            indexedTabs = tabs
            indexedLocale = locale
        }
        let needle = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        let tokens = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        // Scores have only three values. Preserve tab order within each score
        // and retain only the visible result limit instead of sorting all tabs.
        let limit = tabsOnly ? tabs.count : (query.isEmpty ? 6 : 5)
        let locked = SurfaceServices.shared.keptTabs
        var buckets = [[TabCandidate]](repeating: [], count: 3)
        var manual: [Result] = []
        for entry in index where entry.tab.profile == profile && (!query.isEmpty || entry.tab.id != active || locked.contains(entry.tab.id)) {
            guard tokens.allSatisfy({ entry.text.contains($0) }) else { continue }
            // Keep recent order on an empty palette. During a search, a lock
            // must never displace a switchable match or the typed destination.
            if !query.isEmpty && locked.contains(entry.tab.id) {
                if manual.count < limit { manual.append(Result(tab: entry.tab, query: query)) }
                continue
            }
            let score = query.isEmpty ? 0 : entry.title == needle || entry.url == needle ? 0
                : (entry.title.hasPrefix(needle) || entry.host.hasPrefix(needle) ? 1 : 2)
            if buckets[score].count < limit { buckets[score].append(entry.tab) }
        }
        var results = buckets.joined().prefix(limit).map { Result(tab: $0, query: query) }
        if !tabsOnly && !query.isEmpty { results.append(Result(tab: nil, query: query)) }
        results.append(contentsOf: manual)
        return results
    }
    static func isBriefing(_ query: String) -> Bool {
        ["briefing", "my briefing", "morning briefing", "catch me up", "what needs my attention",
         "what changed", "what changed since my last check"].contains(
            query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)))
    }
    static func results(query: String, tabs: [TabCandidate], profile: String, active: UInt64?, commands: [String: String]) -> [Result] {
        let model = CommandPaletteState()
        model.profile = profile
        model.active = active
        model.tabs = { tabs }
        return ranked(model, query: query.trimmingCharacters(in: .whitespacesAndNewlines), commands: commands)
    }

    static func recallText(_ query: String) -> String? {
        let text = query.lowercased()
        if text.hasPrefix("recall:") { return String(query.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        for prefix in ["that tweet about ", "that post about ", "where did i see that tweet about ",
                       "find that post about ", "that email about "] where text.hasPrefix(prefix) {
            return String(query.dropFirst(prefix.count))
        }
        return nil
    }

    static func asksAboutPage(_ query: String) -> Bool {
        let text = query.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return ["summarize this", "summarise this", "summarize this page", "summarize this article",
                "explain this page", "what is this page about"].contains(text)
    }

    /// Each provider supplies destinations. Rank once, retaining provider
    /// order on ties and collapsing aliases that point to the same tab.
    static func ranked(_ model: CommandPaletteState, query: String, commands: [String: String]) -> [Result] {
        let live = (model.liveResults ?? []).map { Result(live: $0, query: query) }
        if model.liveResults != nil && (live.isEmpty || live.contains(where: {
            if case .variant = $0.live?.action { return false }; return true
        })) { return live }
        switch model.scope {
        case .tabs: return suggestions(query: query, tabs: model.tabs(), profile: model.profile, active: model.active, tabsOnly: true)
        case .history: return model.historyResults.map { Result(history: $0, query: query) }
        case .commands: return actions(query: query, commands: commands, showAll: true)
        case .all: break
        }
        if query.hasPrefix(":") { return actions(query: query, commands: commands) }
        let address = model.opensInCurrentTab
        if !address, let phrase = recallText(query) {
            return model.historyResults.map { Result(history: $0, query: query) } +
                [Result(tab: nil, query: "recall: " + phrase)]
        }
        let tabs = model.tabs()
        let matches = suggestions(query: query, tabs: tabs, profile: model.profile, active: model.active)
        if query.isEmpty {
            guard !address else { return matches }
            var names = [model.suggestedCommand, "briefing"].compactMap { $0 }
            names += ["ask", "history"]
            var seen = Set<String>()
            let home = names.filter { commands[$0] != nil && seen.insert($0).inserted }.prefix(2)
            return home.map { Result(tab: nil, query: ":" + $0) } + matches
        }
        var candidates = [(Result, Int)]()
        func offer(_ result: Result, _ score: Int) { candidates.append((result, score)) }
        let exact = keepAction(query, commands: commands) ?? query.lowercased()
        if !address {
            for item in live { offer(item, 105) }
            for item in actions(query: query, commands: commands) {
                offer(item, item.query.lowercased() == ":" + exact ? 110 : 20)
            }
            if isBriefing(query), commands["briefing"] != nil { offer(Result(tab: nil, query: ":briefing"), 110) }
            if asksAboutPage(query) { offer(Result(tab: nil, query: ":ask-page"), 110) }
            for (name, label) in commands {
                if name.hasPrefix("suggest-"), label.components(separatedBy: " — ").first?.lowercased() == exact {
                    offer(Result(tab: nil, query: ":" + name), 110)
                } else if name.hasPrefix("workflow-"), ["workflow","workflows"].contains(exact) {
                    offer(Result(tab: nil, query: ":" + name), 110)
                }
            }
        }
        for site in model.siteResults {
            let aliases = tabs.filter { $0.profile == model.profile && $0.id != model.active &&
                ($0.url.hasPrefix(site.url) || $0.url + "/" == site.url) }
            var found = false
            for tab in aliases {
                let match = Result(tab: tab, query: query)
                if match.isLockedTab { offer(match, 10) }
                else if !found { offer(match, 100); found = true }
            }
            if !found { offer(Result(history: site, query: query), 80) }
        }
        for item in matches {
            if item.tab != nil { offer(item, item.isLockedTab ? 10 : 90) }
            else { offer(item, address || query.contains(".") ? 75 : 40) }
        }
        let hosts = Set(model.siteResults.compactMap { URL(string: $0.url)?.host })
        let urls = Set(matches.compactMap { $0.tab?.url })
        for hit in model.historyResults.lazy.filter({
            !urls.contains($0.url) && !hosts.contains(URL(string: $0.url)?.host ?? "")
        }).prefix(3) { offer(Result(history: hit, query: query), 60) }
        var seen = Set<String>()
        return candidates.sorted { $0.1 > $1.1 }.compactMap { seen.insert($0.0.destination).inserted ? $0.0 : nil }
    }

    static func savedText(_ query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower == "saved" || lower == "bookmarks" { return "" }
        guard lower.hasPrefix("saved:") || lower.hasPrefix("saved ") else { return nil }
        return String(text.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func keepAction(_ text: String, commands: [String: String]) -> String? {
        let explicit = text.hasPrefix(":")
        let name = (explicit ? String(text.dropFirst()) : text).lowercased()
        switch name {
        case "keep", "keep tab", "pin", "pin tab":
            if commands["keep"] != nil { return "keep" }
            if !explicit && commands["unkeep"] != nil { return "unkeep" }
        case "unkeep", "unkeep tab", "unpin", "unpin tab", "allow tab to close":
            if commands["unkeep"] != nil { return "unkeep" }
        default: break
        }
        return nil
    }

    static func actions(query: String, commands: [String: String], showAll: Bool = false) -> [Result] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let action = keepAction(text, commands: commands) {
            return [Result(tab: nil, query: ":" + action)]
        }
        if text.hasPrefix(":"), text.contains(where: \.isWhitespace) { return [] }
        let needle = (text.hasPrefix(":") ? String(text.dropFirst()) : text).lowercased()
        var commands = commandLabels(commands)
        if needle.isEmpty {
            // Keep exact legacy shortcuts searchable without listing every alias.
            if commands["learning"] != nil {
                for key in ["learn", "teach", "learned", "suggestions", "auto-learn", "stop-learning"] {
                    commands.removeValue(forKey: key)
                }
            }
            if commands["history"] != nil { commands.removeValue(forKey: "recall") }
            if commands["prs"] != nil { commands.removeValue(forKey: "bitbucket") }
            commands = commands.filter { !$0.key.hasPrefix("watch-list-") && !$0.key.hasPrefix("suggest-") }
        }
        if needle != "do+" { commands.removeValue(forKey: "do+") }
        if showAll || text == ":" {
            let words = needle.split(whereSeparator: \.isWhitespace)
            return commands.keys.sorted().filter { name in
                let haystack = name + " " + (commands[name] ?? "")
                return words.allSatisfy { haystack.localizedStandardContains(String($0)) }
            }.sorted { $0.lowercased() == needle && $1.lowercased() != needle }
                .map { Result(tab: nil, query: ":" + $0) }
        }
        return commands.keys.sorted { ($0 == needle ? 0 : 1, $0) < ($1 == needle ? 0 : 1, $1) }.filter { name in
            if needle.isEmpty { return ["settings", "mods"].contains(name) }
            return name.lowercased().hasPrefix(needle) || (!text.hasPrefix(":") && (commands[name] ?? "").localizedCaseInsensitiveContains(needle))
        }.prefix(5).map { Result(tab: nil, query: ":" + $0) }
    }

    static func commandLabels(_ commands: [String: String]) -> [String: String] {
        commands.merging(["ask": "Ask Bowser…", "do": "Create a mod…", "do+": "Create a mod…"]) { _, builtIn in builtIn }
    }
}

@MainActor final class CommandPaletteRenderer: NSVisualEffectView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, BrowserScreenActivating {
    typealias Result = CommandPaletteState.Result
    let model: CommandPaletteState
    private let field = NSTextField()
    private let searchIcon = NSImageView()
    private let dismissButton = NSButton()
    private let table = NSTableView()
    private let createMod = NSButton(title: "Create a mod…", target: nil, action: nil)
    private let runTask = NSButton(title: "Ask Bowser…", target: nil, action: nil)
    private let filters = NSSegmentedControl(labels: CommandPaletteState.Scope.allCases.map(\.rawValue),
        trackingMode: .selectOne, target: nil, action: nil)
    private let filterHint = NSTextField(labelWithString: "⇥  Change filter")
    private let empty = NSTextField(labelWithString: "")
    private var commandLabels: [String: String] = [:]
    private var listTop: NSLayoutConstraint!
    private let footer = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let rule = NSBox()
    private var scopeCards: NSHostingView<ModScopeCards>?
    private var sections = [Int: String]()
    private var results: [Result] = []
    private var userSelected = false
    private var refreshing = false
    private var inputHeight: NSLayoutConstraint!
    private var footerTrailing: NSLayoutConstraint!
    private static let rowHeight: CGFloat = 56

    init(state: CommandPaletteState) {
        self.model = state
        super.init(frame: .zero)
        material = .popover
        self.state = .active
        blendingMode = .behindWindow
        maskImage = Self.roundedMask(radius: 20)
        autoresizingMask = [.width, .height]

        filters.segmentStyle = .rounded
        filters.controlSize = .regular
        filters.target = self
        filters.action = #selector(filterClicked)
        filters.setAccessibilityLabel("Filter command bar results")
        filters.setAccessibilityIdentifier("palette-scope")
        filters.toolTip = "Tab for next filter, Shift-Tab for previous filter"
        filterHint.font = .systemFont(ofSize: 11, weight: .medium)
        filterHint.textColor = .secondaryLabelColor
        filterHint.setAccessibilityElement(false)
        empty.font = .systemFont(ofSize: 13, weight: .medium)
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        empty.lineBreakMode = .byTruncatingTail
        searchIcon.contentTintColor = .secondaryLabelColor
        searchIcon.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        searchIcon.setAccessibilityElement(false)
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 19)
        field.setAccessibilityHelp("Use the arrow keys to select a result and Return to open it. Escape closes the command bar.")
        field.delegate = self
        field.target = self
        field.action = #selector(submitted)

        dismissButton.title = ""
        dismissButton.isBordered = false
        dismissButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        dismissButton.contentTintColor = .secondaryLabelColor
        dismissButton.target = self
        dismissButton.action = #selector(dismissClicked)
        dismissButton.toolTip = "Dismiss (Esc)"
        dismissButton.setAccessibilityLabel("Dismiss command bar")

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result")))
        table.headerView = nil
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(resultClicked)
        table.setAccessibilityLabel("Search results")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        footer.font = .systemFont(ofSize: 11, weight: .medium)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (button, symbol, action, identifier) in [
            (createMod, "sparkles", #selector(createModClicked), "palette-create-mod"),
            (runTask, "bubble.left", #selector(runTaskClicked), "palette-run-task")
        ] {
            button.bezelStyle = .push
            button.controlSize = .regular
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(identifier)
            button.setAccessibilityLabel(button.title)
        }
        createMod.toolTip = "Build a reusable mod from this request"
        runTask.toolTip = "Ask about this page (⌘J)"
        rule.boxType = .separator
        let headerRule = NSBox()
        headerRule.boxType = .separator
        for view: NSView in [field, searchIcon, dismissButton, scroll, footer, createMod, runTask, rule, headerRule, filters, filterHint, empty] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        listTop = scroll.topAnchor.constraint(equalTo: headerRule.bottomAnchor, constant: 7)
        inputHeight = field.heightAnchor.constraint(equalToConstant: 26)
        footerTrailing = footer.trailingAnchor.constraint(lessThanOrEqualTo: runTask.leadingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            searchIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            searchIcon.widthAnchor.constraint(equalToConstant: 22),
            searchIcon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -8),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 17),
            inputHeight,
            dismissButton.widthAnchor.constraint(equalToConstant: 26),
            dismissButton.heightAnchor.constraint(equalToConstant: 26),
            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            dismissButton.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            headerRule.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 15),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            filters.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            filters.topAnchor.constraint(equalTo: headerRule.bottomAnchor, constant: 10),
            filters.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            filterHint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            filterHint.centerYAnchor.constraint(equalTo: filters.centerYAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            listTop,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: rule.topAnchor, constant: -6),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -44),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            createMod.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            createMod.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            runTask.trailingAnchor.constraint(equalTo: createMod.leadingAnchor, constant: -10),
            runTask.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerTrailing,
            footer.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -15)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(state:)") }
    private func mountScopeCards() {
        let cards = NSHostingView(rootView: ModScopeCards(choice: model.modScope, compact: true, onChoose: { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.field)
            self.updateFooter()
        }))
        scopeCards = cards
        cards.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cards)

        NSLayoutConstraint.activate([
            cards.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            cards.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            cards.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 24),
            cards.heightAnchor.constraint(equalToConstant: 100),
        ])
    }

    func activateScreen() {
        model.refresh = { [weak self] in self?.refresh() }
        model.focus = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.field)
            self.field.currentEditor()?.selectAll(nil)
        }
        refresh()
    }
    private func refresh() {
        if field.stringValue != model.query { field.stringValue = model.query }
        field.placeholderString = model.placeholder
        updateMode()
    }
    private func hide() { model.dismiss() }
    @objc private func dismissClicked() { hide() }
    private func choose(_ result: Result) {
        if result.live != nil { model.choose(result); return }
        if result.tab == nil, result.query.hasPrefix(":") {
            hide(); model.command(String(result.query.dropFirst()))
        } else { model.choose(result) }
    }
  @objc private func submitted() {
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if results.indices.contains(table.selectedRow) {
      choose(results[table.selectedRow])
      return
    }
    guard model.scope == .all, text != ":" else { return }
    guard !text.isEmpty else { return hide() }

    hide()
    if text.hasPrefix(":") { model.command(String(text.dropFirst())) }
    else { model.choose(Result(tab: nil, query: text)) }
  }

  func controlTextDidChange(_ obj: Notification) {
    cancelClose()
    model.selected = 0
    model.results = []
    if let prompt = modPrompt { model.modScope.update(prompt) } else { model.modScope.cancel() }
    updateMode()
  }
  private var request: PaletteRequest? {
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.hasPrefix(":") else { return nil }
    return PaletteRequest(command: String(text.dropFirst()))
  }
  private var modPrompt: String? { request.flatMap { $0.kind == "mod" ? $0.draft : nil } }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard !textView.hasMarkedText() else { return false }
    if showsFilters && (selector == #selector(NSResponder.insertTab(_:)) || selector == #selector(NSResponder.insertBacktab(_:))) {
      let scopes = CommandPaletteState.Scope.allCases
      let offset = selector == #selector(NSResponder.insertTab(_:)) ? 1 : -1
      changeScope(scopes[(filters.selectedSegment + offset + scopes.count) % scopes.count])
      return true
    }
    if selector == #selector(NSResponder.cancelOperation(_:)) {
      hide()
      return true
    }
    if selector == #selector(NSResponder.moveDown(_:))
      || selector == #selector(NSResponder.moveUp(_:))
    {
      guard request == nil else { return false }
      guard !results.isEmpty else { return true }
      userSelected = true
      let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
      let start = table.selectedRow < 0 && delta < 0 ? 0 : table.selectedRow
      let index = (start + delta + results.count) % results.count
      table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      table.scrollRowToVisible(index)
      model.selected = index
      return true
    }
    return false
  }

  private func updateMode() {
    model.query = field.stringValue
    field.setAccessibilityLabel(model.placeholder)
    let symbol: String
    if request?.kind == "task" { symbol = "bubble.left" }
    else if modPrompt != nil { symbol = "sparkles" }
    else { symbol = model.opensInCurrentTab ? "globe" : "magnifyingglass" }
    searchIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    refreshResults()
  }

    private func predictionCommand(_ result: Result?) -> String? {
        guard model.query.isEmpty, model.scope == .all, let name = model.suggestedCommand,
              name.hasPrefix("list-"), result?.query == ":" + name else { return nil }
        return name
    }

    // AppKit may consume the key-up of a Command equivalent. Check the
    // physical chord for the duration of this gesture only.
    var closeKeysDown: (UInt16) -> Bool = { code in
        let flags = CGEventSource.flagsState(.combinedSessionState)
        return flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]) == .maskCommand
            && CGEventSource.keyState(.combinedSessionState, key: code)
    }
    private var closeTask: Task<Void, Never>?
    private weak var closingRow: CommandResultRow?

    private func cancelClose() {
        guard closeTask != nil else { return }
        closeTask?.cancel()
        closeTask = nil
        closingRow?.closeProgress = 0
        closingRow = nil
        updateFooter()
    }

    private func beginClose(keyCode: UInt16) {
        cancelClose()
        let index = table.selectedRow
        guard results.indices.contains(index), let tab = results[index].tab, !results[index].isLockedTab,
              window?.isKeyWindow == true else { return }
        let start = ProcessInfo.processInfo.systemUptime
        closeTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.window?.isKeyWindow == true, self.closeKeysDown(keyCode),
                      self.table.selectedRow == index, self.results.indices.contains(index),
                      self.results[index].tab?.id == tab.id, !self.results[index].isLockedTab,
                      let row = self.table.rowView(atRow: index, makeIfNecessary: true) as? CommandResultRow,
                      !row.visibleRect.isEmpty else {
                    self.cancelClose()
                    return
                }
                if self.closingRow !== row {
                    self.closingRow?.closeProgress = 0
                    self.closingRow = row
                }
                let fraction = (ProcessInfo.processInfo.systemUptime - start) / 0.65
                if fraction >= 1 {
                    self.cancelClose()
                    self.model.closeTab(tab.id)
                    return
                }
                row.closeProgress = fraction
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
        updateFooter()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            // Never pass a repeat or a non-tab selection through to the window behind us.
            if !event.isARepeat, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                beginClose(keyCode: event.keyCode)
            }
            return true
        }
        if modifiers == .option, [36, 76].contains(event.keyCode), results.indices.contains(table.selectedRow),
           let name = predictionCommand(results[table.selectedRow]) {
            model.command("mute-" + name)
            return true
        }
        if modifiers == .command, [36, 76].contains(event.keyCode), model.liveResults != nil, !results.contains(where: { $0.live == nil }) {
            if let repo = results.first(where: { switch $0.live?.action { case .repository, .source, .saved: return true; default: return false } }) {
                model.choose(repo)
            }
            return true
        }
        if modifiers == .command, [36, 76].contains(event.keyCode), showsFilters, model.scope == .all,
           let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(),
           let direct = results.first(where: { $0.live == nil && $0.tab == nil && $0.history == nil && !$0.query.hasPrefix(":") }) {
            model.choose(direct)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func layout() {
        super.layout()
        filterHint.isHidden = filters.isHidden || bounds.width < 510
        let position: NSControl.ImagePosition = bounds.width < 425 ? .imageOnly : .imageLeading
        if runTask.imagePosition != position {
            for button in [createMod, runTask] { button.imagePosition = position }
        }
        updateFooter()
    }

    private func changeScope(_ scope: CommandPaletteState.Scope) {
        cancelClose()
        guard scope != model.scope else { return }
        model.scope = scope
        model.selected = 0
        model.results = []
        updateMode()
        window?.makeFirstResponder(field)
        NSAccessibility.post(element: filters, notification: .valueChanged)
    }

    @objc private func filterClicked(_ sender: NSSegmentedControl) {
        guard CommandPaletteState.Scope.allCases.indices.contains(sender.selectedSegment) else { return }
        changeScope(CommandPaletteState.Scope.allCases[sender.selectedSegment])
    }

    private var showsFilters: Bool {
        !model.opensInCurrentTab && !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(":")
    }

    private func refreshResults() {
        let query = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitCommand = query.hasPrefix(":")
        if model.results.isEmpty { userSelected = false }
        let previous = model.results.indices.contains(model.selected) ? model.results[model.selected] : nil
        if !showsFilters { model.scope = .all }
        filters.isHidden = !showsFilters || model.scope == .all
        filters.selectedSegment = CommandPaletteState.Scope.allCases.firstIndex(of: model.scope) ?? 0
        listTop.constant = filters.isHidden ? 7 : 44
        let placeholder: String
        switch model.scope {
        case .all: placeholder = model.placeholder
        case .tabs: placeholder = "Find an open tab"
        case .history: placeholder = "Search saved pages"
        case .commands: placeholder = "Find a command"
        }
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        model.searchHistory(query)
        let commands = model.commands()
        commandLabels = PaletteSuggestions.commandLabels(commands)
        results = request == nil ? PaletteSuggestions.ranked(model, query: query, commands: commands) : []
        sections.removeAll()
        if query.isEmpty, model.scope == .all, !model.opensInCurrentTab, model.liveResults == nil {
            if userSelected, let previous, previous.tab == nil, !results.contains(where: { $0.destination == previous.destination }) {
                // Keep the chosen shortcut in place when recommendations arrive.
                results.insert(previous, at: min(model.selected, results.count))
            }
            if results.first?.tab == nil && !results.isEmpty { sections[0] = "For You" }
            if let first = results.firstIndex(where: { $0.tab != nil }) { sections[first] = "Recent Tabs" }
        }

        // Only a fast site completion may replace the implicit search default.
        // Preserve deliberate keyboard/mouse selection as slower results arrive.
        let preferSite = !userSelected && model.scope == .all && !model.siteResults.isEmpty
        let preserved = previous.flatMap { prior in results.firstIndex { $0.destination == prior.destination } }
        let preferList = !userSelected && previous?.tab == nil && previous?.live == nil && results.first?.live != nil
        let recent = !userSelected && query.isEmpty && model.scope == .all
            ? results.firstIndex { $0.tab != nil && !$0.isLockedTab } : nil
        let selection = preferSite || preferList ? 0 : recent ?? preserved ?? model.selected
        let explicit = userSelected && preserved != nil
        refreshing = true
        defer { refreshing = false }
        model.results = results
        table.reloadData()
        if !results.isEmpty {
            let row = min(max(0, selection), results.count - 1)
            if !explicit && results[row].isLockedTab {
                model.selected = results.firstIndex { !$0.isLockedTab && (!query.isEmpty || $0.tab != nil) } ?? -1
            } else {
                model.selected = row
            }
            if model.selected >= 0 {
                table.selectRowIndexes(IndexSet(integer: model.selected), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
            }
        }
        let showEmpty = results.isEmpty && request == nil && (model.scope != .all || query == ":")
        empty.isHidden = !showEmpty
        if showEmpty {
            switch model.scope {
            case .history: empty.stringValue = model.historyLoading ? "Searching history…" : model.historyMessage ?? "No matching pages in history"
            case .tabs: empty.stringValue = query.isEmpty ? "No other tabs in this profile" : "No matching tabs"
            case .commands, .all: empty.stringValue = "No matching commands"
            }
        }
        scroll.isHidden = results.isEmpty
        if modPrompt != nil && scopeCards == nil { mountScopeCards() }
        scopeCards?.isHidden = modPrompt == nil
        let showDrafts = !PaletteSuggestions.asksAboutPage(query) && !PaletteSuggestions.isBriefing(query) && PaletteSuggestions.recallText(query) == nil && query.split(whereSeparator: \.isWhitespace).count >= 3 && request == nil && model.scope == .all && !explicitCommand && model.liveResults == nil
        createMod.isHidden = !showDrafts
        runTask.isHidden = !showDrafts
        footerTrailing.isActive = showDrafts
        rule.isHidden = results.isEmpty && modPrompt == nil && !showEmpty
        let width = max(120, bounds.width > 0 ? bounds.width - 98 : 542)
        let text = field.stringValue.isEmpty ? " " : field.stringValue
        let measured = (text as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: field.font ?? NSFont.systemFont(ofSize: 18)])
        let height = max(26, min(240, ceil(measured.height) + 6))
        inputHeight.constant = height
        let contentHeight = modPrompt != nil ? 116 : showEmpty ? 66 : CGFloat(min(results.count, 8)) * Self.rowHeight
        model.resize(94 + height + contentHeight + (filters.isHidden ? 0 : 37) + CGFloat(sections.count) * 25)
        if results.indices.contains(model.selected) { table.scrollRowToVisible(model.selected) }
        updateFooter()
        needsLayout = true
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !refreshing { cancelClose() }
        if results.indices.contains(table.selectedRow) {
            if !refreshing { userSelected = true }
            model.selected = table.selectedRow
        }
        updateFooter()
    }
    private func updateFooter() {
        let text = footerText()
        if footer.stringValue != text { footer.stringValue = text }
    }
    private func footerText() -> String {
        if closeTask != nil { return "Release to cancel" }
        let selected = results.indices.contains(table.selectedRow) ? results[table.selectedRow] : nil
        if predictionCommand(selected) != nil { return "↩  Check list    ⌥↩  Hide for 14 days" }
        if let live = selected?.live {
            switch live.action {
            case .learning: return "↩  Open Learning Activity"
            case .watch: return "↩  Open Watch"
            case .saved: return "↩  Open Saved"
            case .savedPost: return "↑↓  Select     ↩  Open post     ⌘↩  All results"
            case .item: return live.badge == "Watch" ? "↑↓  Select     ↩  Open item" : "↑↓  Select     ↩  Open item     ⌘↩  Source"
            case .source: return "↩  Open source"
            case .open: return "↑↓  Select     ↩  Open PR     ⌘↩  Dashboard"
            case .repository: return "↩  Open Bitbucket"
            case .variant: return "↑↓  Choose a list    ↩  Run list"
            case .waiting: return "Esc  Cancel"
            }
        }
        let action: String
        if selected == nil && results.contains(where: { $0.isLockedTab }) { return "↑↓  Select a tab" }
        if selected?.tab != nil { action = "Switch tab" }
        else if selected?.history != nil { action = "Open page" }
        else if (selected?.query ?? field.stringValue).hasPrefix(":") { action = "Run command" }
        else { action = model.opensInCurrentTab ? "Open here" : "Open in new tab" }
        if request?.kind == "task" {
            return model.modScope.host != nil ? "This page · ↵ Ask Bowser" : "Open a website to ask Bowser"
        }
        if modPrompt != nil {
            return model.modScope.valid ? "Choose where it applies · ↵ Create mod" : "Choose Across Bowser, or open a website"
        }
        if !empty.isHidden { return "Esc  Close" }
        if let selected, selected.tab != nil {
            let keys = bounds.width >= 520 || createMod.isHidden ? "↑↓  Select     " : ""
            return keys + "↩  Switch tab" + (selected.isLockedTab ? "     Locked" : "     Hold ⌘W to close")
        }
        if showsFilters && model.scope == .all && createMod.isHidden && bounds.width >= 480 {
            return "↑↓  Select     ↩  " + action + "     ⇥  Filter" + (!model.query.isEmpty && action != "Open in new tab" ? "     ⌘↩  Open typed text" : "")
        }
        let keys = bounds.width >= 520 || createMod.isHidden ? "↑↓  Select     " : ""
        let direct = showsFilters && model.scope == .all && bounds.width >= 600 && !model.query.isEmpty && action != "Open in new tab"
        return keys + "↩  " + action + (direct ? "     ⌘↩  Open typed text" : "")
    }
    @objc private func createModClicked() {
        let draft = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        hide()
        model.command("new-mod " + draft)
    }
    @objc private func runTaskClicked() {
        let draft = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        hide()
        model.command("new-task " + draft)
    }
    @objc private func resultClicked() {
        guard results.indices.contains(table.clickedRow) else { return }
        choose(results[table.clickedRow])
    }
  func numberOfRows(in tableView: NSTableView) -> Int { results.count }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let view = CommandResultRow()
    view.heading = sections[row] != nil
    return view
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    Self.rowHeight + (sections[row] == nil ? 0 : 25)
  }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let result = results[row]
        let id = NSUserInterfaceItemIdentifier("command-result")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? PaletteCell ?? PaletteCell()
        cell.identifier = id
        cell.setSection(sections[row])
        let title: String
        let detail: String
        let badge: String
        let symbol: String
        let color: NSColor
        if let live = result.live {
            title = live.title
            detail = live.detail
            badge = live.badge
            switch live.action {
            case .item:
                switch live.badge {
                case "Failed", "Blocked": symbol = "exclamationmark.circle.fill"; color = .systemRed
                case "Review": symbol = "person.crop.circle.badge.clock"; color = .systemOrange
                case "New": symbol = "plus.circle.fill"; color = .systemBlue
                case "Changed": symbol = "arrow.triangle.2.circlepath"; color = .systemOrange
                case "Resolved": symbol = "checkmark.circle.fill"; color = .systemGreen
                default: symbol = "link"; color = .systemTeal
                }
            case .source: symbol = "list.bullet.rectangle"; color = .systemBlue
            case .open: symbol = "arrow.triangle.branch"; color = .systemGreen
            case .repository: symbol = "folder"; color = .systemBlue
            case .variant: symbol = "line.3.horizontal.decrease.circle"; color = .systemBlue
            case .learning: symbol = "waveform.path.ecg"; color = .systemBlue
            case .watch: symbol = "bell"; color = .systemBlue
            case .saved: symbol = "bookmark"; color = .systemBlue
            case .savedPost: symbol = "bookmark.fill"; color = .systemBlue
            case .waiting: symbol = "clock"; color = .secondaryLabelColor
            }
        } else if let tab = result.tab {
            title = result.title
            detail = Self.displayAddress(tab.url)
            if result.isLockedTab {
                badge = tab.id == model.active ? "Current · Locked" : "Locked"
                symbol = "lock.fill"
            } else {
                badge = tab.id == model.active ? "Current tab" : "Tab"
                symbol = "macwindow"
            }
            color = .systemBlue
        } else if let site = result.history, model.siteResults.contains(where: { $0.id == site.id }) {
            title = site.title
            detail = model.opensInCurrentTab ? "Open website here" : "Open website in a new tab"
            badge = "Website"
            symbol = "globe"
            color = .controlAccentColor
        } else if let history = result.history {
            title = result.title
            let site = history.localFileLabel ?? URL(string: history.url)?.host ?? Self.displayAddress(history.url)
            detail = [site, history.snippet].filter { !$0.isEmpty }.joined(separator: "  ·  ")
            let recalled = history.key.hasPrefix("post:") || result.query.lowercased().hasPrefix("recall:")
            badge = recalled ? "Saved item" : "History"
            symbol = recalled ? "text.bubble" : "clock.arrow.circlepath"
            color = .systemOrange
        } else if result.query.lowercased().hasPrefix("recall:") {
            title = "Search all recalled posts"
            detail = String(result.query.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            symbol = "text.bubble"
            badge = "Recall"
            color = .controlAccentColor
        } else if result.query.hasPrefix(":") {
            let command = String(result.query.dropFirst())
            let label = command == "ask-page" ? "Ask Bowser — " + model.query : commandLabels[command] ?? command
            let parts = label.components(separatedBy: " — ")
            title = parts[0].isEmpty ? command : parts[0]
            detail = parts.dropFirst().joined(separator: " — ")
            if command == "ask-page" || command == "ask" { badge = "Ask" }
            else if predictionCommand(result) != nil { badge = "Up next" }
            else if command == "briefing" { badge = "Briefing" }
            else if command == "history" { badge = "History" }
            else if command == "saved" { badge = "Saved" }
            else if command.hasPrefix("watch-list-") { badge = "Watch" }
            else if command.hasPrefix("workflow-") { badge = "Workflow" }
            else { badge = command.hasPrefix("suggest-") ? "Suggested" : (command.hasPrefix("list-") ? "Learned" : result.query) }
            symbol = ["saved": "bookmark", "history": "clock.arrow.circlepath", "learning": "waveform.path.ecg", "ask-page": "bubble.left", "briefing": "newspaper", "settings": "gearshape", "profiles": "person.2", "profile": "person.crop.circle",
                      "ask": "bubble.left", "do": "sparkles", "do+": "sparkles",
                      "keep": "pin", "unkeep": "pin.slash",
                      "mods": "puzzlepiece.extension", "panels": "sidebar.right"][command] ?? (command.hasPrefix("suggest-") || predictionCommand(result) != nil ? "sparkles" : "command")
            color = .systemPurple
        } else {
            title = result.query
            let file = title.hasPrefix("/") || title.hasPrefix("~/") || title.lowercased().hasPrefix("file://")
            let address = file || title.contains("://") || (title.contains(".") && !title.contains(" "))
            symbol = file ? "doc" : address ? "globe" : "magnifyingglass"
            badge = address ? "Open" : "Search"
            let destination = model.opensInCurrentTab ? "this tab" : "a new tab"
            detail = address ? "Open in \(destination)" : "Search \(SearchEngine.selected().title) in \(destination)"
            color = .controlAccentColor
        }
        let image = result.history?.image.flatMap { NSImage(data: $0) }
            ?? result.tab?.favicon.flatMap { NSImage(contentsOfFile: $0) }
        cell.configure(title: title, detail: detail, badge: badge, image: image, symbol: symbol, color: color,
                       match: result.tab != nil || result.history != nil ? result.query : "")
        if let tab = result.tab, !result.isLockedTab {
            cell.setCloseAction(title: title) { [weak self] in
                self?.cancelClose()
                self?.model.closeTab(tab.id)
            }
        } else {
            cell.setCloseAction(title: "", action: nil)
        }
        return cell
    }
  private static func displayAddress(_ url: String) -> String {
    if url.hasPrefix("https://") { return String(url.dropFirst(8)) }
    if url.hasPrefix("http://") { return String(url.dropFirst(7)) }
    return url
  }

  private static func roundedMask(radius: CGFloat) -> NSImage {
    let edge = radius * 2 + 1
    let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    return image
  }
}

private final class CommandResultRow: NSTableRowView {
  var heading = false
  var closeProgress: CGFloat = 0 { didSet { needsDisplay = true } }
  override func drawSelection(in dirtyRect: NSRect) {
    var row = bounds
    if heading { row.size.height -= 25; if isFlipped { row.origin.y += 25 } }
    let outline = NSBezierPath(roundedRect: row.insetBy(dx: 2, dy: 1), xRadius: 8, yRadius: 8)
    NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
    outline.fill()
    if closeProgress > 0 {
        let track = row.insetBy(dx: 10, dy: 3)
        let y = isFlipped ? track.maxY - 3 : track.minY
        let bar = NSRect(x: track.minX, y: y, width: track.width * closeProgress, height: 3)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }
    if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
        NSColor.controlAccentColor.setStroke()
        outline.stroke()
    }
  }
}

private extension CommandPaletteState.Result {
    @MainActor var isLockedTab: Bool {
        guard let tab else { return false }
        return SurfaceServices.shared.keptTabs.contains(tab.id)
    }

    var destination: String {
        if case .savedPost(let url) = live?.action { return "saved-" + url }
        if let live { return "live-" + live.title + live.detail }
        if let tab { return "tab-\(tab.id)" }
        if let history { return "history-\(history.url)" }
        return query
    }
}

/// Recycled, single-line labels keep long URLs and snippets out of the action column.
private final class PaletteCell: NSTableCellView {
    private let section = NSTextField(labelWithString: "")
    func setSection(_ name: String?) {
        section.stringValue = name ?? ""
        section.isHidden = name == nil
    }
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let closeButton = NSButton()
    private var closeAction: (() -> Void)?
    private var tint = NSColor.controlAccentColor
    private var hasImage = false

    init() {
        super.init(frame: .zero)
        section.font = .systemFont(ofSize: 12, weight: .semibold)
        section.textColor = .secondaryLabelColor
        addSubview(section)
        for label in [titleLabel, subtitle, badge] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            addSubview(label)
        }
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        badge.font = .systemFont(ofSize: 11, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.alignment = .right
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        addSubview(icon)
        closeButton.title = ""
        closeButton.isBordered = false
        closeButton.refusesFirstResponder = true
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.identifier = .init("palette-close-tab")
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        addSubview(closeButton)
        textField = titleLabel
        imageView = icon
    }
    required init?(coder: NSCoder) { fatalError("init()") }

    func setCloseAction(title: String, action: (() -> Void)?) {
        closeAction = action
        closeButton.isHidden = action == nil
        closeButton.toolTip = action == nil ? nil : "Close tab (hold ⌘W)"
        closeButton.setAccessibilityLabel("Close tab " + title)
        needsLayout = true
    }

    @objc private func closeClicked() { closeAction?() }

    func configure(title: String, detail: String, badge: String, image: NSImage?, symbol: String, color: NSColor, match: String) {
        tint = color
        hasImage = image != nil
        icon.image = image ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = image == nil ? color : nil
        let label = NSMutableAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .medium)])
        for word in match.split(whereSeparator: \.isWhitespace).prefix(8) {
            let range = (title as NSString).range(of: String(word), options: [.caseInsensitive, .diacriticInsensitive])
            if range.location != NSNotFound {
                label.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .bold), range: range)
            }
        }
        titleLabel.attributedStringValue = label
        subtitle.stringValue = detail.replacingOccurrences(of: "\n", with: " ")
        self.badge.stringValue = badge
        toolTip = [title, detail].filter { !$0.isEmpty }.joined(separator: "\n")
        setAccessibilityLabel([title, badge, detail].filter { !$0.isEmpty }.joined(separator: ", "))
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        section.frame = NSRect(x: 14, y: isFlipped ? 4 : bounds.height - 21, width: 180, height: 17)
        let y = bounds.midY + (section.isHidden ? 0 : (isFlipped ? 12.5 : -12.5))
        let width = bounds.width
        let tagWidth = min(ceil(badge.attributedStringValue.size().width) + 10, width * 0.27)
        closeButton.frame = NSRect(x: width - 38, y: y - 14, width: 28, height: 28)
        let trailing: CGFloat = closeButton.isHidden ? 16 : 42
        badge.frame = NSRect(x: width - tagWidth - trailing, y: y - 8, width: tagWidth, height: 16)
        let textWidth = max(0, badge.frame.minX - 70)
        let top: CGFloat = isFlipped ? -1 : 1
        titleLabel.frame = NSRect(x: 56, y: y - 9 + (subtitle.stringValue.isEmpty ? 0 : 9 * top), width: textWidth, height: 19)
        subtitle.frame = NSRect(x: 56, y: y - 8 - 10 * top, width: textWidth, height: 16)
        let side: CGFloat = hasImage ? 24 : 20
        icon.frame = NSRect(x: 29 - side / 2, y: y - side / 2, width: side, height: side)
    }
}
