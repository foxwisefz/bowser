import AppKit
import WebKit

@MainActor final class ListLearning {
    static let shared = ListLearning()
    private weak var started: EngineView?
    private var initial: LearnedList.Snapshot?
    private var initialURL: URL?
    private var expiry: Task<Void, Never>?
    private let library = ListLibrary.shared

    func teaching(_ tab: EngineView?) -> Bool { tab != nil && started === tab }

    private func reset() {
        expiry?.cancel()
        if let web = started?.webView, web.url?.host == initialURL?.host {
            web.evaluateJavaScript("globalThis.__bowserDemo?.stop()", in: nil, in: .defaultClient) { _ in }
        }
        started = nil
        initial = nil
        initialURL = nil
    }

    func command(_ command: String, owner: BrowserWindowController) {
        guard let tab = owner.activeTab, tab.usesPersistentDataStore else { return }
        if command == "learned" { manage(owner.profile); return }
        if command == "stop-learning" { reset(); return }
        Task { [weak owner, weak tab] in
            guard let owner, let tab, owner.activeTab === tab, let page = tab.webView.url,
                  LearnedList.permitted(page, from: page) else { return self.report(Failure.unsafe) }
            do {
                let snapshot = try await LearnedList.inspect(tab.webView)
                guard tab === owner.activeTab, page == tab.webView.url else { throw Failure.changed }
                if command == "teach" {
                    self.reset()
                    tab.webView.evaluateJavaScript(LearnedList.begin, in: nil, in: .defaultClient) { _ in }
                    self.started = tab
                    self.initial = snapshot
                    self.initialURL = page
                    self.expiry = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(180)) } catch { return }
                        self?.reset()
                    }
                    let alert = NSAlert()
                    alert.messageText = "Show Bowser the list you want"
                    alert.informativeText = "Apply filters in this tab. When the list is ready, press ⌘K and choose Learn. Bowser compares the two views and recent network activity. The starting sample expires in three minutes."
                    alert.addButton(withTitle: "Continue")
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() != .alertFirstButtonReturn { self.reset() }
                    return
                }
                var lists = snapshot.lists
                var context = ""
                var demonstration = false
                if self.teaching(tab), let initial = self.initial, let original = self.initialURL {
                    self.reset()
                    guard original.host == page.host else { throw Failure.changed }
                    let changed = lists.filter { list in
                        !initial.lists.contains { $0.key == list.key && $0.rows == list.rows }
                    }
                    guard !changed.isEmpty else { throw Failure.unchanged }
                    lists = changed
                    demonstration = true
                    if snapshot.interacted {
                        context = "Found \(changed.count) changed list(s) and \(snapshot.activity) site requests after your last interaction.\n\n"
                    }
                }
                guard !lists.isEmpty else { throw Failure.missing }
                let alert = NSAlert()
                alert.messageText = "Learn a live list"
                alert.informativeText = context + "Save this address, list layout, visible filters and verified JSON read addresses and fields in " + owner.profile.name +
                    ". Bowser checks a fresh copy before saving.\n\n" + page.absoluteString
                let picker = NSPopUpButton(frame: .zero, pullsDown: false)
                for (i,list) in lists.enumerated() {
                    picker.addItem(withTitle: "\(i+1). \(list.heading) · \(list.rows.count) links · \(list.rows[0].title.prefix(42))")
                }
                let heading = lists.count == 1 ? String(lists[0].heading.prefix(50)) : ""
                let taken = self.library.lists(owner.profile.siteAccount).contains { $0.matches(heading) }
                let name = NSTextField(string: taken || BitbucketReads.matches(heading) ? "" : heading)
                name.placeholderString = "Name your command, e.g. My open issues"
                name.setAccessibilityLabel("Command name")
                let stack = NSStackView(views: [picker,name])
                stack.orientation = .vertical
                stack.alignment = .leading
                for field in [picker, name] { field.widthAnchor.constraint(equalToConstant: 380).isActive = true }
                let feed = demonstration && page.query != nil ? nil : snapshot.feeds.first
                let useFeed = NSButton(checkboxWithTitle: "Verify the site’s public JSON feed", target: nil, action: nil)
                if let feed {
                    stack.addArrangedSubview(useFeed)
                    let label = NSTextField(wrappingLabelWithString: feed.absoluteString)
                    label.widthAnchor.constraint(equalToConstant: 380).isActive = true
                    stack.addArrangedSubview(label)
                }
                stack.frame.size = stack.fittingSize
                alert.accessoryView = stack
                alert.addButton(withTitle: "Verify and save")
                alert.addButton(withTitle: "Cancel")
                alert.window.initialFirstResponder = name
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (2...50).contains(title.count), !title.hasPrefix(":"), !BitbucketReads.matches(title),
                      !["recall","watch","keep","unkeep","learn","learned","teach","stop-learning"].contains(title.lowercased())
                else { throw Failure.name }
                let account = owner.profile.siteAccount
                let selected = lists[picker.indexOfSelectedItem]
                guard let window = owner.window, page == tab.webView.url else { throw Failure.changed }
                let verification = Task {
                    try await self.library.verify(selected, page: page, name: title,
                        store: tab.webView.configuration.websiteDataStore, feed: useFeed.state == .on ? feed : nil)
                }
                let progress = NSAlert()
                progress.messageText = "Verifying “\(title)”"
                progress.informativeText = "Comparing the links with a fresh copy of this page."
                progress.addButton(withTitle: "Cancel")
                progress.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn { verification.cancel() }
                }
                let outcome = await verification.result
                if progress.window.sheetParent === window { window.endSheet(progress.window) }
                guard !verification.isCancelled else { return }
                let recipe = try outcome.get()
                guard owner.activeTab === tab, page == tab.webView.url, owner.profile.siteAccount == account else { throw Failure.changed }
                try self.library.save(recipe, account: account)
                let done = NSAlert()
                done.messageText = "⌘K  " + title
                done.informativeText = recipe.operation?.direct != nil ? "Bowser verified a direct JSON read using this profile’s web session." : recipe.feed == nil ? "Verified against the signed-in page. Bowser will read it again when you run this command." : "Verified against the website and its JSON feed. Bowser will use the feed first."
                if let query = ListVariant.prompt(for: recipe, lists: self.library.lists(account)) {
                    done.informativeText += "\n\nYou can now combine filters. Try “" + query + "” in ⌘K."
                }
                done.runModal()
            } catch { self.report(error) }
        }
    }

    private typealias Failure = ListLibrary.Failure
    private func report(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t learn this list"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func manage(_ profile: Profile) {
        let lists = library.lists(profile.siteAccount)
        let alert = NSAlert()
        alert.messageText = "Learned lists · " + profile.name
        if lists.isEmpty {
            alert.informativeText = "Open a list and choose Learn in ⌘K to save your first command."
            alert.runModal()
            return
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 410, height: 28), pullsDown: false)
        for item in lists {
            let state = item.needsReview ? "Check source" : item.operation?.direct != nil ? "Direct read" : (item.automatic == true ? "Auto-learned" : (item.feed == nil ? "Page" : "JSON"))
            picker.addItem(withTitle: "\(item.name) · \(item.page.host ?? "") · \(state) · \(item.runs) runs")
        }
        alert.accessoryView = picker
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Forget…")
        if alert.runModal() == .alertSecondButtonReturn {
            let item = lists[picker.indexOfSelectedItem]
            let confirm = NSAlert()
            confirm.messageText = "Forget “\(item.name)”?"
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: "Forget")
            if confirm.runModal() == .alertSecondButtonReturn {
                do { try ListSuggestions.shared.forget(item, account: profile.siteAccount) }
                catch { report(error) }
            }
        }
    }
}
