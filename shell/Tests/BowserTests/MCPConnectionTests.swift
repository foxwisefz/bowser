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

    func testLocalClientThroughInstalledBridge() async throws {
        guard let path = ProcessInfo.processInfo.environment["BOWSER_TEST_MCP_BRIDGE"] else {
            throw XCTSkip("Set BOWSER_TEST_MCP_BRIDGE to exercise a packaged bridge")
        }
        let saved = Profile.all
        Profile.all = [work]
        defer { Profile.all = saved; try? FileManager.default.removeItem(at: home) }
        let manager = MCPConnections(home: home)
        var prompts = 0
        manager.approve = { _, _ in prompts += 1; return true }
        let key = try manager.create(name: "Fixture", profile: work, interactive: false)
        defer { if let grant = manager.grants.first { try? manager.revoke(grant) } }
        let config = try MCPSettingsPane.configuration(bridge: URL(fileURLWithPath: path), home: home, token: key, toml: false)
        let bytes = try await Task.detached {
            let servers = try XCTUnwrap(try json(Data(config.utf8))["mcpServers"] as? [String: Message])
            let server = try XCTUnwrap(servers["bowser"])
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try XCTUnwrap(server["command"] as? String))
            process.arguments = server["args"] as? [String]
            process.environment = try XCTUnwrap(server["env"] as? [String:String])
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            let lines = """
            {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
            {"jsonrpc":"2.0","method":"notifications/initialized"}
            {"jsonrpc":"2.0","id":2,"method":"tools/list"}
            {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_tabs","arguments":{}}}
            {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"activate_tab","arguments":{"tab":"1"}}}

            """
            try input.fileHandleForWriting.write(contentsOf: Data(lines.utf8))
            try input.fileHandleForWriting.close()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return bytes
        }.value
        let results = try bytes.split(separator: 10).map { try XCTUnwrap(try json(Data($0))["result"] as? Message) }
        guard results.count == 4 else { return XCTFail("Missing MCP replies") }
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual((results[1]["tools"] as? [Message])?.compactMap { $0["name"] as? String }, ["list_tabs", "page_text"])
        let body = try XCTUnwrap((results[2]["content"] as? [Message])?.first?["text"] as? String)
        XCTAssertEqual(try json(Data(body.utf8))["ok"] as? Bool, true)
        XCTAssertEqual(results[3]["isError"] as? Bool, true)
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
