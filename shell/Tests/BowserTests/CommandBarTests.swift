import AppKit
import XCTest
import BowserSurfaceKit

@testable import Bowser

final class CommandBarTests: XCTestCase {
  @MainActor func testCloseTabButtonTargetsItsOwnRowAndCommandWProtectsLockedAndNonTabResults() throws {
    _ = NSApplication.shared
    let state = CommandPaletteState()
    state.query = "studio"
    state.scope = .tabs
    let tabs = [UInt64(99301), 99302, 99303].map {
      CommandBar.TabCandidate(id: $0, title: "Studio", url: "https://studio.test/", profile: "default")
    }
    SurfaceServices.shared.keptTabs.insert(tabs[2].id)
    defer { SurfaceServices.shared.keptTabs.remove(tabs[2].id) }
    state.tabs = { tabs }
    var closed: [UInt64] = []
    state.closeTab = { closed.append($0) }
    state.choose = { _ in XCTFail("Close must not activate a result") }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    func button(_ row: Int) throws -> NSButton {
      let cell = try XCTUnwrap(renderer.tableView(NSTableView(), viewFor: nil, row: row))
      return try XCTUnwrap(cell.subviews.first { $0.identifier?.rawValue == "palette-close-tab" } as? NSButton)
    }
    let second = try button(1)
    XCTAssertFalse(second.isHidden)
    second.performClick(nil)
    XCTAssertEqual(closed, [99302])
    let commandW = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: 0, windowNumber: 0, context: nil, characters: "w", charactersIgnoringModifiers: "w",
      isARepeat: false, keyCode: 13))
    XCTAssertTrue(renderer.performKeyEquivalent(with: commandW))
    XCTAssertEqual(closed, [99302])
    state.selected = 2
    XCTAssertTrue(try button(2).isHidden)
    XCTAssertTrue(renderer.performKeyEquivalent(with: commandW))
    state.scope = .history
    state.historyResults = [.init(id: "visit", url: tabs[0].url, title: "Studio", snippet: "", seen: Date(), image: nil)]
    state.refresh()
    XCTAssertTrue(try button(0).isHidden)
    XCTAssertTrue(renderer.performKeyEquivalent(with: commandW))
    XCTAssertEqual(closed, [99302])
  }

  @MainActor func testHoldingCommandWClosesOnlyHighlightedTabAndPreservesPaletteQuery() async throws {
    _ = NSApplication.shared
    let owner = BrowserWindowController(profile: .defaultProfile)
    let bar = CommandBar.shared
    defer { bar.hide(); owner.window?.close() }
    let active = try XCTUnwrap(owner.activeTab)
    let background = owner.openTab(activate: false)
    background.webView.loadHTMLString("<title>Studio fixture</title>", baseURL: URL(string: "https://studio.test"))
    for _ in 0..<100 where background.webView.title != "Studio fixture" {
      try await Task.sleep(for: .milliseconds(20))
    }
    bar.show(for: owner)
    let panel = try XCTUnwrap(NSApp.windows.first { $0 is NSPanel && ($0 as? BrowserOwnedPanel)?.browserOwner === owner })
    func editor(_ view: NSView) -> NSTextField? {
      if let field = view as? NSTextField, field.isEditable { return field }
      return view.subviews.lazy.compactMap(editor).first
    }
    let field = try XCTUnwrap(editor(try XCTUnwrap(panel.contentView)))
    field.stringValue = "studio"
    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    XCTAssertEqual(bar.results.first?.tab?.id, background.webviewId)
    func pressW(repeating: Bool = false) throws {
      let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w",
        isARepeat: repeating, keyCode: 13))
      XCTAssertTrue(bar.handleCloseShortcut(event))
    }
    let renderer = try XCTUnwrap(field.delegate as? CommandPaletteRenderer)
    var down = true
    renderer.closeKeysDown = { _ in down }
    func holdW() async throws {
      down = true
      try pressW()
      try await Task.sleep(for: .milliseconds(100))
      renderer.model.refresh() // Late results can redraw the same tab mid-gesture.
      try await Task.sleep(for: .milliseconds(700))
      down = false
    }
    panel.contentView?.layoutSubtreeIfNeeded()
    try pressW()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(owner.tabs.count, 2)
    down = false
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertEqual(owner.tabs.count, 2)
    down = true
    try pressW(repeating: true)
    try await Task.sleep(for: .milliseconds(700))
    XCTAssertEqual(owner.tabs.count, 2)
    try await holdW()
    XCTAssertTrue(bar.isVisible)
    XCTAssertEqual(field.stringValue, "studio")
    XCTAssertFalse(bar.results.contains { $0.tab?.id == background.webviewId })
    XCTAssertTrue(owner.activeTab === active)
    XCTAssertEqual(owner.tabs.count, 1)
    try await holdW()
    XCTAssertEqual(owner.tabs.count, 1)

    // Searching can also surface the current tab. Its replacement should
    // become the palette's target without resetting the search.
    let replacement = owner.openTab(activate: false)
    let current = try XCTUnwrap(owner.activeTab)
    current.webView.loadHTMLString("<title>Current fixture</title>", baseURL: URL(string: "https://current.test"))
    for _ in 0..<100 where current.webView.title != "Current fixture" {
      try await Task.sleep(for: .milliseconds(20))
    }
    field.stringValue = "current"
    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    XCTAssertEqual(bar.results.first?.tab?.id, current.webviewId)
    try await holdW()
    XCTAssertTrue(owner.activeTab === replacement)
    XCTAssertTrue(bar.isVisible)
    XCTAssertEqual(field.stringValue, "current")
    replacement.webView.loadHTMLString("<title>Final fixture</title>", baseURL: URL(string: "https://final.test"))
    for _ in 0..<100 where replacement.webView.title != "Final fixture" {
      try await Task.sleep(for: .milliseconds(20))
    }
    field.stringValue = "final"
    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    XCTAssertEqual(bar.results.first?.tab?.id, replacement.webviewId)
    try await holdW()
    XCTAssertTrue(owner.tabs.isEmpty)
    XCTAssertFalse(bar.isVisible)
  }

  @MainActor func testScopedNavigationKeepsDraftAndNeverSearchesWebOnAMiss() async throws {
    _ = NSApplication.shared
    let state = CommandPaletteState()
    state.query = "studio"
    state.placeholder = "Search tabs, history, commands, or the web"
    state.tabs = {
      [.init(id: 1, title: "Studio · Spring collection", url: "https://design.example/collections", profile: "default"),
       .init(id: 2, title: "Studio calendar", url: "https://calendar.example/week", profile: "default"),
       .init(id: 3, title: "Private studio", url: "https://private.example", profile: "other")]
    }
    state.historyResults = [.init(id: "a", url: "https://archive.example/photographs", title: "Inside the studio",
        snippet: "A photo essay about the objects we keep.", seen: Date(), image: nil)]
    state.commands = { ["settings": "Settings window (⌘,)", "mods": "Mods — Manage your mods"] }
    var chosen: CommandPaletteState.Result?
    state.choose = { chosen = $0 }
    state.command = { _ in XCTFail("No matching command should run") }
    let view = CommandPaletteRenderer(state: state)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 200),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer { window.close() }
    var width: CGFloat = 640
    state.resize = { [weak window] height in window?.setContentSize(NSSize(width: width, height: height)) }
    view.activateScreen()
    window.makeKeyAndOrderFront(nil)
    state.focus()
    let field = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
    let filters = try XCTUnwrap(view.subviews.compactMap { $0 as? NSSegmentedControl }.first)
    let next = #selector(NSResponder.insertTab(_:))
    let previous = #selector(NSResponder.insertBacktab(_:))
    func press(_ selector: Selector) {
      XCTAssertTrue(view.control(field, textView: editor, doCommandBy: selector))
      XCTAssertEqual(field.stringValue, "studio")
    }
    func preview(_ name: String) async throws {
      guard let directory = ProcessInfo.processInfo.environment["BOWSER_PALETTE_RENDER_DIR"] else { return }
      view.layoutSubtreeIfNeeded()
      try await writeWindowPreview(window, to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
    window.appearance = NSAppearance(named: .aqua)
    XCTAssertTrue(filters.isHidden)
    try await preview("all")
    let direct = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
      charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    XCTAssertTrue(window.performKeyEquivalent(with: direct))
    XCTAssertEqual(chosen?.query, "studio")
    XCTAssertNil(chosen?.tab)
    XCTAssertNil(chosen?.history)
    chosen = nil
    press(next)
    XCTAssertEqual(state.scope, .tabs)
    XCTAssertEqual(state.results.compactMap { $0.tab?.id }, [1, 2])
    press(#selector(NSResponder.moveUp(_:)))
    XCTAssertEqual(state.selected, 1)
    press(#selector(NSResponder.moveDown(_:)))
    XCTAssertEqual(state.selected, 0)
    press(next)
    XCTAssertEqual(state.scope, .history)
    XCTAssertEqual(state.results.compactMap { $0.history?.id }, ["a"])
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(chosen?.history?.id, "a")
    chosen = nil
    press(next)
    XCTAssertTrue(state.results.isEmpty)
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertNil(chosen)
    press(previous)
    XCTAssertEqual(state.scope, .history)
    filters.selectedSegment = 0
    XCTAssertTrue(filters.sendAction(filters.action, to: filters.target))
    XCTAssertEqual(state.scope, .all)
    XCTAssertTrue(field.currentEditor() === editor)
    width = 320
    window.appearance = NSAppearance(named: .darkAqua)
    state.refresh()
    view.layoutSubtreeIfNeeded()
    XCTAssertLessThanOrEqual(filters.frame.maxX, width)
    try await preview("narrow")
    width = 640
    state.query = ""
    state.historyResults = []
    state.results = []
    state.refresh()
    state.commands = { ["briefing": "Catch me up — Check 2 lists", "list-next": "Open PRs — Often checked here"] }
    state.suggestedCommand = "list-next"
    state.refresh()
    XCTAssertEqual(state.results.prefix(2).map(\.query), [":list-next", ":briefing"])
    XCTAssertEqual(state.results[state.selected].tab?.id, 1)
    try await preview("start")
    XCTAssertTrue(view.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
    state.suggestedCommand = nil
    state.refresh()
    XCTAssertEqual(state.results[state.selected].tab?.id, 2)
    state.scope = .commands
    state.refresh()
    try await preview("commands")
  }

  @MainActor func testPageAndRecallIntentsStayOutOfAddressEntry() {
    let state = CommandPaletteState()
    for (query, action) in [("summarize this", ":ask-page"), ("that tweet about hardware", "recall: hardware")] {
      XCTAssertEqual(PaletteSuggestions.ranked(state, query: query, commands: [:]).first?.query, action)
      state.opensInCurrentTab = true
      XCTAssertEqual(PaletteSuggestions.ranked(state, query: query, commands: [:]).first?.query, query)
      state.opensInCurrentTab = false
    }
  }

  @MainActor func testCommandDirectoryAndTabFilterExposeMatchesBeyondQuickResults() {
    let tabs = (1...20).map { CommandBar.TabCandidate(id: UInt64($0), title: "Page \($0)",
        url: "https://www.example.test/\($0)", profile: "default") }
    XCTAssertEqual(PaletteSuggestions.suggestions(query: "page", tabs: tabs, profile: "default",
        active: nil, tabsOnly: true).compactMap(\.tab).count, 20)
    let commands = Dictionary(uniqueKeysWithValues: (1...15).map { ("tool\($0)", "Show item \($0)") })
    XCTAssertTrue(PaletteSuggestions.actions(query: ":", commands: commands).contains { $0.query == ":tool9" })
    XCTAssertEqual(PaletteSuggestions.actions(query: "item show 9", commands: commands, showAll: true).map(\.query), [":tool9"])
  }

  @MainActor func testOnlyRestorableSessionsSkipTheFirstBlankPrompt() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    XCTAssertFalse(AppDelegate.hasSavedTabs(in: home))
    for (json, restored) in [
      ("invalid", false), (#"{"tabs":[]}"#, false),
      (#"{"tabs":[{"url":"about:blank"}]}"#, false),
      (#"{"tabs":[{"url":"https://example.org"}],"active":0}"#, true),
      (#"{"tabs":[{"url":"file:///tmp/example.html"}]}"#, true)
    ] {
      try Data(json.utf8).write(to: home.appendingPathComponent("session.json"))
      XCTAssertEqual(AppDelegate.hasSavedTabs(in: home), restored)
    }
  }

  @MainActor func testOnlyMatchingBlankPromptYieldsToExternalNavigation() throws {
    let owner = BrowserWindowController(profile: .defaultProfile)
    let bar = CommandBar.shared
    defer { bar.hide(); owner.window?.close() }
    owner.showWindow(nil)
    let tab = try XCTUnwrap(owner.activeTab)
    let background = owner.openTab(activate: false)
    bar.show(for: owner, invocation: .newTab(tab))
    bar.pageCommitted(in: background)
    XCTAssertTrue(bar.isVisible)
    bar.pageCommitted(in: tab)
    XCTAssertFalse(bar.isVisible)
    bar.show(for: owner, invocation: .commands)
    bar.pageCommitted(in: tab)
    XCTAssertTrue(bar.isVisible)
    bar.show(for: owner, invocation: .location)
    bar.pageCommitted(in: tab)
    XCTAssertTrue(bar.isVisible)
  }

  @MainActor func testLocationAndNewTabUseTheirCapturedTabWhileCommandSearchUsesItsWindow() throws {
    let owner = BrowserWindowController(profile: .defaultProfile)
    let otherWindow = BrowserWindowController(profile: .defaultProfile)
    defer { CommandBar.shared.hide(); otherWindow.window?.close(); owner.window?.close() }
    let bar = CommandBar.shared
    let page = try XCTUnwrap(owner.activeTab)
    let url = EngineView.historyURL
    owner.openLocationAction(nil)
    bar.choose(.init(tab: nil, query: url))
    XCTAssertTrue(owner.activeTab === page)
    XCTAssertEqual(page.currentURLString, url)
    XCTAssertEqual(owner.tabs.count, 1)

    let blank = owner.openTab(activate: false)
    bar.show(for: owner, invocation: .newTab(blank))
    bar.choose(.init(history: .init(id: "visit", url: url, title: "History", snippet: "", seen: Date(), image: nil), query: "visit"))
    XCTAssertTrue(owner.activeTab === blank)
    XCTAssertEqual(blank.currentURLString, url)
    XCTAssertEqual(owner.tabs.count, 2)

    bar.show(for: owner)
    bar.choose(.init(tab: nil, query: url))
    XCTAssertEqual(owner.tabs.count, 3)
    XCTAssertEqual(owner.activeTab?.currentURLString, url)
    XCTAssertEqual(otherWindow.tabs.count, 1)
  }

  @MainActor func testOpenTabOutranksEarlierSiteAndSearchAcrossInvocations() throws {
    for location in [true, false] {
      let state = CommandPaletteState()
      state.query = "gmail"
      state.opensInCurrentTab = location
      state.active = 1
      state.tabs = { [
        .init(id: 1, title: "Other", url: "https://unrelated.example/", profile: "default"),
        .init(id: 2, title: "Inbox", url: "https://mail.google.com/mail/u/0/", profile: "work"),
        .init(id: 3, title: "Inbox", url: "https://mail.google.com/mail/u/1/", profile: "default")
      ] }
      var chosen: CommandPaletteState.Result?
      state.choose = { chosen = $0 }
      let renderer = CommandPaletteRenderer(state: state)
      renderer.activateScreen()
      state.siteResults = ["gmail.example", "mail.google.com"].map {
        .init(id: $0, url: "https://" + $0 + "/", title: $0, snippet: "", seen: Date(), image: nil)
      }
      state.refresh()
      XCTAssertEqual(state.results.first?.tab?.id, 3)
      XCTAssertEqual(state.results.filter { $0.tab?.id == 3 }.count, 1)
      let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
      XCTAssertTrue(field.sendAction(field.action, to: field.target))
      XCTAssertEqual(chosen?.tab?.id, 3)
    }
  }

  @MainActor func testWebsiteBeatsImplicitSearchButHonorsExplicitReturnTarget() throws {
    for location in [true, false] {
      let state = CommandPaletteState()
      state.query = "gmail"
      state.opensInCurrentTab = location
      let renderer = CommandPaletteRenderer(state: state)
      renderer.activateScreen()
      state.siteResults = [.init(id: "site", url: "https://mail.google.com/", title: "mail.google.com", snippet: "", seen: Date(), image: nil)]
      state.refresh()
      XCTAssertEqual(state.results[state.selected].history?.url, "https://mail.google.com/")
      let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
      XCTAssertTrue(renderer.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
      state.historyResults = [.init(id: "search", url: "https://www.google.com/search?q=gmail", title: "www.google.com", snippet: "", seen: Date(), image: nil)]
      state.refresh()
      XCTAssertNil(state.results[state.selected].history)
      XCTAssertEqual(state.results[state.selected].query, "gmail")
    }
  }

  @MainActor func testHistoryArrivalPreservesReturnTargetAndLocationPrioritizesOpenTab() async throws {
    let state = CommandPaletteState()
    state.query = "studio"
    state.tabs = { [.init(id: 42, title: "Studio notes", url: "https://notes.example/studio", profile: "default")] }
    var chosen: CommandPaletteState.Result?
    state.choose = { chosen = $0 }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    XCTAssertTrue(renderer.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
    let original = state.results[state.selected]
    XCTAssertNil(original.tab)
    state.historyResults = [.init(id: "archive", url: "https://archive.example/studio", title: "Studio archive", snippet: "", seen: Date(), image: nil)]
    state.refresh()
    XCTAssertEqual(state.results[state.selected], original)
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(chosen, original)

    state.opensInCurrentTab = true
    state.selected = 0
    state.results = []
    state.refresh()
    XCTAssertEqual(state.results.first?.tab?.id, 42)
    XCTAssertEqual(state.selected, 0)

    for width: CGFloat in [360, 640] {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = renderer
      state.resize = { [weak window] height in window?.setContentSize(NSSize(width: width, height: height)) }
      state.refresh()
      renderer.layoutSubtreeIfNeeded()
      let table = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSScrollView }.first?.documentView as? NSTableView)
      XCTAssertGreaterThan(table.tableColumns[0].width, width - 52)
      if let directory = ProcessInfo.processInfo.environment["BOWSER_PALETTE_RENDER_DIR"] {
        let backdrop = NSWindow(contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        window.center()
        backdrop.setFrame(window.frame.insetBy(dx: -40, dy: -40), display: false)
        backdrop.orderFront(nil)
        window.order(.above, relativeTo: backdrop.windowNumber)
        defer { window.orderOut(nil); backdrop.orderOut(nil) }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
          window.appearance = NSAppearance(named: appearance)
          backdrop.backgroundColor = name == "light" ? .white : .darkGray
          backdrop.display()
          let output = URL(fileURLWithPath: directory).appendingPathComponent("palette-\(Int(width))-\(name).png")
          try await writeWindowPreview(window, to: output)
        }
      }
      window.contentView = nil
    }
  }

  @MainActor func testLocationShortcutSelectsCurrentURLAndSearchStartsEmpty() throws {
    let controller = BrowserWindowController(profile: .defaultProfile)
    defer { CommandBar.shared.hide(); controller.window?.close() }
    let app = AppDelegate()
    func press(_ key: String, code: UInt16) throws -> NSTextView {
      let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: .command, timestamp: 0, windowNumber: controller.window!.windowNumber,
        context: nil, characters: key, charactersIgnoringModifiers: key,
        isARepeat: false, keyCode: code))
      XCTAssertNil(app.handleShortcut(event))
      let panel = try XCTUnwrap(NSApp.windows.first {
        $0 is NSPanel && $0.isVisible && ($0 as? BrowserOwnedPanel)?.browserOwner === controller
      })
      return try XCTUnwrap(panel.firstResponder as? NSTextView)
    }
    let url = "https://example.test/document?name=a%20b&download=1#section"
    try XCTUnwrap(controller.activeTab).restore(urlString: url)
    let editor = try press("l", code: 37)
    XCTAssertEqual(editor.string, url)
    XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: (url as NSString).length))
    CommandBar.shared.hide()
    XCTAssertEqual(try press("k", code: 40).string, "")
    CommandBar.shared.hide()
    let next = controller.openTab()
    next.restore(urlString: "https://other.test/new-path")
    XCTAssertEqual(try press("l", code: 37).string, "https://other.test/new-path")
    CommandBar.shared.hide()
    let blank = controller.openTab()
    blank.restore(urlString: "about:blank")
    XCTAssertEqual(try press("l", code: 37).string, "")
  }

  @MainActor func testDefaultResultsContainSwitchableTabsFromOnlyThisProfile() {
    let tabs = [
      CommandBar.TabCandidate(
        id: 1, title: "Active", url: "https://active.test", profile: "default"),
      CommandBar.TabCandidate(id: 2, title: "Work", url: "https://work.test", profile: "work"),
      CommandBar.TabCandidate(id: 3, title: "Mail", url: "https://mail.test", profile: "default"),
    ]
    XCTAssertEqual(
      CommandBar.suggestions(query: "", tabs: tabs, profile: "default", active: 1).compactMap {
        $0.tab?.id
      }, [3])
  }

  @MainActor func testOpenTabsRankAboveNavigationAndMatchTitleOrURL() {
    let tabs = [
      CommandBar.TabCandidate(
        id: 1, title: "Team notes", url: "https://example.test/mail", profile: "default"),
      CommandBar.TabCandidate(id: 2, title: "Mail", url: "https://inbox.test", profile: "default"),
      CommandBar.TabCandidate(
        id: 3, title: "Unrelated", url: "https://other.test", profile: "default"),
    ]
    let results = CommandBar.suggestions(query: "MAIL", tabs: tabs, profile: "default", active: nil)
    XCTAssertEqual(results.compactMap { $0.tab?.id }, [2, 1])
    XCTAssertNil(results.last?.tab)
    XCTAssertEqual(results.last?.query, "MAIL")
    XCTAssertEqual(
      CommandBar.suggestions(query: "MAIL", tabs: tabs, profile: "default", active: 2).first?.tab?.id,
      2)
    XCTAssertEqual(
      CommandBar.suggestions(query: "team example", tabs: tabs, profile: "default", active: nil)
        .first?.tab?.id, 1)
    XCTAssertTrue(
      CommandBar.suggestions(query: ":mods", tabs: tabs, profile: "default", active: nil).isEmpty)
  }

  @MainActor func testSearchIndexTracksChangedTabsAndKeepsAccentAndRankingSemantics() {
    func tab(_ id: UInt64, _ title: String, _ url: String, _ profile: String = "default") -> CommandBar.TabCandidate {
      .init(id: id, title: title, url: url, profile: profile)
    }
    func ids(_ query: String, _ tabs: [CommandBar.TabCandidate]) -> [UInt64] {
      CommandBar.suggestions(query: query, tabs: tabs, profile: "default", active: nil).compactMap { $0.tab?.id }
    }
    let original = [tab(1, "Café notes", "https://notes.test"),
                    tab(2, "Other", "https://cafe.test"),
                    tab(3, "Café", "https://exact.test"),
                    tab(4, "Café secret", "https://work.test", "work")]
    XCTAssertEqual(ids("CAFE", original), [3, 1, 2])
    XCTAssertEqual(ids("cafe notes", original), [1])
    XCTAssertEqual(ids("CAFE", original), [3, 1, 2])
    let changed = [tab(2, "Changed", "https://changed.test"), original[0]]
    XCTAssertEqual(ids("cafe", changed), [1])
    XCTAssertEqual(ids("changed", changed), [2])
    XCTAssertEqual(ids("cafe", []), [])
    let emptyFields = [tab(1, "Named", "https://one.test"), tab(2, "", "https://two.test"), tab(3, "New tab", "")]
    XCTAssertEqual(ids("", emptyFields), [1, 2, 3], "Recent order wins over empty titles")
    XCTAssertEqual(CommandBar.suggestions(query: "", tabs: emptyFields, profile: "default", active: 2).compactMap { $0.tab?.id }, [1, 3])
    let many = (1...10).map { tab(UInt64($0), "Mail item", "https://example.test/\($0)") }
        + [tab(11, "Mail", "https://exact.test")]
    XCTAssertEqual(ids("mail", many), [11, 1, 2, 3, 4])
    XCTAssertEqual(ids("mail", Array(many.reversed())), [11, 10, 9, 8, 7])
  }

  @MainActor func testNavigationStaysVisibleAndCommandsAreDiscoverable() {
    let tabs = (1...30).map { CommandBar.TabCandidate(id: UInt64($0), title: "Mail \($0)", url: "https://mail.test/\($0)", profile: "default") }
    let results = CommandBar.suggestions(query: "mail", tabs: tabs, profile: "default", active: nil)
    XCTAssertEqual(results.count, 6)
    XCTAssertEqual(results.last?.query, "mail")
    let commands = ["settings": "Settings", "mods": "Manage mods", "reload": "Reload page"]
    XCTAssertEqual(PaletteSuggestions.actions(query: ":set", commands: commands).map(\.query), [":settings"])
    XCTAssertEqual(PaletteSuggestions.actions(query: "reload", commands: commands).map(\.query), [":reload"])
    XCTAssertEqual(PaletteSuggestions.actions(query: "", commands: commands).map(\.query), [":mods", ":settings"])
  }

  @MainActor func testExactActionIsSelectedAndEnterRunsIt() throws {
    let state = CommandPaletteState()
    state.query = "settings"
    state.commands = { ["settings": "Settings", "mods": "Manage mods"] }
    var command: String?
    state.command = { command = $0 }
    state.choose = { _ in XCTFail("Settings must not become a web search") }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    XCTAssertEqual(state.results.first?.query, ":settings")
    let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(command, "settings")
    state.opensInCurrentTab = true
    state.results = []
    state.selected = 0
    var search: String?
    state.choose = { search = $0.query }
    command = nil
    state.refresh()
    XCTAssertEqual(state.results.first?.query, "settings")
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertNil(command)
    XCTAssertEqual(search, "settings")
    state.query = ":settings"
    state.refresh()
    XCTAssertEqual(state.results.first?.query, ":settings")
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(command, "settings")
    XCTAssertTrue(PaletteSuggestions.actions(query: ":settings custom value", commands: state.commands()).isEmpty)
    let partial = PaletteSuggestions.results(query: "sett", tabs: [], profile: "default", active: nil, commands: state.commands())
    XCTAssertEqual(partial.first?.query, "sett")
  }

  @MainActor func testLongPromptWrapsAndExpandsInput() throws {
    let state = CommandPaletteState()
    var height: CGFloat = 0
    state.resize = { height = $0 }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.frame.size = NSSize(width: 640, height: 94)
    renderer.activateScreen()
    let shortHeight = height
    state.query = String(repeating: "Hide exaggerated headphone claims and keep concrete specifications. ", count: 8)
    state.refresh()
    let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    XCTAssertTrue(field.cell?.wraps == true)
    XCTAssertEqual(field.lineBreakMode, .byWordWrapping)
    XCTAssertGreaterThan(height, shortHeight + 80)
    XCTAssertEqual(field.stringValue, state.query)
  }

  @MainActor func testDoIsRecognizedWithoutBackendCommands() throws {
    for query in [":do", ":do+"] {
      let state = CommandPaletteState()
      state.query = query
      state.commands = { ["profile": "Window in a profile", "settings": "Settings window"] }
      var command: String?
      state.command = { command = $0 }
      let renderer = CommandPaletteRenderer(state: state)
      renderer.activateScreen()
      XCTAssertTrue(state.results.isEmpty) // The scope cards replace command suggestions.
      let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
      XCTAssertTrue(field.sendAction(field.action, to: field.target))
      XCTAssertEqual(command, String(query.dropFirst()))
    }
  }

  @MainActor func testModPromptSubmitsVisibleScopeWithoutWaitingForSuggestion() throws {
    let state = CommandPaletteState()
    state.modScope.reset(url: "https://example.com")
    state.modScope.choose("browser")
    state.query = ":do Add a tab organizer"
    var submitted: String?
    state.command = { submitted = $0 }
    state.dismiss = { state.modScope.freeze() }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.frame.size = NSSize(width: 640, height: 204)
    renderer.activateScreen()
    let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(submitted, "do Add a tab organizer")
    XCTAssertEqual(state.modScope.selected, "browser")
    if let directory = ProcessInfo.processInfo.environment["BOWSER_MODSMITH_RENDER"],
       let bitmap = renderer.bitmapImageRepForCachingDisplay(in: renderer.bounds) {
      renderer.layoutSubtreeIfNeeded()
      renderer.cacheDisplay(in: renderer.bounds, to: bitmap)
      try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("omnibar-scope.png"))
    }
  }

  @MainActor func testCreateModButtonPreservesTypedRequest() throws {
    let state = CommandPaletteState()
    state.query = "Add a notes sidebar"
    var command: String?
    var dismissed = false
    state.command = { command = $0 }
    state.dismiss = { dismissed = true }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    let button = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "palette-create-mod" })
    button.performClick(nil)
    XCTAssertTrue(dismissed)
    XCTAssertEqual(command, "new-mod Add a notes sidebar")
  }

  func testTaskCommandsDistinguishDraftsFromImmediateRunsAndPreserveModCommands() throws {
    for (command, kind, start, draft) in [
      ("task Export this table\nas CSV", "task", true, "Export this table\nas CSV"),
      ("task", "task", false, ""),
      ("new-task Export this table", "task", false, "Export this table"),
      ("do Add a sidebar", "mod", true, "Add a sidebar"),
      ("do+ Change the sidebar", "mod", true, "Change the sidebar"),
      ("new-mod Add a sidebar", "mod", false, "Add a sidebar")
    ] {
      let request = try XCTUnwrap(PaletteRequest(command: command))
      XCTAssertEqual(request.kind, kind)
      XCTAssertEqual(request.start, start)
      XCTAssertEqual(request.draft, draft)
    }
    for command in ["tasks", "taskboard open", "settings", "https://example.com/task"] {
      XCTAssertNil(PaletteRequest(command: command))
    }
  }

  @MainActor func testTaskActionIsDiscoverableAndTaskPromptSubmitsWithoutSearch() throws {
    for query in ["ask", ":ask", ":ask Export this table as CSV", ":task Export this table as CSV"] {
      let state = CommandPaletteState()
      state.modScope.reset(url: "https://example.com/report")
      state.query = query
      var command: String?
      state.command = { command = $0 }
      state.choose = { _ in XCTFail("A task must not navigate or search") }
      let renderer = CommandPaletteRenderer(state: state)
      renderer.activateScreen()
      if query == "ask" {
        XCTAssertEqual(state.results.first?.query, ":ask")
        let cell = try XCTUnwrap(renderer.tableView(NSTableView(), viewFor: nil, row: 0) as? NSTableCellView)
        XCTAssertEqual(cell.textField?.stringValue, "Ask Bowser…")
      } else {
        XCTAssertTrue(state.results.isEmpty)
      }
      let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
      XCTAssertTrue(field.sendAction(field.action, to: field.target))
      XCTAssertEqual(command, query.hasPrefix(":") ? String(query.dropFirst()) : query)
    }
  }

  @MainActor func testRunTaskButtonPreservesTypedRequestAndNavigationDefault() throws {
    let state = CommandPaletteState()
    state.query = "Export this table as CSV"
    var command: String?
    var dismissed = false
    state.command = { command = $0 }
    state.dismiss = { dismissed = true }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.frame.size = NSSize(width: 640, height: 146)
    renderer.activateScreen()
    XCTAssertEqual(state.results.first?.query, state.query)
    let button = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "palette-run-task" })
    XCTAssertFalse(button.isHidden)
    if let path = ProcessInfo.processInfo.environment["BOWSER_TASK_COMMAND_RENDER"] {
      renderer.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(renderer.bitmapImageRepForCachingDisplay(in: renderer.bounds))
      renderer.cacheDisplay(in: renderer.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
    button.performClick(nil)
    XCTAssertTrue(dismissed)
    XCTAssertEqual(command, "new-task Export this table as CSV")
  }

  @MainActor func testEmptyPaletteLabelsCurrentLockAndSelectsUnlockedRecentTab() throws {
    _ = NSApplication.shared
    let state = CommandPaletteState()
    let locked = CommandBar.TabCandidate(id: 91004, title: "Saved", url: "https://saved.test/", profile: "default")
    let recent = CommandBar.TabCandidate(id: 91005, title: "Other", url: "https://other.test/", profile: "default")
    SurfaceServices.shared.keptTabs.insert(locked.id)
    defer { SurfaceServices.shared.keptTabs.remove(locked.id) }
    state.active = locked.id
    state.tabs = { [locked, recent] }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    XCTAssertEqual(state.results[state.selected].tab?.id, recent.id)
    let row = try XCTUnwrap(state.results.firstIndex { $0.tab?.id == locked.id })
    let cell = try XCTUnwrap(renderer.tableView(NSTableView(), viewFor: nil, row: row))
    XCTAssertTrue(cell.accessibilityLabel()?.contains("Locked") == true)
    state.tabs = { [locked] }
    state.results = []
    state.selected = 0
    state.refresh()
    XCTAssertEqual(state.selected, -1)
    SurfaceServices.shared.keptTabs.remove(locked.id)
    state.refresh()
    XCTAssertFalse(state.results.contains { $0.tab?.id == locked.id })
  }

  @MainActor func testLockedTabsAreVisibleButRequireDeliberateSelection() throws {
    _ = NSApplication.shared
    let state = CommandPaletteState()
    let locked = CommandBar.TabCandidate(id: 91001, title: "Studio", url: "https://studio.test/post", profile: "default")
    SurfaceServices.shared.keptTabs.insert(locked.id)
    defer { SurfaceServices.shared.keptTabs.remove(locked.id) }
    state.tabs = { [locked] }
    state.query = "studio"
    var chosen: CommandPaletteState.Result?
    state.choose = { chosen = $0 }
    let renderer = CommandPaletteRenderer(state: state)
    renderer.activateScreen()
    let field = try XCTUnwrap(renderer.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    XCTAssertEqual(state.results.compactMap { $0.tab?.id }, [locked.id])
    XCTAssertNil(state.results[state.selected].tab)
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(chosen?.query, "studio")
    XCTAssertNil(chosen?.tab)
    XCTAssertTrue(renderer.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
    state.siteResults = [.init(id: "site", url: "https://studio.test/", title: "Studio", snippet: "", seen: Date(), image: nil)]
    state.refresh()
    XCTAssertEqual(state.results[state.selected].tab?.id, locked.id)
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(chosen?.tab?.id, locked.id)

    chosen = nil
    state.scope = .tabs
    state.results = []
    state.selected = 0
    state.refresh()
    XCTAssertEqual(state.selected, -1)
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertNil(chosen)
    XCTAssertTrue(renderer.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertEqual(chosen?.tab?.id, locked.id)
  }

  @MainActor func testAliasBypassesLockedTabAndPrefersUnlockedDuplicate() {
    let locked = CommandBar.TabCandidate(id: 91002, title: "Inbox", url: "https://mail.test/a", profile: "default")
    let other = CommandBar.TabCandidate(id: 91003, title: "Inbox", url: "https://mail.test/b", profile: "default")
    SurfaceServices.shared.keptTabs.insert(locked.id)
    defer { SurfaceServices.shared.keptTabs.remove(locked.id) }
    for current in [false, true] {
      let state = CommandPaletteState()
      state.opensInCurrentTab = current
      state.query = "webmail"
      state.tabs = { [locked] }
      let renderer = CommandPaletteRenderer(state: state)
      renderer.activateScreen()
      state.siteResults = [.init(id: "mail", url: "https://mail.test/", title: "Mail", snippet: "", seen: Date(), image: nil)]
      state.refresh()
      XCTAssertEqual(state.results[state.selected].history?.id, "mail")
      XCTAssertEqual(state.results.compactMap { $0.tab?.id }, [locked.id])
      state.tabs = { [locked, other] }
      state.refresh()
      XCTAssertEqual(state.results[state.selected].tab?.id, other.id)
      XCTAssertEqual(state.results.compactMap { $0.tab?.id }, [other.id, locked.id])
    }
  }

  @MainActor func testKeepCommandUsesCapturedTabAndOffersInverse() throws {
    _ = NSApplication.shared
    let owner = BrowserWindowController(profile: .defaultProfile)
    let bar = CommandBar.shared
    defer { bar.hide(); owner.window?.close() }
    let page = try XCTUnwrap(owner.activeTab)
    func editor(_ view: NSView) -> NSTextField? {
      if let field = view as? NSTextField, field.isEditable { return field }
      return view.subviews.lazy.compactMap(editor).first
    }
    func run(_ queries: [String], expecting command: String, beforeSubmit: () -> Void = {}) throws {
      bar.show(for: owner)
      let panel = try XCTUnwrap(NSApp.windows.first { $0 is NSPanel && ($0 as? BrowserOwnedPanel)?.browserOwner === owner })
      let field = try XCTUnwrap(editor(try XCTUnwrap(panel.contentView)))
      for query in queries {
        field.stringValue = query
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(bar.results.first?.query, command, query)
      }
      beforeSubmit()
      XCTAssertTrue(field.sendAction(field.action, to: field.target))
    }
    try run(["pin", "keep tab", ":keep", "keep"], expecting: ":keep") { _ = owner.openTab() }
    XCTAssertTrue(page.isKept)
    XCTAssertFalse(try XCTUnwrap(owner.activeTab).isKept)
    _ = owner.activateTab(id: page.webviewId)
    try run(["keep", "unpin", "allow tab to close", "unkeep"], expecting: ":unkeep")
    XCTAssertFalse(page.isKept)
    XCTAssertEqual(owner.tabs.count, 2)
  }

  @MainActor func testCommandBarTaskUsesPageCapturedWhenPaletteOpened() throws {
    let controller = BrowserWindowController(profile: .defaultProfile)
    let workspace = ModSmithWindow.shared.model
    let originalSend = workspace.send
    let originalConnected = workspace.connected
    defer {
      CommandBar.shared.hide()
      controller.window?.close()
      workspace.send = originalSend
      workspace.connected = originalConnected
    }
    workspace.send = { _ in }
    workspace.connected = { true }
    let target = try XCTUnwrap(controller.activeTab)
    target.restore(urlString: "https://example.com/report")
    CommandBar.shared.show(for: controller)
    // An unrelated tab change must not redirect the pending request.
    controller.openTab().restore(urlString: "https://other.test/")
    let panel = try XCTUnwrap(NSApp.windows.first { $0 is NSPanel && ($0 as? BrowserOwnedPanel)?.browserOwner === controller })
    func editor(_ view: NSView) -> NSTextField? {
      if let field = view as? NSTextField, field.isEditable { return field }
      return view.subviews.lazy.compactMap(editor).first
    }
    let field = try XCTUnwrap(editor(try XCTUnwrap(panel.contentView)))
    field.stringValue = "ask"
    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    XCTAssertTrue(field.sendAction(field.action, to: field.target))
    XCTAssertTrue(target.ask?.visible == true)
    XCTAssertEqual(target.ask?.host, "example.com")
    XCTAssertTrue(controller.activeTab === target)
    XCTAssertNotNil(controller.askHost)
  }

  @MainActor func testChoosingTabPreservesWebviewAndDoesNotOpenDuplicate() async throws {
    let controller = BrowserWindowController(profile: .defaultProfile)
    defer {
      CommandBar.shared.hide()
      controller.window?.close()
    }
    let original = try XCTUnwrap(controller.activeTab)
    let second = controller.openTab()
    second.webView.loadHTMLString(
      "<title>Inbox · Mail</title><p>Fixture</p>", baseURL: URL(string: "https://mail.example"))
    let third = controller.openTab()
    third.webView.loadHTMLString(
      "<title>Project notes</title><p>Fixture</p>", baseURL: URL(string: "https://notes.example"))
    for _ in 0..<100 {
      if third.webView.title == "Project notes" && second.webView.title == "Inbox · Mail" { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    controller.activateTab(id: original.webviewId)
    let existing = Set(NSApp.windows.map(\.windowNumber))
    CommandBar.shared.show(for: controller)
    let result = try XCTUnwrap(CommandBar.shared.results.first { $0.tab?.id == second.webviewId })
    if let path = ProcessInfo.processInfo.environment["BOWSER_COMMAND_RENDER"],
      let panel = NSApp.windows.first(where: {
        !existing.contains($0.windowNumber) && $0 is NSPanel
      }),
      let view = panel.contentView
    {
      view.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: path))
    }
    let count = controller.tabs.count
    CommandBar.shared.choose(result)
    XCTAssertTrue(controller.activeTab === second)
    XCTAssertEqual(controller.tabs.count, count)
  }
}
