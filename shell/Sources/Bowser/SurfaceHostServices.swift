import AppKit
import SwiftUI
import BowserSurfaceKit

@MainActor enum SurfaceHostServices {
    private static var configured = false
    static func configure() {
        guard !configured else { return }; configured = true
        SurfaceServices.shared.emit = { message in
            if message["event"] as? String == "surface", message["surface"] as? String == "edge_dock",
               message["id"] as? String == "select",
               let value = message["value"], let id = UInt64(String(describing: value)),
               let host = BrowserWindowController.host(of: id) {
                host.pendingTabLesson = id
                host.pendingTabLessonPoint = NSEvent.mouseLocation
                host.focusWindow()
            }
            if message["event"] as? String == "surface_dismiss", let id = message["surface"] as? String {
                SurfaceManager.shared.dismiss(id: id)
            } else { BrainBridge.shared.send(message) }
        }
        SurfaceServices.shared.tabSnapshot = { id in
            guard let tab = EngineView.live[id] else { return nil }
            return SurfaceTabSnapshot(icon: tab.faviconPath.flatMap { NSImage(contentsOfFile: $0) },
                canExport: ["http", "https"].contains(tab.currentURLString.flatMap(URL.init(string:))?.scheme ?? ""))
        }
        SurfaceServices.shared.toggleKeepTab = { id in
            guard let tab = EngineView.live[id] else { return }
            tab.setKept(!tab.isKept)
        }
        SurfaceServices.shared.closeTab = { id in
            guard EngineView.live[id]?.isKept == false else { return false }
            guard let host = BrowserWindowController.host(of: id) else { return false }
            host.closeTab(id: id); return true
        }
        SurfaceServices.shared.canMoveTab = { id, target in
            let kept = SurfaceServices.shared.keptTabs
            guard id != target, kept.contains(id) == kept.contains(target),
                  let host = BrowserWindowController.host(of: id) else { return false }
            return host === BrowserWindowController.host(of: target)
        }
        SurfaceServices.shared.moveTab = { id, target, after in
            guard SurfaceServices.shared.canMoveTab(id, target) else { return false }
            return BrowserWindowController.host(of: id)?.moveTab(id: id, relativeTo: target, after: after) == true
        }
        SurfaceServices.shared.exportTab = { id in
            guard let tab = EngineView.live[id], let url = tab.currentURLString.flatMap(URL.init(string:)) else { throw CocoaError(.fileNoSuchFile) }
            return try TabAppBundle.installed.export(url: url, profile: tab.profileId,
                icon: tab.faviconICNSPath.map { URL(fileURLWithPath: $0) })
        }
        SurfaceServices.shared.edgeDragging = { SurfaceManager.shared.setEdgeDragging("edge_dock", $0) }
        SurfaceServices.shared.portrait = { name, size in
            guard let character = ProfileCharacter(rawValue: name) else { return AnyView(EmptyView()) }
            return AnyView(ProfileCharacterPortrait(character: character, size: size))
        }
        profiles(Profile.all)
    }
    static func profiles(_ profiles: [Profile]) {
        SurfaceServices.shared.profiles = profiles.map {
            SurfaceProfile(id: $0.id, name: $0.name, tint: $0.tint, icon: $0.icon, avatar: $0.character)
        }
    }
}
