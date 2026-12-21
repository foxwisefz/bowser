import XCTest
@testable import Bowser

@MainActor
final class BackendLifecycleTests: XCTestCase {
    func testClosingLastMainWindowDoesNotTerminateApplication() {
        XCTAssertFalse(AppDelegate().applicationShouldTerminateAfterLastWindowClosed(.shared))
    }

    func testBootstrapRequiresBothHelperAndInstalledRuntime() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let helper = home.appendingPathComponent("app/bin/bowser")
        let release = home.appendingPathComponent("app/brain/bin/bowser_brain")
        XCTAssertNil(BackendLifecycle.helper(home: home))
        for file in [helper, release] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            if file == helper { XCTAssertNil(BackendLifecycle.helper(home: home)) }
        }
        XCTAssertEqual(BackendLifecycle.helper(home: home), helper)
        XCTAssertFalse(BackendLifecycle.hasBackendHost(helper: helper))
        try Data("{}".utf8).write(to: home.appendingPathComponent("app/HANDOFF.json"))
        XCTAssertTrue(BackendLifecycle.hasBackendHost(helper: helper))
    }

    func testDistributionBundleProvidesItsOwnMatchingRuntime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let bundled = root.appendingPathComponent("Bowser.app/Contents/Resources/runtime")
        XCTAssertNil(BackendLifecycle.helper(home: home, bundledRuntime: bundled))
        for runtime in [home.appendingPathComponent("app"), bundled] {
            for name in ["bin/bowser", "brain/bin/bowser_brain"] {
                let file = runtime.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        XCTAssertEqual(BackendLifecycle.helper(home: home, bundledRuntime: bundled), bundled.appendingPathComponent("bin/bowser"))
        XCTAssertNil(BackendLifecycle.helper(home: home, bundledRuntime: bundled, runtimeDirectory: "staging-runtime"))
        let staging = home.appendingPathComponent("staging-runtime")
        try FileManager.default.copyItem(at: bundled, to: staging)
        let helper = BackendLifecycle.helper(home: home, bundledRuntime: bundled, runtimeDirectory: "staging-runtime")
        XCTAssertNil(MCPSettingsPane.bridge(for: helper))
        let bridge = staging.appendingPathComponent("bin/bowser-mcp-bridge")
        try FileManager.default.copyItem(at: XCTUnwrap(helper), to: bridge)
        XCTAssertEqual(MCPSettingsPane.bridge(for: helper), bridge)
        XCTAssertNil(MCPSettingsPane.bridge(for: BackendLifecycle.helper(home: home, bundledRuntime: bundled)))
        try Data("{}".utf8).write(to: staging.appendingPathComponent("HANDOFF.json"))
        XCTAssertTrue(BackendLifecycle.hasBackendHost(helper: staging.appendingPathComponent("bin/bowser")))
        XCTAssertFalse(BackendLifecycle.hasBackendHost(helper: bundled.appendingPathComponent("bin/bowser")))
        XCTAssertEqual(BackendLifecycle.helper(home: home, bundledRuntime: bundled, runtimeDirectory: "staging-runtime"), staging.appendingPathComponent("bin/bowser"))
        try FileManager.default.removeItem(at: home)
        XCTAssertEqual(BackendLifecycle.helper(home: home, bundledRuntime: bundled), bundled.appendingPathComponent("bin/bowser"))
    }
}
