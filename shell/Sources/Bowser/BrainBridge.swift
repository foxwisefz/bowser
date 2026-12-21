import AppKit
import BackendRuntime
import WebKit

/// Swift-native implementation of the brain protocol (ADR 0008): a Unix
/// socket listener at ~/.bowser/brain.sock speaking {packet,4}-framed JSON —
/// byte-compatible with the old Rust host, so the Elixir brain is unchanged.
///
/// Socket I/O runs on a dedicated thread; every message is handled on the
/// main actor where WebKit lives. One brain connection at a time; the brain
/// reconnects freely.
@MainActor
final class BrainBridge {
    static let shared = BrainBridge()
    /// Stable across backend reconnects, different for every native launch.
    private let engineSessionID = UUID().uuidString

    lazy var resources = NativeResources(session: engineSessionID)

    private var connection: SocketFrameWriter?

    func start() {
        let dir = SiteAppConfiguration.current?.home ?? BowserPaths.home
        do {
            try PrivateIPC.prepareDirectory(dir)
        } catch {
            NSLog("Bowser: refusing to start brain IPC in an insecure directory")
            return
        }
        let path = dir.appendingPathComponent("brain.sock").path

        Self.spawnListener(self, path: path)
    }

    /// The listener thread is spawned from a NONISOLATED context: a closure
    /// formed inside a @MainActor method inherits main-actor isolation, and
    /// Swift's strict executor checks (on for a real app bundle; lenient for
    /// the bare dev binary) trap the moment it runs on the detached thread —
    /// SIGTRAP on every launch of the installed Bowser.app.
    nonisolated private static func spawnListener(_ bridge: BrainBridge, path: String) {
        Thread.detachNewThread {
            bridge.listenLoop(path: path)
        }
    }

    // MARK: - Outbound

    var isConnected: Bool { connection?.isOpen == true }

    func send(_ message: [String: Any]) {
        guard let connection else { return }
        send(message, over: connection)
    }

    private func send(_ message: [String: Any], over writer: SocketFrameWriter) {
        guard connection === writer, writer.isOpen else { return }
        // A deliberate quit flushes the earlier events before app_quit.
        if BackendLifecycle.shared.isQuitting, message["op"] as? String == "event" { return }
        do {
            try writer.sendJSON(message)
        } catch {
            NSLog("Bowser: could not send brain message: %@", String(describing: error))
        }
    }

    // MARK: - Socket thread

