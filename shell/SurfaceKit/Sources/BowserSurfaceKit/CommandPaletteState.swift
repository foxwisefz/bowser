import AppKit
import Combine

@MainActor public protocol BrowserScreenActivating: AnyObject { func activateScreen() }

@MainActor public final class CommandPaletteState: ObservableObject {
public struct TabCandidate: Equatable {
    public init(id: UInt64, title: String, url: String, profile: String, favicon: String? = nil) {
        self.id = id; self.title = title; self.url = url; self.profile = profile; self.favicon = favicon
    }
    public let id: UInt64
    public let title: String
    public let url: String
    public let profile: String
    public var favicon: String? = nil
  }
public struct Live: Equatable {
    public enum Action: Equatable { case open(String), repository(String), item(String), source(String), variant(Int), learning, watch, waiting }
    public let title: String
    public let detail: String
    public let badge: String
    public let action: Action
    public init(_ title: String, _ detail: String, _ badge: String, _ action: Action) {
        self.title = title; self.detail = detail; self.badge = badge; self.action = action
    }
}
public struct Result: Equatable {
    public private(set) var live: Live?
    public init(live: Live, query: String) {
        self.init(tab: nil, query: query)
        self.live = live
    }
    public init(tab: TabCandidate?, query: String) { self.tab = tab; self.query = query; self.history = nil }
    public init(history: HistorySearchItem, query: String) { self.tab = nil; self.query = query; self.history = history }

    public let tab: TabCandidate?
    public let query: String
    public let history: HistorySearchItem?
    public var title: String {
      live?.title ?? history.map { $0.title.isEmpty ? $0.url : $0.title } ?? tab.map { $0.title.isEmpty ? ($0.url.isEmpty ? "New Tab" : $0.url) : $0.title }
        ?? "Open or search: \(query)"
    }
    public var detail: String { live?.detail ?? history?.snippet ?? tab.map { "Switch to tab · \($0.url)" } ?? "Open in a new tab" }
  }


    public enum Scope: String, CaseIterable {
        case all = "All", tabs = "Tabs", history = "History", commands = "Commands"
    }
    public var scope: Scope = .all
    public var historyLoading = false
    public var historyMessage: String?
    public let modScope = ModScopeChoice()
    public var results: [Result] = []
    public var suggestedCommand: String?
    public var liveResults: [Live]?
    public var siteResults: [HistorySearchItem] = []
    public var historyResults: [HistorySearchItem] = []
    public var searchHistory: (String) -> Void = { _ in }
    public var query = ""
    public var placeholder = "Search, address, or :command"
    public var selected = 0
    public var opensInCurrentTab = false
    public var profile = "default"
    public var active: UInt64?
    public var tabs: () -> [TabCandidate] = { [] }
    public var commands: () -> [String: String] = { [:] }
    public var closeTab: (UInt64) -> Void = { _ in }
    public func closeSelectedTab() {
        guard results.indices.contains(selected), let tab = results[selected].tab,
              !SurfaceServices.shared.keptTabs.contains(tab.id) else { return }
        closeTab(tab.id)
    }
    public var choose: (Result) -> Void = { _ in }
    public var command: (String) -> Void = { _ in }
    public var dismiss: () -> Void = {}
    public var resize: (CGFloat) -> Void = { _ in }
    public var refresh: () -> Void = {}
    public var focus: () -> Void = {}
    public init() {}
}
