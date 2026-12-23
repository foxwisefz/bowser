import AppKit
import BackendRuntime
import CryptoKit
import SwiftUI
import WebKit

@MainActor final class MCPConnections: ObservableObject {
    static let shared = MCPConnections(home: BowserPaths.home)
    struct Grant: Identifiable, Codable {
        let id: String
        let name: String
        let profile: String
        let store: UUID
        let interactive: Bool
        var approved = false
        var access: String { interactive ? "Interactive" : "Read only" }
    }
    private let home: URL
    private var file: URL { child(home, "mcp-grants.json") }
    private var socketLock: FileLock?
    private var listener: Listener?
    private var prompting = false
    @Published private(set) var grants: [Grant] = []
    @Published private(set) var activity: [String] = []
    @Published var status = ""
    var approve: (Grant, Profile) -> Bool = { grant, profile in
        let alert = NSAlert()
        alert.messageText = "Allow access to \(profile.name)?"
        alert.informativeText = "A client presented the key you named “\(grant.name)”. Anyone with this key can read tab URLs, titles and signed-in page text in this profile." +
            (grant.interactive ? " They can also open and switch tabs." : "") +
            "\n\nApprove only if you just connected this client. Access continues until you revoke it in Settings → MCP."
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    init(home: URL) {
        self.home = home
        if exists(file) {
            do { grants = try JSONDecoder().decode([Grant].self, from: Data(contentsOf: file)) }
            catch { status = "Couldn’t read MCP connections. Access is disabled." }
        }
    }

    func start() {
        guard !grants.isEmpty, listener == nil, SiteAppConfiguration.current == nil else { return }
        do {
            let lock = try FileLock(child(home, "external-mcp.lock"), nonblocking: true)
            let socket = child(home, "external-mcp.sock")
            let type = try? FileManager.default.attributesOfItem(atPath: socket.path)[.type] as? FileAttributeType
            if type == .typeSocket { try FileManager.default.removeItem(at: socket) }
            listener = try Listener(socket) { @Sendable [weak self] peer in
                Task { @MainActor in
                    defer { peer.close() }
                    let expiry = Task { try await Task.sleep(for: .seconds(65)); peer.close() }
                    defer { expiry.cancel() }
                    var iterator = peer.messages.makeAsyncIterator()
                    guard let request = try? await iterator.next(), let self else { return }
                    let result = await self.handle(request)
                    try? peer.send(result)
                    await peer.finishWrites()
                }
            }
            socketLock = lock
        } catch { status = "Couldn’t start the local MCP connection. Check the Bowser data directory." }
    }

    private func save(_ updated: [Grant]) throws {
        try mkdir(home)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        grants = updated
    }

    private func digest(_ token: String) -> String {
        Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
    }

    func create(name: String, profile: Profile, interactive: Bool) throws -> String {
        let token = UUID().uuidString + UUID().uuidString
        let grant = Grant(id: digest(token), name: name, profile: profile.id,
                          store: Profile.storeUUID(id: profile.id, uuid: profile.uuid), interactive: interactive)
        try save(grants + [grant])
        start()
        guard listener != nil else { try revoke(grant); throw RuntimeFailure(status) }
        return token
    }

    func revoke(_ grant: Grant) throws {
        try save(grants.filter { $0.id != grant.id })
        if grants.isEmpty { listener = nil; socketLock = nil }
        record(grant, "Revoked")
    }

    private func record(_ grant: Grant, _ action: String) {
        activity.insert(Date().formatted(date: .omitted, time: .standard) + "   " + grant.name + " · " + action, at: 0)
        activity = Array(activity.prefix(50))
    }

    private func owner(_ grant: Grant) -> Profile? {
        Profile.all.first { $0.id == grant.profile && Profile.storeUUID(id: $0.id, uuid: $0.uuid) == grant.store }
    }

    func handle(_ request: Message) async -> Message {
        let denied: Message = ["ok": false, "error": "Access denied. Pair in Bowser Settings → MCP."]
        guard SiteAppConfiguration.current == nil, let token = request["token"] as? String, token.utf8.count == 72,
              let tool = request["tool"] as? String, let args = request["args"] as? Message else { return denied }
        let id = digest(token)
        guard var grant = grants.first(where: { $0.id == id }), let profile = owner(grant) else { return denied }
        if !grant.approved {
            guard !prompting else { return denied }
            prompting = true
            defer { prompting = false }
            guard approve(grant, profile), owner(grant) != nil, grants.contains(where: { $0.id == id }) else {
                try? revoke(grant)
                return denied
            }
            grant.approved = true
            do { try save(grants.map { $0.id == id ? grant : $0 }) } catch { return denied }
            record(grant, "Approved")
        }
        if tool == "catalog" { return ["ok": true, "interactive": grant.interactive] }
        let allowed = ["list_tabs", "page_text"] + (grant.interactive ? ["open_or_focus", "activate_tab"] : [])
        let fields: Set<String> = tool == "list_tabs" ? [] : [tool == "open_or_focus" ? "url" : "tab"]
        guard allowed.contains(tool), Set(args.keys) == fields else { record(grant, "Denied request"); return denied }
        record(grant, tool)
        let windows = BrowserWindowController.all.filter {
            $0.profile.id == grant.profile && Profile.storeUUID(id: $0.profile.id, uuid: $0.profile.uuid) == grant.store
        }
        let tabs = windows.flatMap { $0.tabs }.filter { tab in
            guard let raw = tab.currentURLString, let url = URL(string: raw),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  url.user == nil, url.password == nil else { return false }
            return tab.belongsToPersistentStore(of: profile)
        }
        if tool == "list_tabs" {
            PlaybackRecorder.shared.record(.mcpListTabs)
            return ["ok": true, "tabs": tabs.map { ["id": String($0.webviewId), "title": $0.currentTitle, "url": $0.currentURLString ?? ""] }]
        }
        if tool == "open_or_focus" {
            guard let target = ModDestination(url: args["url"] as? String, profile: grant.profile),
                  let app = NSApp.delegate as? AppDelegate else { return denied }
            PlaybackRecorder.shared.record(.mcpOpenOrFocus)
            target.open(in: app)
            return ["ok": true]
        }
        guard let key = args["tab"] as? String, let tab = tabs.first(where: { String($0.webviewId) == key }) else { return denied }
        if tool == "activate_tab" {
            guard let host = windows.first(where: { $0.tabs.contains(tab) }) else { return denied }
            PlaybackRecorder.shared.record(.mcpActivateTab, tab: tab.webviewId)
            host.activate(tab)
            host.focusWindow()
            return ["ok": true]
        }
        let web = tab.webView
        guard !tab.isSleeping, let url = web.url, url.absoluteString == tab.currentURLString, !web.isLoading else {
            return ["ok": false, "error": "Page unavailable. Load the tab in Bowser first."]
        }
        PlaybackRecorder.shared.record(.mcpPageText, tab: tab.webviewId)
        let script = "return location.href === expected ? (document.body?.innerText ?? '').slice(0,32000) : null"
        guard let text = try? await web.callAsyncJavaScript(script, arguments: ["expected": url.absoluteString],
                  in: nil, contentWorld: .defaultClient) as? String,
              web === tab.webView, web.url == url, owner(grant) != nil, tab.belongsToPersistentStore(of: profile),
              windows.contains(where: { $0.tabs.contains(tab) }),
              grants.contains(where: { $0.id == id && $0.approved }) else { return denied }
        return ["ok": true, "text": text]
    }
}

struct MCPSettingsPane: View {
    @ObservedObject var manager = MCPConnections.shared
    @State private var name = ""
    @State private var profile = "default"
    @State private var interactive = false
    @State private var toml = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Connect an AI client", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.title2.bold())
                Text("Give one local MCP client access to a browser profile. The client can send what it reads to its AI provider.")
                    .foregroundStyle(.secondary)
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Client name, e.g. Claude Code", text: $name).textFieldStyle(.roundedBorder)
                        Picker("Profile", selection: $profile) {
                            ForEach(Profile.all, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        Picker("Access", selection: $interactive) {
                            Text("Read only").tag(false)
                            Text("Interactive").tag(true)
                        }.pickerStyle(.segmented)
                        Text("Includes tab titles, URLs and signed-in page text." + (interactive ? " Also allows opening links and switching tabs." : ""))
                        Divider()
                        Picker("Configuration", selection: $toml) {
                            Text("JSON · mcpServers").tag(false)
                            Text("TOML · mcp_servers").tag(true)
                        }
                        Text("Paste the private configuration into your client’s MCP settings. Approve the first connection here in Bowser. Keep the key out of shared files.")
                            .foregroundStyle(.secondary)
                        Button("Copy MCP configuration", action: copyConfig)
                            .buttonStyle(.borderedProminent)
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !manager.status.isEmpty { Text(manager.status).font(.callout) }
                    }.padding(10)
                }
                Text("Connections").font(.headline)
                if manager.grants.isEmpty { Text("No clients connected.").foregroundStyle(.secondary) }
                ForEach(manager.grants) { grant in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(grant.name).bold()
                            Text([Profile.all.first { $0.id == grant.profile }?.name ?? "Removed profile", grant.access,
                                  grant.approved ? "Approved" : "Awaiting approval"].joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) {
                            do { try manager.revoke(grant); manager.status = "" }
                            catch { manager.status = "Couldn’t remove access. Try again." }
                        }
                    }
                }
                if !manager.activity.isEmpty {
                    Divider()
                    Text("Activity this session").font(.headline)
                    ForEach(Array(manager.activity.enumerated()), id: \.offset) { Text($0.element).font(.callout) }
                }
            }.frame(maxWidth: 580, alignment: .leading).padding(28).frame(maxWidth: .infinity)
        }
    }

    static func bridge(for helper: URL?) -> URL? {
        guard let bridge = helper?.deletingLastPathComponent().appendingPathComponent("bowser-mcp-bridge"),
              FileManager.default.isExecutableFile(atPath: bridge.path) else { return nil }
        return bridge
    }

    private func copyConfig() {
        guard let owner = Profile.all.first(where: { $0.id == profile }) else { return }
        guard let bridge = Self.bridge(for: BackendLifecycle.helper()) else {
            manager.status = "Use an installed Bowser app with the MCP bridge."
            return
        }
        var pending: MCPConnections.Grant?
        do {
            let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
            let token = try manager.create(name: label, profile: owner, interactive: interactive)
            pending = manager.grants.last
            let config = try Self.configuration(bridge: bridge, home: BowserPaths.home, token: token, toml: toml)
            let item = NSPasteboardItem()
            guard item.setString(config, forType: .string) else { throw RuntimeFailure("Couldn’t copy") }
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            let board = NSPasteboard.general
            board.clearContents()
            guard board.writeObjects([item]) else { throw RuntimeFailure("Couldn’t copy") }
            let version = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
                if NSPasteboard.general.changeCount == version { NSPasteboard.general.clearContents() }
            }
            manager.status = "Copied. Paste within 90 seconds, then connect and approve."
            name = ""
        } catch {
            if let pending { try? manager.revoke(pending) }
            manager.status = "Couldn’t create the connection. Check your Bowser installation."
        }
    }

    static func configuration(bridge: URL, home: URL, token: String, toml: Bool) throws -> String {
        let env = ["BOWSER_HOME": home.path, "BOWSER_MCP_TOKEN": token]
        func encode(_ value: Any) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .withoutEscapingSlashes, .fragmentsAllowed])
            return String(decoding: data, as: UTF8.self)
        }
        if toml {
            return """
            [mcp_servers.bowser]
            command = \(try encode(bridge.path))
            args = ["--external"]

            [mcp_servers.bowser.env]
            BOWSER_HOME = \(try encode(home.path))
            BOWSER_MCP_TOKEN = \(try encode(token))
            """
        }
        let server: Message = ["command": bridge.path, "args": ["--external"], "env": env]
        return try encode(["mcpServers": ["bowser": server]])
    }
}

struct SettingsHostView: View {
    @ObservedObject var model: SettingsWindow.Model
    var body: some View {
        if model.selected == "mcp" { MCPSettingsPane() }
        else { LiveBrowserScreen(kind: "settings", model: model) }
    }
}
