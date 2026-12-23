import AppKit
import BowserSurfaceKit

/// Installs presentation functions only after the loader commits a generation.
@MainActor final class NativeUIRenderer: NSView, BrowserScreenActivating {
    private let model: NativeUIState
    init(state: NativeUIState) { model = state; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(state:)") }
    func activateScreen() {
        model.profileMenu = NativeUIPresentation.profileMenu
        model.modMenu = NativeUIPresentation.modMenu
        model.settingsItem = NativeUIPresentation.settingsItem
        model.settingsChanged()
        model.menus = NativeUIPresentation.menus
        model.alert = NativeUIPresentation.alert
        model.layout = WebsiteSplitRenderer.build
        model.layoutChanged()
        model.changed()
    }
}
@MainActor enum NativeUIPresentation {
    static func menus(_ context: NativeMenuContext) -> NativeMenus {
        var profileMenu: NSMenu?
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let about = appMenu.addItem(withTitle: "About " + (context.siteHost ?? "Bowser"), action: NSSelectorFromString("showAbout:"), keyEquivalent: "")
        about.target = context.target
        appMenu.addItem(.separator())
        if context.siteHost == nil {
            appMenu.addItem(withTitle: "Settings…", action: NSSelectorFromString("openSettings:"), keyEquivalent: ",")
            appMenu.addItem(withTitle: "Passwords & Passkeys…", action: NSSelectorFromString("browserPasswords:"), keyEquivalent: "").target = context.target
            let updates = appMenu.addItem(withTitle: Bundle.main.infoDictionary?["BowserChannel"] as? String == "staging" ? "Update Staging from Dev…" : "Check for Updates…", action: NSSelectorFromString("checkForUpdates:"), keyEquivalent: "")
            updates.target = context.targets["updates"]
        }
        appMenu.addItem(.separator())
        if context.siteHost != nil {
            let item = appMenu.addItem(withTitle: "Reset Website Notification Permissions…", action: NSSelectorFromString("resetPermissions:"), keyEquivalent: "")
            item.target = context.targets["notifications"]
        }
        appMenu.addItem(withTitle: "Quit " + (context.siteHost ?? "Bowser"), action: NSSelectorFromString("terminate:"), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        if context.siteHost != nil {
            fileMenu.addItem(withTitle: "Close Window", action: NSSelectorFromString("closeWindow:"), keyEquivalent: "w")
        } else {
        fileMenu.addItem(withTitle: "New Tab", action: NSSelectorFromString("newTab:"), keyEquivalent: "t")
        fileMenu.addItem(withTitle: "Open File…", action: NSSelectorFromString("openFile:"), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "New Window", action: NSSelectorFromString("newWindow:"), keyEquivalent: "n")
        let inItem = NSMenuItem(title: "New Window In", action: nil, keyEquivalent: "")
        let inMenu = NSMenu(title: "New Window In")
        inItem.submenu = inMenu
        fileMenu.addItem(inItem)
        profileMenu = inMenu

        fileMenu.addItem(withTitle: "Keep Tab", action: NSSelectorFromString("toggleKeepTab:"), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Close Tab", action: NSSelectorFromString("closeTab:"), keyEquivalent: "w")
        let closeWindowItem = fileMenu.addItem(
            withTitle: "Close Window", action: NSSelectorFromString("closeWindow:"), keyEquivalent: "w"
        )
        closeWindowItem.keyEquivalentModifierMask = [.command, .shift]
        }
        fileMenu.addItem(.separator())
        let saveResource = fileMenu.addItem(withTitle: "Save As…", action: NSSelectorFromString("saveResource:"), keyEquivalent: "s")
        saveResource.target = context.target
        fileMenu.addItem(withTitle: "Print…", action: NSSelectorFromString("printPage:"), keyEquivalent: "p").target = context.target
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: NSSelectorFromString("cut:"), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: NSSelectorFromString("copy:"), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: NSSelectorFromString("paste:"), keyEquivalent: "v")
        let pasteMatchingStyle = editMenu.addItem(withTitle: "Paste and Match Style", action: NSSelectorFromString("pasteAsPlainText:"), keyEquivalent: "v")
        pasteMatchingStyle.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "Select All", action: NSSelectorFromString("selectAll:"), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find in Page…", action: NSSelectorFromString("findInPage:"), keyEquivalent: "f")
        editMenu.addItem(withTitle: "Find Next", action: NSSelectorFromString("findNextMatch:"), keyEquivalent: "g")
        let findPrevious = editMenu.addItem(withTitle: "Find Previous", action: NSSelectorFromString("findPreviousMatch:"), keyEquivalent: "g")
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let viewMenuItem = NSMenuItem()
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Ask Bowser…", action: NSSelectorFromString("askBowser:"), keyEquivalent: "j")
        let modsmith = NSMenuItem(title: "Mods…", action: NSSelectorFromString("open:"), keyEquivalent: "")
        modsmith.target = context.targets["modsmith"]
        view.addItem(modsmith)
        let permissions = view.addItem(withTitle: "Website Permissions…", action: NSSelectorFromString("show:"), keyEquivalent: "")
        permissions.target = context.targets["permissions"]
        view.addItem(.separator())
        if context.siteHost == nil {
            let capture = view.addItem(withTitle: "Capture Mode", action: NSSelectorFromString("toggleCaptureMode:"), keyEquivalent: "h")
            capture.keyEquivalentModifierMask = [.command, .shift]
            capture.target = context.targets["capture"]
            let automaticAction = NSSelectorFromString("toggleAutomaticCaptureMode:")
            if capture.target?.responds(to: automaticAction) == true {
                let automatic = view.addItem(withTitle: "Auto-Enable Capture Mode While Sharing", action: automaticAction, keyEquivalent: "")
                automatic.target = capture.target
                automatic.toolTip = "Hide the toolbar and profile during SharePlay window sharing."
            }
            capture.toolTip = "Hide the toolbar and profile for screenshots or recordings. Press ⇧⌘H again to restore."
            view.addItem(.separator())
        }
        view.addItem(withTitle: "Reload Page", action: NSSelectorFromString("reloadPage:"), keyEquivalent: "r")
        let hardReload = view.addItem(withTitle: "Reload Page from Origin", action: NSSelectorFromString("hardReloadPage:"), keyEquivalent: "r")
        hardReload.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(.separator())
        view.addItem(withTitle: "Actual Size", action: NSSelectorFromString("actualSize:"), keyEquivalent: "0")
        view.addItem(withTitle: "Zoom In", action: NSSelectorFromString("zoomIn:"), keyEquivalent: "+")
        view.addItem(withTitle: "Zoom Out", action: NSSelectorFromString("zoomOut:"), keyEquivalent: "-")
        view.addItem(.separator())
        let fullScreen = view.addItem(
            withTitle: "Enter Full Screen",
            action: NSSelectorFromString("toggleFullScreen:"),
            keyEquivalent: "f"
        )
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        let pip = view.addItem(withTitle: "Picture in Picture", action: NSSelectorFromString("togglePictureInPicture:"), keyEquivalent: "p")
        pip.target = context.target
        pip.keyEquivalentModifierMask = [.command, .option]
        let freeform = view.addItem(withTitle: "Freeform Picture in Picture", action: NSSelectorFromString("toggleFreeformPiP:"), keyEquivalent: "p")
        freeform.target = context.target
        freeform.keyEquivalentModifierMask = [.command, .option, .shift]
        viewMenuItem.submenu = view
        mainMenu.addItem(viewMenuItem)


        let goMenuItem = NSMenuItem()
        let goMenu = NSMenu(title: "Go")
        goMenu.addItem(withTitle: "Back", action: NSSelectorFromString("goBack:"), keyEquivalent: "[")
        goMenu.addItem(withTitle: "Forward", action: NSSelectorFromString("goForward:"), keyEquivalent: "]")

        if context.siteHost == nil {
            goMenu.addItem(withTitle: "Command Bar", action: NSSelectorFromString("focusOmnibarAction:"), keyEquivalent: "k")
            goMenu.addItem(withTitle: "Open Location", action: NSSelectorFromString("openLocationAction:"), keyEquivalent: "l")
            let history = goMenu.addItem(withTitle: "Search History…", action: NSSelectorFromString("openHistory:"), keyEquivalent: "y")
            history.target = context.target
            goMenu.addItem(withTitle: "Watch…", action: NSSelectorFromString("openWatch:"), keyEquivalent: "").target = context.target
            let archive = goMenu.addItem(withTitle: "Archived Tabs…", action: NSSelectorFromString("openArchivedTabs:"), keyEquivalent: "")
            archive.target = context.target
        }
        let copyURLItem = goMenu.addItem(
            withTitle: "Copy URL", action: NSSelectorFromString("copyCurrentURL:"), keyEquivalent: "c"
        )
        copyURLItem.keyEquivalentModifierMask = [.command, .shift]
        goMenu.addItem(.separator())
        if context.siteHost == nil {
        let previousItem = goMenu.addItem(
            withTitle: "Previous Tab", action: NSSelectorFromString("previousTab:"), keyEquivalent: "["
        )
        previousItem.keyEquivalentModifierMask = [.command, .shift]
        let nextItem = goMenu.addItem(
            withTitle: "Next Tab", action: NSSelectorFromString("nextTabInOrder:"), keyEquivalent: "]"
        )
        nextItem.keyEquivalentModifierMask = [.command, .shift]
        let lastItem = goMenu.addItem(withTitle: "Last Focused Tab",
            action: NSSelectorFromString("lastFocusedTab:"), keyEquivalent: "\t")
        lastItem.keyEquivalentModifierMask = .control
        }
        if context.siteHost != nil {
            for action in context.siteActions {
                let item = goMenu.addItem(withTitle: action, action: NSSelectorFromString("runMenuAction:"), keyEquivalent: "")
                item.target = context.targets["siteCommands"]
                item.representedObject = action
            }
        }
        goMenuItem.submenu = goMenu
        mainMenu.addItem(goMenuItem)

        // A real Window menu: Minimize/Zoom, cycling, and AppKit's own list
        // of open windows (one per profile, typically) via windowsMenu.
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: NSSelectorFromString("performMiniaturize:"), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: NSSelectorFromString("performZoom:"), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Cycle Through Windows", action: NSSelectorFromString("cycleWindowsForward:"), keyEquivalent: "`")
        let back = windowMenu.addItem(withTitle: "Cycle Back Through Windows", action: NSSelectorFromString("cycleWindowsBackward:"), keyEquivalent: "`")
        back.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(.separator())
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        return NativeMenus(main: mainMenu, windows: windowMenu, profiles: profileMenu, mods: view)
    }
    static func alert(_ kind: String, _ values: [String: String]) -> NSAlert {
        let alert = NSAlert()
        let title: String, detail: String, buttons: [String]
        switch kind {
        case "media-permission":
            title = "Allow \(values["devices"] ?? "media") access?"
            detail = "\(values["origin"] ?? "This site") wants to use your \(values["devices"] ?? "devices")."
            buttons = ["Allow Once", "Always Allow", "Block", "Cancel"]
        case "external":
            let name = values["name"] ?? "application"
            title = "Open \(name)?"; detail = "\(values["source"] ?? "This website") wants to open a link in \(name)."
            buttons = ["Cancel", "Open"]
        case "profile-discard":
            title = "Discard unsaved profile changes?"; detail = "Your changes to this profile haven’t been saved."
            buttons = ["Discard Changes", "Keep Editing"]
        case "backend-start":
            title = "Bowser couldn’t start its backend"; detail = "Tabs and mods need the backend. Details are in \(values["log"] ?? "brain.log")."
            buttons = ["Retry", "Quit Bowser"]
        case "pip-unavailable":
            title = "Picture in Picture unavailable"
            detail = "Play a supported video on this page, then try again. Videos in some embedded players may need their own Picture in Picture control."
            buttons = ["OK"]
        case "notification-reset":
            title = "Reset website notification permissions?"
            detail = "Websites in this app will ask again. macOS notification settings remain in System Settings."
            buttons = ["Reset", "Cancel"]
        case "notification-permission":
            title = "Allow notifications from \(values["origin"] ?? "this website")?"
            detail = "This website can send notifications while this app is running. You can turn them off in Notification Settings."
            buttons = ["Allow", "Don't Allow"]
        case "update-available":
            title = "Bowser \(values["version"] ?? "") is available"
            detail = "Download now? The update will activate after Bowser and its saved apps quit."
            buttons = ["Download Update", "Later"]
        default: title = values["text"] ?? "Bowser"; detail = ""; buttons = ["OK"]
        }
        alert.messageText = title; alert.informativeText = detail
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert
    }
}

@MainActor extension NativeUIPresentation {
    static func profileMenu(_ menu: NSMenu, _ entries: [[String: Any]]) {
        menu.removeAllItems()
        for entry in entries {
            let item = NSMenuItem(title: entry["label"] as? String ?? "", action: NSSelectorFromString("newWindowInProfile:"), keyEquivalent: "")
            item.representedObject = entry["id"]
            if let image = (entry["portrait"] as? NSImage)?.copy() as? NSImage {
                image.size = NSSize(width: 20, height: 20); item.image = image
            } else if let color = entry["color"] as? NSColor {
                item.image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
                    color.setFill(); NSBezierPath(ovalIn: rect).fill(); return true
                }
            }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "New Profile…", action: NSSelectorFromString("showProfiles"), keyEquivalent: ""))
    }
    static func modMenu(_ menu: NSMenu, _ entries: [[String: Any]]) {
        for item in menu.items where item.tag == 777 { menu.removeItem(item) }
        guard !entries.isEmpty else { return }
        let separator = NSMenuItem.separator(); separator.tag = 777; menu.addItem(separator)
        for entry in entries {
            let item = NSMenuItem(title: entry["title"] as? String ?? "", action: NSSelectorFromString("modMenuClick:"), keyEquivalent: entry["key"] as? String ?? "")
            item.tag = 777; item.representedObject = entry["id"]
            if let checked = entry["checked"] as? Bool { item.state = checked ? .on : .off }
            menu.addItem(item)
        }
    }
    static func settingsItem(_ section: SettingsSection, _ target: NSObject) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier(section.id))
        item.label = section.title; item.paletteLabel = section.title
        let symbol = ["websites": "globe", "settings": "gearshape", "profiles": "person.crop.rectangle", "mods": "puzzlepiece.extension", "history": "clock.arrow.circlepath", "mcp": "link"][section.id] ?? "slider.horizontal.3"
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: section.title)
        item.target = target; item.action = NSSelectorFromString("selectToolbarSection:")
        return item
    }
}