    nonisolated private func listenLoop(path: String) {
        unlink(path)
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            NSLog("Bowser: brain socket() failed")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let copied = path.withCString { src -> Bool in
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
            guard strlen(src) <= maxLen else { return false }
            withUnsafeMutablePointer(to: &addr.sun_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
                    _ = strcpy(dst, src)
                }
            }
            return true
        }
        guard copied else {
            NSLog("Bowser: socket path too long")
            close(listenFD)
            return
        }

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, chmod(path, 0o600) == 0, listen(listenFD, 1) == 0 else {
            NSLog("Bowser: brain socket bind/listen failed")
            close(listenFD)
            return
        }
        NSLog("Bowser: brain socket listening at \(path)")

        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else {
                NSLog("Bowser: brain accept failed")
                break
            }
            guard PrivateIPC.permitsPeer(fd) else {
                close(fd)
                continue
            }
            serveConnection(fd)
            NSLog("Bowser: brain disconnected")
        }
        close(listenFD)
    }

    nonisolated func serveConnection(_ fd: Int32) {
        let writer = SocketFrameWriter(fd: fd)
        DispatchQueue.main.async {
            self.connection = writer
            if writer.isOpen { self.sendHello() }
        }
        readLoop(fd: fd, writer: writer)
        writer.finishReading()
        DispatchQueue.main.async {
            if self.connection === writer { self.connection = nil }
        }
    }

    nonisolated private func readLoop(fd: Int32, writer: SocketFrameWriter) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 16)

        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            buffer.append(contentsOf: chunk[0..<n])

            var offset = buffer.startIndex
            while buffer.endIndex - offset >= 4 {
                let start = offset + 4
                let length = buffer[offset..<start].reduce(0) { ($0 << 8) | Int($1) }
                guard length <= SocketFrameWriter.maximumPayloadBytes else { return }
                guard buffer.endIndex - start >= length else { break }
                offset = start + length
                let payload = buffer.subdata(in: start..<offset)

                // Data is Sendable; parse on the main actor where handling lives.
                DispatchQueue.main.async {
                    guard self.connection === writer else { return }
                    if let object = try? JSONSerialization.jsonObject(with: payload),
                       let message = object as? [String: Any] {
                        // The relay closes immediately after quit_ready. Honor
                        // that final complete frame even if EOF arrived first.
                        guard writer.isOpen || message["op"] as? String == "quit_ready" else { return }
                        self.handle(message, reply: self.replySender())
                    } else {
                        NSLog("Bowser: bad JSON from brain")
                    }
                }
            }
            if offset != buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<offset) }
        }
    }

    // MARK: - Protocol (main actor)

    private func sendHello() {
        let ordered = BrowserWindowController.orderedTabIDs
        let owned = Set(ordered)
        let ids = ordered + EngineView.live.keys.filter { !owned.contains($0) }.sorted()
        let tabs: [[String: Any]] = ids.map { id in
            var tab: [String: Any] = ["id": id]
            // Never box an Optional into JSON — JSONSerialization rejects it
            // and the whole hello silently dies.
            if let url = EngineView.live[id]?.currentURLString {
                tab["url"] = url
            } else {
                tab["url"] = NSNull()
            }
            // Live title too: an already-loaded page will never fire another
            // title_changed, so hello is the only chance to learn it.
            if let title = EngineView.live[id]?.currentTitle, !title.isEmpty {
                tab["title"] = title
            }
            if let favicon = EngineView.live[id]?.faviconPath {
                tab["favicon"] = favicon
            }
            if let view = EngineView.live[id] {
                tab["profile"] = view.profileId
                if view.isKept {
                    tab["kept"] = true
                    tab["keep_id"] = view.keepID
                }
                tab["last_active_at"] = Int(view.lastVisibleAt.timeIntervalSince1970)
            }
            return tab
        }
        var hello: [String: Any] = ["op": "hello", "v": 1, "webviews": ids, "tabs": tabs,
                                    "engine_session_id": engineSessionID]
        hello["deferred_restore"] = true
        hello["resources"] = resources.snapshot()
        hello["engine_build_id"] = EngineBuild.identifier
        hello["engine_binary"] = Bundle.main.executableURL?.path
        if let active = (NSApp.delegate as? AppDelegate)?.currentWebviewId {
            hello["active"] = active
        }
        send(hello)
    }

    private func resolve(_ requested: UInt64) -> EngineView? {
        if requested != 0, let view = EngineView.live[requested] { return view }
        return EngineView.live.keys.min().flatMap { EngineView.live[$0] }
    }

    /// Numeric request IDs can repeat after a reconnect. WebKit and saved-app
    /// callbacks retain a sender for the peer that issued the request.
    func replySender() -> @MainActor ([String: Any]) -> Void {
        let writer = connection
        return { [weak self, weak writer] response in
            guard let writer else { return }
            self?.send(response, over: writer)
        }
    }

    private func handle(_ message: [String: Any], reply: @escaping @MainActor ([String: Any]) -> Void) {
        let op = message["op"] as? String ?? ""
        var requested = UInt64(message["webview"] as? Int ?? 0)
        if let profile = message["profile"] as? String, message["webview"] != nil, op != "set_user_content" {
            if requested == 0 { requested = EngineView.live.values.first(where: { $0.profileId == profile })?.webviewId ?? 0 }
            guard requested != 0, EngineView.live[requested]?.profileId == profile else { return }
        }

        switch op {
        case "resource_policy":
            guard message["version"] as? Int == 1, message["session"] as? String == engineSessionID,
                  let rules = message["navigation"] as? [[String: Any]] else { return }
            _ = NavigationPolicy.shared.update(rules)
        case "resource_ready": resources.ready()
        case "resource_decision": resources.decide(message)
        case "resource_snapshot":
            reply(["op": "resource_result", "snapshot": resources.snapshot()])
        case "resource_command":
            let result = resources.apply(message)
            reply(["op": "resource_result", "result": result, "snapshot": resources.snapshot()])
        case "quit_ready":
            BackendLifecycle.shared.quitAcknowledged = true

        case "navigate":
            guard let url = message["url"] as? String, let view = resolve(requested) else { return }
            view.restoreKeep(from: message)
            if let seconds = message["last_active_at"] as? Int { view.restoreLastActiveAt(Double(seconds)) }
            view.load(urlString: url)

        case "reload":
            resolve(requested)?.reloadPage()

        case "mod_notification":
            guard let id = message["id"] as? Int else { return }
            let destination = ModDestination(url: message["url"] as? String, profile: message["profile"] as? String)
            guard message["url"] == nil || destination != nil,
                  let title = message["title"] as? String, let body = message["body"] as? String,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  title.utf8.count <= 256, body.utf8.count <= 4096 else {
                reply(["op": "js_result", "id": id, "ok": false, "value": "invalid_notification"])
                return
            }
            Task { @MainActor in
                do {
                    let allowed = try await SiteAppNotifications.shared.sendModNotification(title: title, body: body, destination: destination)
                    if allowed {
                        reply(["op": "js_result", "id": id, "ok": true, "value": true])
                    } else {
                        reply(["op": "js_result", "id": id, "ok": false, "value": "permission_denied"])
                    }
                } catch {
                    reply(["op": "js_result", "id": id, "ok": false, "value": error.localizedDescription])
                }
            }

        case "website_layout":
            guard let id = message["id"] as? Int else { return }
            do {
                guard requested != 0, let controller = BrowserWindowController.host(of: requested) else {
                    throw NSError(domain: "Bowser.WebsiteLayout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Target tab is not in a browser window"])
                }
                let value = try controller.websiteLayoutCommand(message)
                reply(["op": "js_result", "id": id, "ok": true, "value": value])
            } catch {
                reply(["op": "js_result", "id": id, "ok": false, "value": error.localizedDescription])
            }

        case "page_follow":
            guard let id = message["id"] as? Int else { return }
            guard let session = EngineView.live[requested]?.ask,
                  let token = message["run"] as? String, let link = message["link"] as? Int,
                  let address = message["original"] as? String, let root = URL(string: address) else {
                reply(["op":"js_result", "id":id, "ok":false, "value":"No active Ask session"])
                return
            }
            Task { @MainActor in
                do {
                    let data = try await session.follow(link, token: token, root: root)
                    reply(["op":"js_result", "id":id, "ok":true, "value":data])
                } catch {
                    reply(["op":"js_result", "id":id, "ok":false, "value":"Could not verify that page. " + error.localizedDescription])
                }
            }

        case "page_screenshot":
            guard let id = message["id"] as? Int else { return }
            guard let view = (requested == 0 ? resolve(0) : EngineView.live[requested]), view.inspectionUnavailableReason == nil else {
                reply(["op": "js_result", "id": id, "ok": false, "value": "Activate and load the target tab before capturing it"])
                return
            }
            let maxWidth = message["max_width"] as? Int ?? 1280
            let initialURL = view.currentURLString
            let expectedHost = message["expected_host"] as? String
            Task { @MainActor in
                do {
                    guard expectedHost == nil || URL(string: initialURL ?? "")?.host == expectedHost else {
                        throw NSError(domain: "Bowser", code: 1, userInfo: [NSLocalizedDescriptionKey: "Target tab left this mod's site"])
                    }
                    var result = try await BrowserScreenshot.page(view.webView, maxWidth: maxWidth)
                    guard EngineView.live[view.webviewId] === view, view.currentURLString == initialURL else {
                        throw NSError(domain: "Bowser", code: 1, userInfo: [NSLocalizedDescriptionKey: "Page changed during capture; request a fresh screenshot"])
                    }
                    result["webview"] = view.webviewId
                    reply(["op": "js_result", "id": id, "ok": true, "value": result])
                } catch {
                    reply(["op": "js_result", "id": id, "ok": false, "value": error.localizedDescription])
                }
            }

        case "native_screenshot", "native_click":
            guard let id = message["id"] as? Int else { return }
            guard requested != 0, let controller = BrowserWindowController.host(of: requested),
                  (controller.activeTab?.webviewId == requested || controller.websiteLayout?.ids.contains(requested) == true),
                  let window = controller.window else {
                reply(["op": "js_result", "id": id, "ok": false, "value": "Target tab must be visible in a browser window"])
                return
            }
            Task { @MainActor in
                do {
                    let value: [String: Any]
                    if op == "native_screenshot" {
                        value = try await NativeVerification.screenshot(window)
                    } else {
                        guard let x = message["x"] as? Double, let y = message["y"] as? Double,
                              message["window"] as? Int == window.windowNumber else {
                            throw NSError(domain: "Bowser", code: 6, userInfo: [NSLocalizedDescriptionKey: "Use coordinates and window id from the latest screenshot"])
                        }
                        try NativeVerification.click(window, x: x, y: y)
                        value = ["dispatched": true]
                    }
                    reply(["op": "js_result", "id": id, "ok": true, "value": value])
                } catch {
                    reply(["op": "js_result", "id": id, "ok": false, "value": error.localizedDescription])
                }
            }

        case "eval_js":
            guard let id = message["id"] as? Int, let code = message["code"] as? String else { return }
            guard let view = resolve(requested) else {
                reply(["op": "js_result", "id": id, "ok": false, "value": "no webview"])
                return
            }
            if let reason = view.inspectionUnavailableReason {
                reply(["op": "js_result", "id": id, "ok": false, "value": reason])
                return
            }
            let world = message["world"] as? String ?? "page"
            guard ["isolated", "page"].contains(world) else {
                reply(["op": "js_result", "id": id, "ok": false, "value": "invalid script world"])
                return
            }
            let webviewId = view.webviewId
            let contentWorld = world == "page" ? WKContentWorld.page : ModScript.isolatedWorld
            view.webView.evaluateJavaScript(code, in: nil, in: contentWorld) { result in
                switch result {
                case .success:
                    reply(Self.javaScriptReply(result, id: id, webview: webviewId))
                case .failure(let error):
                    if error.localizedDescription.contains("unsupported type") {
                        view.webView.callAsyncJavaScript("return (\(code));", arguments: [:], in: nil, in: contentWorld) { result in
                            reply(Self.javaScriptReply(result, id: id, webview: webviewId))
                        }
                    } else {
                        reply(Self.javaScriptReply(result, id: id, webview: webviewId))
                    }
                }
            }

        case "icon_ready":
            if SiteAppConfiguration.current == nil, message["app"] is String {
                SiteAppHub.shared.routeIcon(message)
            } else {
                EngineView.live[requested]?.acceptIcon(message)
            }

        case "request_icons":
            for view in EngineView.live.values { view.resendIconCandidates() }
            if SiteAppConfiguration.current == nil { SiteAppHub.shared.requestIcons() }

        case "refresh_app_icons":
            TabAppBundle.upgradeSavedApps((message["icon_key"] as? String).map(SavedAppRegistry.Scope.icon) ?? .all)

        case "site_eval", "site_screenshot", "site_status":
            guard SiteAppConfiguration.current == nil else { return }
            SiteAppHub.shared.route(message, reply: reply)

        case "modsmith_scope":
            let id = message["request_id"] as? String ?? ""
            let choice = message["choice"] as? String ?? "unclear"
            CommandBar.shared.receiveScope(id: id, choice: choice)
            ModSmithWindow.shared.model.scopeChoice.receive(id: id, choice: choice, kind: message["kind"] as? String)

        case "modsmith_state":
            if SiteAppConfiguration.current == nil, message["app"] is String {
                SiteAppHub.shared.route(message, reply: reply)
            } else {
                ModSmithWindow.shared.receive(message)
            }

        case "site_mod_status":
            SiteAppCommands.shared.updateStatus(message["text"] as? String ?? "")

        case "site_app_info":
            guard let config = SiteAppConfiguration.current else { return }
            let titles = NSApp.mainMenu?.items.flatMap { $0.submenu?.items.map(\.title) ?? [] } ?? []
            reply(["op": "site_app_info", "id": message["id"] ?? 0,
                  "app": config.identifier, "profile": config.profile,
                  "windows": BrowserWindowController.all.count, "menu_titles": titles,
                  "page_top_inset": EngineView.pageTopInset,
                  "app_mod_count": SiteAppRuntime.shared.modCount,
                  "favicon": EngineView.live.values.first?.faviconPath ?? "",
                  "actions": SiteAppCommands.Action.allCases.map(\.rawValue)])

        case "site_bootstrap":
            SiteAppRuntime.shared.bootstrap(message)

        case "set_user_content":
            if SiteAppConfiguration.current != nil {
                SiteAppRuntime.shared.updateContent(message, reload: message["reload"] as? Bool ?? true)
                return
            }
            if SiteAppConfiguration.current == nil, requested == 0 { SiteAppHub.shared.broadcastContent(message) }
            let scripts = ModScript.parseList(message["scripts"])
            let styles = message["styles"] as? [String]
            let reload = message["reload"] as? Bool ?? true
            // Remember for webviews that don't exist yet — new tabs seed
            // from this store instead of being born unmodded.
            let profile = message["profile"] as? String
            EngineView.rememberUserContent(scripts: scripts, styles: styles, profile: profile)
            // webview 0 = ALL tabs: injected content is conceptually global
            // (site payloads + mod scripts self-guard by hostname). Targeting
            // only the lowest-id tab left every other tab unmodded.
            if requested == 0 {
                for view in EngineView.live.values where profile == nil || view.profileId == profile {
                    let content = EngineView.content(for: view.profileId)
                    view.applyUserContent(scripts: content.scripts, styles: content.styles, reload: reload)
                }
            } else {
                resolve(requested)?.applyUserContent(scripts: scripts, styles: styles, reload: reload)
            }

        case "get_cookies":
            guard let id = message["id"] as? Int else { return }
            guard let url = CookieAccess.target(message["url"]), let host = url.host,
                  let store = CookieAccess.store(profile: message["profile"] as? String, webview: requested) else {
                reply(["op": "cookies_result", "id": id, "cookies": [], "error": "invalid_cookie_scope"])
                return
            }
            store.httpCookieStore.getAllCookies { cookies in
                MainActor.assumeIsolated {
                    let matched = cookies.filter { c in
                        CookieAccess.matches(domain: c.domain, host: host)
                    }
                    let serialized: [[String: Any]] = matched.map { c in
                        [
                            "name": c.name, "value": c.value, "domain": c.domain,
                            "path": c.path, "secure": c.isSecure, "http_only": c.isHTTPOnly,
                        ]
                    }
                    reply(["op": "cookies_result", "id": id, "cookies": serialized])
                }
            }

        case "set_cookie":
            guard let spec = message["cookie"] as? [String: Any],
                  let name = spec["name"] as? String,
                  let value = spec["value"] as? String,
                  let url = CookieAccess.target(message["url"]), let host = url.host,
                  CookieAccess.matches(domain: spec["domain"] as? String ?? host, host: host),
                  let store = CookieAccess.store(profile: message["profile"] as? String, webview: requested)
            else { return }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: spec["domain"] as? String ?? url.host ?? "",
                .path: spec["path"] as? String ?? "/",
            ]
            if spec["secure"] as? Bool == true { properties[.secure] = "TRUE" }
            if let cookie = HTTPCookie(properties: properties) {
                store.httpCookieStore.setCookie(cookie)
            }

        case "profiles":
            // The brain changed the profile list: refresh ours and the menu.
            let priorAccounts = Set(Profile.all.map(\.siteAccount))
            Profile.apply(message["profiles"] as? [[String: Any]] ?? [])
            for removed in priorAccounts.subtracting(Profile.all.map(\.siteAccount)) {
                try? ListLibrary.shared.replace([], for: removed)
                try? ListSuggestions.shared.clear(removed)
                Task {
                    try? await LocalRanking.shared.reset(removed, kind: .history)
                    try? await LocalRanking.shared.reset(removed, kind: .list)
                    try? await SiteVault.shared.revoke(removed, BitbucketReads.service)
                }
            }
            ProfileSettingsModel.shared.replaceProfiles(Profile.all)
            (NSApp.delegate as? AppDelegate)?.rebuildProfileMenu()
            for controller in BrowserWindowController.all { controller.profileDidChange() }
            for tab in EngineView.live.values { tab.resendIconCandidates() }

        case "profile_settings_result":
            ProfileSettingsModel.shared.receive(message)

        case "chrome":
            ChromeSurface.handle(message)

        case "restore_tab":
            // Session-only operation; normal mod/link opens still load immediately.
            guard let url = message["url"] as? String,
                  let view = (NSApp.delegate as? AppDelegate)?.openTab(
                      activate: false, profile: message["profile"] as? String, append: true) else { return }
            view.restoreKeep(from: message)
            if let seconds = message["last_active_at"] as? Int { view.restoreLastActiveAt(Double(seconds)) }
            view.restore(urlString: url)

        case "surface":
            SurfaceManager.shared.handle(message)

        case "activate_tab":
            if let host = BrowserWindowController.host(of: requested),
               host.activateTab(id: requested) {
                host.focusWindow()
            }

        case "close_tab":
            BrowserWindowController.host(of: requested)?.closeTab(id: requested)

        case "dub_capture_start":
            if #available(macOS 13.0, *) { AudioDub.shared.start() }

        case "dub_capture_stop":
            if #available(macOS 13.0, *) { AudioDub.shared.stop() }

        case "dub_play":
            if #available(macOS 13.0, *), let mp3 = message["data"] as? String {
                AudioDub.shared.play(base64: mp3)
            }

        case "restore_done":
            // Session finished restoring and this webview is the active one:
            // the freeze-frame yields when IT paints (bowser-browser-6fa).
            BrowserWindowController.host(of: requested)?.restoreDidComplete(id: requested)
            (NSApp.delegate as? AppDelegate)?.finishModDestinationRestore()

        case "warm_tab":
            // Invisible short mount so a background page can cold-start its
            // media pipeline (bowser-browser-hj1). No focus, nothing on
            // screen moves.
            BrowserWindowController.host(of: requested)?
                .warmTab(id: requested, ms: message["ms"] as? Int)

        default:
            NSLog("Bowser: unknown brain op \(op)")
        }
    }

    nonisolated static func javaScriptReply(_ result: Result<Any, Error>, id: Int, webview: UInt64) -> [String: Any] {
        var reply: [String: Any] = ["op": "js_result", "id": id, "webview": webview]
        do {
            reply["value"] = try JavaScriptResult.convert(result.get())
            reply["ok"] = true
        } catch {
            reply["value"] = error.localizedDescription
            reply["ok"] = false
        }
        return reply
    }

    nonisolated static func pageEvent(_ value: Any, webview: UInt64) -> [String: Any] {
        do {
            return ["op": "event", "event": "page", "webview": webview,
                    "payload": try JavaScriptResult.convert(value)]
        } catch {
            return ["op": "event", "event": "console", "webview": webview,
                    "level": "error", "message": "Dropped page event: \(error.localizedDescription)"]
        }
    }
}
