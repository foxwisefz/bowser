import AppKit

/// The profile belongs to the sender. A notification may outlive its mod,
/// an app launch, or even the profile itself.
struct ModDestination: Equatable, Sendable {
    let url: String
    let profile: String
    let store: UUID

    @MainActor init?(url: String?, profile: String?) {
        guard let url, url.utf8.count <= 8192, !url.contains("\\"),
              let target = URL(string: url, encodingInvalidCharacters: false),
              ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
              let host = target.host, !host.isEmpty, target.user == nil, target.password == nil,
              let owner = Profile.all.first(where: { $0.id == profile }) else { return nil }
        self.url = target.absoluteString
        self.profile = owner.id
        store = Profile.storeUUID(id: owner.id, uuid: owner.uuid)
    }

    var userInfo: [String: String] {
        ["modURL": url, "modProfile": profile, "modStore": store.uuidString]
    }

    @MainActor init?(userInfo: [AnyHashable: Any]) {
        self.init(url: userInfo["modURL"] as? String, profile: userInfo["modProfile"] as? String)
        guard userInfo["modStore"] as? String == store.uuidString else { return nil }
    }

    @MainActor func open(in app: AppDelegate) {
        guard SiteAppConfiguration.current == nil,
              let owner = Profile.all.first(where: { $0.id == profile }),
              Profile.storeUUID(id: owner.id, uuid: owner.uuid) == store else { return }
        let windows = BrowserWindowController.all.filter { $0.profile.id == profile }
        guard windows.allSatisfy({ Profile.storeUUID(id: profile, uuid: $0.profile.uuid) == store }) else { return }
        // Prefer the already selected copy. Never redirect an unrelated tab.
        for window in windows where window.activeTab?.currentURLString == url {
            window.focusWindow()
            return
        }
        for window in windows {
            if let tab = window.tabs.first(where: { $0.currentURLString == url }) {
                window.activate(tab)
                window.focusWindow()
                return
            }
        }
        let tab = app.openTab(url: url, profile: profile)
        BrowserWindowController.host(of: tab.webviewId)?.focusWindow()
    }
}
