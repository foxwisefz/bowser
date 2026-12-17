import AppKit
import WebKit

/// Session-only. Keep WebKit's back/forward state without retaining a live page.
@MainActor final class ClosedTabs {
    static let shared = ClosedTabs()

    private struct Entry {
        let profile: Profile
        let url: String
        let interaction: Any?
        let zoom: CGFloat
        let index: Int
        weak var owner: BrowserWindowController?
    }
    private var entries: [Entry] = []

    func remember(_ tab: EngineView, at index: Int, in owner: BrowserWindowController) {
        guard SiteAppConfiguration.current == nil, !tab.isKept, tab.usesPersistentDataStore,
              let url = tab.currentURLString,
              url == EngineView.historyURL || ["http", "https", "file"].contains(URL(string: url)?.scheme?.lowercased() ?? "")
        else { return }
        entries.append(Entry(profile: owner.profile, url: url, interaction: tab.closedInteraction,
                             zoom: tab.webView.pageZoom, index: index, owner: owner))
        if entries.count > 20 { entries.removeFirst() }
    }

    func undo(in host: BrowserWindowController?) -> Bool {
        guard let index = entries.lastIndex(where: {
            guard let host else { return true }
            return $0.profile.id == host.profile.id && $0.profile.uuid == host.profile.uuid
        }) else { return false }
        let entry = entries[index]
        let tab: EngineView
        if let host {
            let neighbor = entry.owner === host && entry.index < host.tabs.count ? host.tabs[entry.index] : nil
            tab = host.openTab(append: true)
            if let neighbor { _ = host.moveTab(id: tab.webviewId, relativeTo: neighbor.webviewId, after: false) }
        } else {
            guard BrowserWindowController.all.isEmpty,
                  let profile = Profile.all.first(where: { $0.id == entry.profile.id && $0.uuid == entry.profile.uuid })
            else { return false }
            let window = BrowserWindowController(profile: profile)
            window.window?.makeKeyAndOrderFront(nil)
            guard let first = window.activeTab else { return false }
            tab = first
        }
        entries.remove(at: index)
        tab.webView.pageZoom = entry.zoom
        if let interaction = entry.interaction {
            tab.webView.interactionState = interaction
        } else {
            tab.load(urlString: entry.url)
        }
        SurfaceManager.shared.pulseDock()
        return true
    }
}
