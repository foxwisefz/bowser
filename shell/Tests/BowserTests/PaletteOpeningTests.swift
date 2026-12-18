import AppKit
import XCTest
@testable import Bowser

@MainActor final class PaletteOpeningTests: XCTestCase {
    func testOpenWithLearnedLists() async throws {
        _ = NSApplication.shared
        let profile = Profile(id: "palette-" + UUID().uuidString, name: "Fixture", tint: nil, icon: nil, uuid: nil)
        let account = profile.siteAccount
        let owner = BrowserWindowController(profile: profile)
        let bar = CommandBar.shared
        defer {
            bar.hide()
            owner.window?.close()
            try? ListSuggestions.shared.clear(account)
            try? ListLibrary.shared.replace([], for: account)
        }
        owner.window?.makeKeyAndOrderFront(nil)
        let count = Int(ProcessInfo.processInfo.environment["PALETTE_LIST_COUNT"] ?? "40") ?? 40
        let lists = (0..<count).map { i in
            LearnedList(id: UUID(), name: "Issues \(i)", page: URL(string: "https://fixture.test/issues/\(i)")!,
                        kind: "table", heading: "Issues", route: "/issues/", verified: Date())
        }
        try ListLibrary.shared.replace(lists, for: account)
        try ListSuggestions.shared.set(true, host: "fixture.test", account: account)
        if ProcessInfo.processInfo.environment["PALETTE_IDLE"] == "1" {
            bar.prepareWhenIdle(for: owner)
            try await Task.sleep(for: .milliseconds(1800))
            XCTAssertFalse(bar.isVisible)
            XCTAssertTrue(owner.window?.isVisible == true)
            XCTAssertFalse(NSApp.keyWindow is NSPanel)
        }
        var times = [Double]()
        for _ in 0..<12 {
            let start = ProcessInfo.processInfo.systemUptime
            bar.show(for: owner)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertTrue(NSApp.keyWindow?.firstResponder is NSTextView)
            bar.hide()
            try await Task.sleep(for: .milliseconds(30))
        }
        print("Palette open to focus ms", times)
    }
}
