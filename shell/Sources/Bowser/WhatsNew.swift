import AppKit
import SwiftUI

enum ReleaseNotes {
    struct Highlight: Identifiable {
        let id: String
        let title: String
        let detail: String
        // Last stable build without this change. Builds are UTC timestamps.
        let after: UInt64
    }

    // Newest first. Keep older entries for users who skip a release.
    static let highlights = [
        Highlight(id: "arrow.down.to.line", title: "Keep scrolling through Saved",
                  detail: "Saved now reads past the first screen on X. Scroll down in Bookmarks or Likes to import older posts without losing your place. Searches stay on your Mac.",
                  after: 20261230230354),
        Highlight(id: "bookmark.fill", title: "Find the posts you saved on your phone",
                  detail: "Connect X in Saved to import recent likes and bookmarks. Press ⌘K and type “saved: pocket computers” to search your local collection. Turn on semantic search to find posts by meaning.",
                  after: 20261230011909),
        Highlight(id: "stop.circle", title: "Close the tab, stop the video",
                  detail: "Closing a tab or window now stops its audio and video, including Picture in Picture. Switch tabs to keep listening in the background.",
                  after: 20261230011909),
        Highlight(id: "arrow.left.arrow.right", title: "Less flicker when switching tabs",
                  detail: "Switch to a page that just loaded and its title and address appear right away. The toolbar keeps its color until the new page’s color is ready.",
                  after: 20261230011909),
        Highlight(id: "moon.zzz", title: "Let idle reading tabs rest",
                  detail: "Clicking plain text or scrolling with the keyboard no longer keeps a tab awake. After 30 minutes, Bowser can put older tabs to sleep while keeping your four most recent tabs ready.",
                  after: 20261221201145),
        Highlight(id: "play.rectangle", title: "Keep videos playing while Watch checks X",
                  detail: "Each X check now runs separately and releases its graphics resources when it finishes, leaving room for videos in your tabs.",
                  after: 20261221201145),
        Highlight(id: "arrow.down.circle", title: "Keep your AI client open during updates",
                  detail: "Once you quit Bowser and saved apps, updates can finish even if your AI client keeps its MCP connection open.",
                  after: 20261221201145),
        Highlight(id: "rectangle.on.rectangle", title: "Keep the toolbar visible while sharing",
                  detail: "Capture Mode now stays off by default during window sharing. Press ⇧⌘H to hide the toolbar and profile, or turn on automatic Capture Mode in the View menu.",
                  after: 20261221201145),
        Highlight(id: "link", title: "Connect an AI client to one profile",
                  detail: "In Settings → MCP, let a local client read open tabs and page text. You can also let it open links and switch tabs. Revoke access anytime.",
                  after: 20261221154144),
        Highlight(id: "text.magnifyingglass", title: "Recall keeps saving text when memory runs low",
                  detail: "During a memory warning, Bowser pauses images and AI indexing while keeping text searchable. Recall now shows when it last saved a feed item.",
                  after: 20261221111615),
        Highlight(id: "bell", title: "Jump from an alert to the right tab",
                  detail: "Mods can link notifications to a page. Click to switch to its tab or open it in the profile that sent the alert.",
                  after: 20261220104725),
        Highlight(id: "pin", title: "Kept tabs stay put",
                  detail: "Bowser remembers which tabs you kept when it restores a session, even if the last restore was interrupted.",
                  after: 20261220104725),
        Highlight(id: "sparkles", title: "Catch up after an update",
                  detail: "See what changed the first time you open a new version. Revisit these notes anytime from the Bowser menu.",
                  after: 20261220104725),
        Highlight(id: "xmark.rectangle", title: "Close tabs right from ⌘K",
                  detail: "Select a tab and hold ⌘W as the bar fills. Release early to cancel, or click × to close immediately.",
                  after: 20261218174147)
    ]

    static func changes(since build: UInt64) -> [Highlight] {
        highlights.filter { build <= $0.after }
    }

    // The updater keeps the replaced bundle next to the new one. This lets
    // the first release with notes recognize upgrades from older versions.
    static func previousBuild(for bundle: URL) -> UInt64? {
        let url = bundle.appendingPathExtension("previous").appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "com.foxwiseai.bowser",
              info["BowserChannel"] as? String != "staging",
              let number = info["CFBundleVersion"] as? String else { return nil }
        return UInt64(number)
    }

    static func recordLaunch(build: UInt64, previous: @autoclosure () -> UInt64?,
                             defaults: UserDefaults) -> UInt64? {
        let key = "releaseNotes.highestStableBuild"
        guard build > 0 else { return nil }
        let last = defaults.string(forKey: key).flatMap(UInt64.init) ?? previous() ?? build
        defaults.set(String(max(last, build)), forKey: key)
        return last > 0 && last < build ? last : nil
    }
}

@MainActor
final class WhatsNewWindow {
    private(set) var panel: NSPanel?
    private var upgradedFrom: UInt64?

    func didLaunch(info: [String: Any]? = Bundle.main.infoDictionary,
                   siteApp: Bool = SiteAppConfiguration.current != nil,
                   defaults: UserDefaults = .standard) {
        guard !SourceBuildPolicy.community, !siteApp,
              info?["BowserChannel"] as? String == "stable",
              info?["BowserPreservedProduction"] as? Bool != true,
              let number = info?["CFBundleVersion"] as? String, let build = UInt64(number) else { return }
        upgradedFrom = ReleaseNotes.recordLaunch(build: build, previous: ReleaseNotes.previousBuild(for: Bundle.main.bundleURL),
                                                defaults: defaults)
        if upgradedFrom != nil { show(automatic: true) }
    }

    func show(automatic: Bool = false) {
        if let panel, panel.isVisible { panel.makeKeyAndOrderFront(nil); return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let changes = ReleaseNotes.changes(since: automatic ? (upgradedFrom ?? 0) : 0)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "What’s New in Bowser"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = false
        let content = NSHostingView(rootView: WhatsNewView(version: version, automatic: automatic,
            changes: Array((changes.isEmpty ? ReleaseNotes.highlights : changes).prefix(3)),
            recent: changes.isEmpty, dismiss: { [weak panel] in panel?.close() }))
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.center()
        self.panel = panel
        if automatic { panel.orderFront(nil) } else { panel.makeKeyAndOrderFront(nil) }
    }
}

private struct WhatsNewView: View {
    let version: String
    let automatic: Bool
    let changes: [ReleaseNotes.Highlight]
    let recent: Bool
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(automatic ? "Bowser updated" : "What’s New in Bowser").font(.title.bold())
                    Text("Version \(version)").foregroundStyle(.secondary)
                }
            }
            Divider()
            if recent { Text("Recent highlights").font(.headline) }
            ForEach(changes) { change in
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: change.id).font(.title2).foregroundStyle(Color.accentColor)
                        .frame(width: 26).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(change.title).font(.headline)
                        Text(change.detail).foregroundStyle(.secondary).lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Divider()
            HStack {
                Button("See all changes ↗") {
                    dismiss()
                    let url = BowserAPI.guide.deletingLastPathComponent().appendingPathComponent("changes")
                    (NSApp.delegate as? AppDelegate)?.openTab(url: url.absoluteString)
                }.buttonStyle(.link)
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.defaultAction).controlSize(.large)
            }
        }
        .padding(28).padding(.top, 8).frame(width: 440).fixedSize(horizontal: false, vertical: true)
    }
}
