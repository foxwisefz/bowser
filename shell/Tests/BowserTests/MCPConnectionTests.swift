import AppKit
import BackendRuntime
import WebKit
import XCTest
@testable import Bowser

@MainActor final class MCPConnectionTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/tmp/mcp-\(UUID().uuidString)")
    private let work = Profile(id: "work", name: "Work", tint: nil, icon: nil, uuid: UUID().uuidString)

    func testClientConfigurationsUseExternalMode() async throws {
        let bridge = URL(fileURLWithPath: "/Applications/Bowser Dev.app/Contents/Resources/runtime/bin/bowser-mcp-bridge")
        let config = try MCPSettingsPane.configuration(bridge: bridge, home: home, token: "secret", toml: false)
        let servers = try XCTUnwrap(try json(Data(config.utf8))["mcpServers"] as? [String: Message])
        let server = try XCTUnwrap(servers["bowser"])
        XCTAssertEqual(server["command"] as? String, bridge.path)
        XCTAssertEqual(server["args"] as? [String], ["--external"])
        XCTAssertEqual(server["env"] as? [String:String], ["BOWSER_HOME": home.path, "BOWSER_MCP_TOKEN": "secret"])
        let toml = try MCPSettingsPane.configuration(bridge: bridge, home: home, token: "secret", toml: true)
        XCTAssertTrue(toml.contains(#"args = ["--external"]"#))
        XCTAssertTrue(toml.contains(#"BOWSER_MCP_TOKEN = "secret""#))
    }

    func testPairingScopePersistenceAndRevocation() async throws {
        let saved = Profile.all
        Profile.all = [.defaultProfile, work]
        defer { Profile.all = saved; try? FileManager.default.removeItem(at: home) }
        let manager = MCPConnections(home: home)
        let socket = child(home, "external-mcp.sock")
        manager.start()
        XCTAssertFalse(exists(socket))
        let key = try manager.create(name: "test", profile: work, interactive: false)
        var prompts = 0
        manager.approve = { _, profile in prompts += 1; return profile.id == self.work.id }
        let bad = await manager.handle(["token": String(repeating: "a", count: 72), "tool": "catalog", "args": Message()])
        XCTAssertEqual(bad["ok"] as? Bool, false)
        XCTAssertEqual(prompts, 0)
        let query: Message = ["token": key, "tool": "catalog", "args": Message()]
        let result = try await request(socket, query, timeout: 4)
        XCTAssertEqual(result["interactive"] as? Bool, false)
        let restored = MCPConnections(home: home)
        restored.approve = { _, _ in XCTFail("Already approved"); return false }
        let reply = await restored.handle(query)
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertFalse(try String(contentsOf: child(home, "mcp-grants.json"), encoding: .utf8).contains(key))
        for tool in ["activate_tab", "open_or_focus", "page_eval", "put_mod", "list_tabs"] {
            let refused = await manager.handle(["token": key, "tool": tool, "args": tool == "open_or_focus" ?
                ["url": "https://example.org"] : tool == "list_tabs" ? ["profile": "default"] : ["tab": "42"]])
            XCTAssertEqual(refused["ok"] as? Bool, false)
        }
        XCTAssertEqual(prompts, 1)
        Profile.all[1].uuid = UUID().uuidString
        let replaced = await manager.handle(query)
        XCTAssertEqual(replaced["ok"] as? Bool, false)
        Profile.all[1] = work
        try manager.revoke(XCTUnwrap(manager.grants.first))
        XCTAssertFalse(exists(socket))
        let revoked = await manager.handle(query)
        XCTAssertEqual(revoked["ok"] as? Bool, false)
        XCTAssertTrue(MCPConnections(home: home).grants.isEmpty)
    }

    func testDeniedPairingRemovesKey() async throws {
        let saved = Profile.all
        Profile.all = [work]
        defer { Profile.all = saved; try? FileManager.default.removeItem(at: home) }
        let manager = MCPConnections(home: home)
        manager.approve = { _, _ in false }
        let key = try manager.create(name: "test", profile: work, interactive: true)
        let reply = await manager.handle(["token": key, "tool": "list_tabs", "args": Message()])
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertTrue(manager.grants.isEmpty)
    }

    func testProfileTabsAndRenderedText() async throws {
        _ = NSApplication.shared
        let saved = Profile.all
        Profile.all = [.defaultProfile, work]
        let personal = BrowserWindowController(profile: .defaultProfile)
        let owner = BrowserWindowController(profile: work)
        defer {
            owner.window?.close(); personal.window?.close()
            Profile.all = saved; try? FileManager.default.removeItem(at: home)
        }
        let manager = MCPConnections(home: home)
        manager.approve = { _, _ in true }
        let key = try manager.create(name: "test", profile: work, interactive: true)
        defer { if let grant = manager.grants.first { try? manager.revoke(grant) } }
        let server = try BrowserFixtureServer()
        defer { server.stop() }
        for _ in 0..<100 where server.origin == nil { try await Task.sleep(for: .milliseconds(20)) }
        let url = try XCTUnwrap(server.origin) + "/"
        let tab = try XCTUnwrap(owner.activeTab)
        let other = try XCTUnwrap(personal.activeTab)
        other.restore(urlString: url)
        tab.load(urlString: url)
        for _ in 0..<200 where tab.webView.title != "Browser fixture" || tab.webView.isLoading {
            try await Task.sleep(for: .milliseconds(25))
        }
        func call(_ tool: String, _ args: Message = [:]) async -> Message {
            await manager.handle(["token": key, "tool": tool, "args": args])
        }
        let list = await call("list_tabs")
        let id = String(tab.webviewId)
        XCTAssertEqual((list["tabs"] as? [[String:String]])?.map { $0["id"] }, [id])
        let read = await call("page_text", ["tab": id])
        XCTAssertTrue((read["text"] as? String)?.contains("Ready to read") == true)
        for tool in ["page_text", "activate_tab"] {
            let otherReply = await call(tool, ["tab": String(other.webviewId)])
            XCTAssertEqual(otherReply["ok"] as? Bool, false)
        }
        let invalid = await call("open_or_focus", ["url": "file:///tmp/test"])
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        _ = owner.openTab(activate: true)
        let focus = await call("activate_tab", ["tab": id])
        XCTAssertEqual(focus["ok"] as? Bool, true)
        XCTAssertTrue(owner.activeTab === tab)
    }
}
