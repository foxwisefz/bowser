import XCTest
import AppKit
@testable import Bowser

extension UpdateTests {
    func testFreshInstallRelaunchUpgradeAndRollback() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch(_ build: UInt64) -> UInt64? {
            ReleaseNotes.recordLaunch(build: build, previous: nil, defaults: defaults)
        }
        XCTAssertNil(launch(100))
        XCTAssertNil(launch(100))
        XCTAssertEqual(launch(200), 100)
        XCTAssertNil(launch(200))
        XCTAssertNil(launch(100))
        XCTAssertNil(launch(200))
        XCTAssertEqual(launch(201), 200)
    }

    func testUpgradeFromBeforeReleaseNotesUsesReplacedBundleOnlyOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("Bowser.app")
        let plist = root.appendingPathComponent("Bowser.app.previous/Contents/Info.plist")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ channel: String) throws {
            try PropertyListEncoder().encode(["CFBundleIdentifier": "com.foxwiseai.bowser",
                "BowserChannel": channel, "CFBundleVersion": "20261220104725"]).write(to: plist)
        }
        XCTAssertNil(ReleaseNotes.previousBuild(for: bundle))
        try write("staging")
        XCTAssertNil(ReleaseNotes.previousBuild(for: bundle))
        try write("stable")
        func launch() -> UInt64? {
            ReleaseNotes.recordLaunch(build: 20261221000000, previous: ReleaseNotes.previousBuild(for: bundle), defaults: defaults)
        }
        XCTAssertEqual(launch(), 20261220104725)
        XCTAssertNil(launch())
    }

    @MainActor func testOnlyStableBrowserConsumesNoticeAndPanelCanReopen() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let notes = WhatsNewWindow()
        defer {
            notes.panel?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        let stable = ["BowserChannel": "stable", "CFBundleVersion": "200"]
        _ = ReleaseNotes.recordLaunch(build: 100, previous: nil, defaults: defaults)
        notes.didLaunch(info: stable, siteApp: true, defaults: defaults)
        notes.didLaunch(info: ["BowserChannel": "staging", "CFBundleVersion": "300"], siteApp: false, defaults: defaults)
        XCTAssertNil(notes.panel)
        notes.didLaunch(info: stable, siteApp: false, defaults: defaults)
        let panel = try XCTUnwrap(notes.panel)
        XCTAssertTrue(panel.isVisible)
        XCTAssertGreaterThan(panel.frame.height, 200)
        panel.close()
        notes.didLaunch(info: stable, siteApp: false, defaults: defaults)
        XCTAssertFalse(notes.panel?.isVisible == true)
        notes.show()
        XCTAssertTrue(notes.panel?.isVisible == true)
    }

    func testSkippedReleasesIncludeChangesOnlyUntilAlreadyInstalled() {
        let last = ReleaseNotes.highlights.last!.after
        XCTAssertEqual(ReleaseNotes.changes(since: last).count, ReleaseNotes.highlights.count)
        XCTAssertEqual(ReleaseNotes.changes(since: last + 1).count, ReleaseNotes.highlights.count - 1)
        XCTAssertTrue(ReleaseNotes.changes(since: UInt64.max).isEmpty)
    }
}
