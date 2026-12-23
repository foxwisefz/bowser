import AppKit
import WebKit
import Combine
import HistoryCore
import BowserSurfaceKit

fileprivate struct HistoryPreferences: Codable {
    var enabled = false
    var images = true
    var recall: Bool?
    var gmail: Bool?
    var days = 90
    var exclusions: [String] = []
}

@MainActor final class HistoryController: NSObject, ObservableObject, HistorySettingsPresentation, WKScriptMessageHandler {
    static let shared = HistoryController()
    private let directory: URL
    private var preferencesFile: URL { directory.appendingPathComponent("preferences.json") }
    fileprivate var preferences: [String: HistoryPreferences] = [:]
    fileprivate let worker: HistoryWorkerClient
    fileprivate let repository: HistoryRepository
    private struct Visit {
        var id = UUID().uuidString
        var url: String
        var title: String
        var seen = Date()
        var typedHost: String?
        var previewAttempted = false
        var savedTitle: String?
        var saving = false
        var retryAfter = Date.distantPast
    }
    private var visits: [UInt64: Visit] = [:]
    private var urlChanges: [UInt64: Task<Void, Never>] = [:]
    fileprivate var recordingErrors: [String: String] = [:]
    fileprivate var settingsError: String?
    var recordingIssue: String? { settingsError ?? recordingErrors[selectedProfile] }
    private var timer: Timer?
    private var subscriptions: Set<AnyCancellable> = []
    private var pressure: DispatchSourceMemoryPressure?
    private var memoryPressure: DispatchSource.MemoryPressureEvent = .normal
    private var captureErrors: [String: String] = [:]
    private var captureRetry = Date.distantPast
    private var wasResourceLimited = false
    private var retryAfter = Date.distantPast
    private var workerError: String?
    private var captureID: UInt64?
    private var captureURL = ""
    private var token = ""
    private var pending: [(String, HistoryRecord)] = []
    private var processing = false
    private var indexCounts: [String: Int] = [:]
    fileprivate var profileStats: [String: HistoryStats] = [:]
    private var forgottenPosts = [UInt64: Set<String>]()
    private var suppressedPages: [UInt64: String] = [:]
    fileprivate var lastWork = Date.distantPast
    private var queryTask: Task<Void, Never>?
    fileprivate var revision = 0
    @Published var selectedProfile = "default" {
        didSet {
            excludedSites = settings.exclusions.joined(separator: "\n")
            presentStats()
            refreshStatus()
            search()
        }
    }
    @Published var excludedSites = ""
    @Published private(set) var searchError: String?
    fileprivate let historyChanged = PassthroughSubject<Void, Never>()
    @Published private(set) var status = "Enable history search to remember pages you visit."
    @Published private(set) var storageText = "Up to 128 MB and 10,000 items per profile."
    @Published private(set) var storageWarning: String?
    private var settings: HistoryPreferences { preferences[selectedProfile] ?? HistoryPreferences() }
    var profiles: [ProfileDisplay] {
        Profile.all.map { ProfileDisplay(id: $0.id, name: $0.name, draft: ProfileDraft(name: $0.name, character: $0.avatar, tint: $0.tint, icon: $0.icon)) }
    }
    var enabled: Bool { get { settings.enabled } set { change { $0.enabled = newValue }; if newValue { downloadModel() } } }
    var gmailEnabled: Bool { get { settings.gmail == true } set { change { $0.gmail = newValue } } }
    var recallEnabled: Bool { get { settings.recall ?? true } set { change { $0.recall = newValue } } }
    var includeImages: Bool { get { settings.images } set { change { $0.images = newValue } } }
    var retentionDays: Int { get { settings.days } set { change { $0.days = max(1, min(365, newValue)) }; search() } }
    var isDownloading: Bool { HistoryModelDownload.shared.downloading }
    var modelReady: Bool { HistoryModelDownload.shared.ready }
    private override convenience init() { self.init(directory: BowserPaths.home.appendingPathComponent("history", isDirectory: true)) }
    init(directory: URL) {
        self.directory = directory
        worker = HistoryWorkerClient(directory: directory, model: HistoryModelDownload.file)
        repository = HistoryRepository(directory: directory)
        if let data = try? Data(contentsOf: directory.appendingPathComponent("preferences.json")), let decoded = try? JSONDecoder().decode([String: HistoryPreferences].self, from: data) { preferences = decoded }
        super.init()
        for (profile, pref) in preferences where pref.enabled { indexCounts[profile] = 1 }
        excludedSites = settings.exclusions.joined(separator: "\n")
        HistoryModelDownload.shared.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let source = self.pressure else { return }
            self.updatePressure(source.data)
        }
        source.resume(); pressure = source
        startTimerIfNeeded()
    }
    func attach(_ view: EngineView) {
        let controller = view.webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "bowserHistory", contentWorld: HistoryCapture.world)
        controller.add(self, contentWorld: HistoryCapture.world, name: "bowserHistory")
        startTimerIfNeeded()
    }
    private func startTimerIfNeeded() {
        guard timer == nil, preferences.values.contains(where: \.enabled) else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    private func change(_ mutate: (inout HistoryPreferences) -> Void) {
        objectWillChange.send()
        var value = settings; mutate(&value)
        var updated = preferences; updated[selectedProfile] = value
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(updated).write(to: preferencesFile, options: .atomic)
        } catch {
            settingsError = "History settings could not be saved. Your previous settings are still in use."
            refreshStatus(); return
        }
        preferences = updated; settingsError = nil
        revision += 1; pending.removeAll { $0.0 == selectedProfile }
        historyChanged.send()
        let profile = selectedProfile, generation = revision
        Task { await repository.invalidate(profile: profile, generation: generation) }
        if !value.enabled { visits = visits.filter { EngineView.live[$0.key]?.profileId != profile } }
        worker.stop(); workerError = nil; retryAfter = .distantPast
        stopCapture(); startTimerIfNeeded(); refresh()
    }
    func downloadModel() { HistoryModelDownload.shared.download() }
    func showSettings() { SettingsWindow.shared.show(select: "history") }
    func showBrowser() { (NSApp.delegate as? AppDelegate)?.openHistory(forProfile: selectedProfile) }
    func updatePressure(_ event: DispatchSource.MemoryPressureEvent) {
        memoryPressure = event.contains(.normal) ? .normal : event
        refresh()
    }
    var isResourceLimited: Bool { memoryPressure.contains(.warning) || pauseReason != nil }
    var canCaptureText: Bool { pauseReason == nil }
    fileprivate func captureNotice(profile: String?, recalling: Bool) -> String? {
        if let profile, preferences[profile]?.enabled != true { return "Visit recording is off" }
        if recalling, let profile, preferences[profile]?.recall == false { return "Recall is off" }
        if let error = profile.flatMap({ captureErrors[$0] }) { return error }
        if let reason = pauseReason { return "Capture paused because " + reason }
        if memoryPressure.contains(.warning) { return "Text only · Low memory" }
        return nil
    }
    func permits(profile: String, url: String) -> Bool {
        guard let pref = preferences[profile], pref.enabled else { return false }
        return HistoryPolicy.permits(url, exclusions: pref.exclusions)
    }
    private func canRecordVisits(_ view: EngineView) -> Bool {
        preferences[view.profileId]?.enabled == true && view.usesPersistentDataStore
    }
    func navigationChanged(_ view: EngineView, typedHost: String? = nil) {
        urlChanges.removeValue(forKey: view.webviewId)?.cancel()
        if captureID == view.webviewId { stopCapture() }
        suppressedPages.removeValue(forKey: view.webviewId)
        recordVisit(view, committed: true, typedHost: typedHost)
    }
    func urlChanged(_ view: EngineView) {
        let id = view.webviewId
        urlChanges.removeValue(forKey: id)?.cancel()
        guard canRecordVisits(view) else { return }
        // KVO can precede isLoading/didStart. Wait for that delegate turn so
        // a provisional URL is not mistaken for a same-document navigation.
        urlChanges[id] = Task { [weak self, weak view] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let view else { return }
            self.urlChanges.removeValue(forKey: id)
            self.recordVisit(view, allowURLChange: true)
        }
    }
    func forget(_ view: EngineView) {
        urlChanges.removeValue(forKey: view.webviewId)?.cancel()
        forgottenPosts.removeValue(forKey: view.webviewId)
        visits.removeValue(forKey: view.webviewId); suppressedPages.removeValue(forKey: view.webviewId)
    }
    func recordVisit(_ view: EngineView, committed: Bool = false, allowURLChange: Bool = false, typedHost: String? = nil) {
        guard canRecordVisits(view), !view.isHistoryPage, (committed || (view.historyNavigationCommitted && !view.webView.isLoading)),
              let url = view.webView.url?.absoluteString, permits(profile: view.profileId, url: url),
              suppressedPages[view.webviewId] != url else { return }
        if !committed, !allowURLChange, let previous = visits[view.webviewId], previous.url != url { return }
        if committed || visits[view.webviewId]?.url != url { forgottenPosts.removeValue(forKey: view.webviewId) }
        suppressedPages.removeValue(forKey: view.webviewId)
        let loadedTitle = view.webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let address = view.webView.url
        let fallback = address?.isFileURL == true ? address?.lastPathComponent : address?.host
        let title = String((loadedTitle.isEmpty ? fallback ?? url : loadedTitle).prefix(240))
        var visit: Visit
        if !committed, let previous = visits[view.webviewId], previous.url == url {
            guard !previous.saving, Date() >= previous.retryAfter, previous.savedTitle != title else { return }
            visit = previous; visit.title = title
        } else { visit = Visit(url: url, title: title) }
        if let typedHost, permits(profile: view.profileId, url: "https://" + typedHost) { visit.typedHost = typedHost }
        visit.saving = true
        visits[view.webviewId] = visit
        let profile = view.profileId, generation = revision, days = preferences[profile]?.days ?? 90, viewID = view.webviewId
        Task {
            do {
                let stats = try await repository.record(profile: profile, id: visit.id,
                    value: HistoryRecord(url: url, title: title, text: "", seen: visit.seen), typedHost: visit.typedHost, days: days, generation: generation)
                if visits[viewID]?.id == visit.id { visits[viewID]?.saving = false; visits[viewID]?.savedTitle = stats == nil ? nil : title }
                guard revision == generation else { return }
                recordingErrors.removeValue(forKey: profile); updateStats(stats, profile: profile); refreshStatus()
                // The final title may arrive while the initial visit is being saved.
                if let current = EngineView.live[viewID], visits[viewID]?.id == visit.id { recordVisit(current) }
            } catch {
                if visits[viewID]?.id == visit.id { visits[viewID]?.saving = false; visits[viewID]?.retryAfter = Date().addingTimeInterval(30) }
                guard revision == generation else { return }
                recordingErrors[profile] = "Visits could not be saved. Check available disk space. Bowser will retry automatically."
                refreshStatus()
            }
        }
    }
    private var pauseReason: String? {
        if EngineView.live.values.contains(where: { $0.webView.cameraCaptureState != .none || $0.webView.microphoneCaptureState != .none }) { return "a camera or microphone is in use" }
        if CaptureMode.shared.pausesHistoryCapture { return "Capture Mode or window sharing is active" }
        if memoryPressure.contains(.critical) { return "memory pressure is critical" }
        if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical { return "the Mac is under thermal pressure" }
        return nil
    }
    private func refreshStatus() {
        let message = status(for: selectedProfile)
        if status != message { status = message }
    }
    fileprivate func status(for profile: String) -> String {
        let recordingIssue = settingsError ?? recordingErrors[profile]
        let enabled = preferences[profile]?.enabled == true
        let message: String
        if let recordingIssue { message = recordingIssue }
        else if !enabled { message = "Visit recording is off for this profile. Saved history is still available." }
        else if let reason = pauseReason { message = "Visits keep saving. Content capture and visual search are paused because \(reason)." }
        else if let error = captureErrors[profile] { message = error }
        else if memoryPressure.contains(.warning) { message = "Saving text only. Images and AI indexing will resume when memory pressure drops." }
        else if isDownloading { message = "Visits keep saving. Downloading the visual search model." }
        else if let error = HistoryModelDownload.shared.error { message = error }
        else if let workerError { message = workerError }
        else { message = modelReady ? "Saving visits and page content on this Mac." : "Saving visits. Download the model to search by description and appearance." }
        return message
    }
    func refresh() {
        let anyEnabled = preferences.values.contains(where: \.enabled)
        if !anyEnabled { timer?.invalidate(); timer = nil }
        let limited = isResourceLimited
        if !canCaptureText { stopCapture(); pending.removeAll() }
        if limited && !wasResourceLimited {
            worker.stop()
            for index in pending.indices { pending[index].1.image = nil }
        }
        if limited != wasResourceLimited {
            objectWillChange.send()
            if let captureID, let view = EngineView.live[captureID] {
                // Keep the same token and visibility timers across pressure changes.
                view.webView.callAsyncJavaScript("globalThis.__bowserHistory?.setImages(images)",
                    arguments: ["images": !limited && preferences[view.profileId]?.images == true],
                    in: nil, in: HistoryCapture.world) { _ in }
            }
        }
        wasResourceLimited = limited
        let browser = anyEnabled ? BrowserWindowController.all.first { $0.window?.isKeyWindow == true && $0.window?.isMiniaturized != true } : nil
        let view = browser?.activeTab.flatMap { canRecordVisits($0) ? $0 : nil }
        if let view { recordVisit(view) }
        if canCaptureText, NSApp.isActive, let view, !view.isSleeping, !view.isHistoryPage,
           suppressedPages[view.webviewId] != view.webView.url?.absoluteString,
           !view.webView.isLoading,
           let url = view.webView.url?.absoluteString, permits(profile: view.profileId, url: url) {
            if captureID != view.webviewId || captureURL != url {
                stopCapture(); captureID = view.webviewId; captureURL = url; token = UUID().uuidString
                let expectedToken = token
                view.webView.evaluateJavaScript(HistoryCapture.script, in: nil, in: HistoryCapture.world) { [weak self, weak view] result in
                    guard let self, let view, self.token == expectedToken, case .success = result else { return }
                    view.webView.callAsyncJavaScript("globalThis.__bowserHistory?.start(token,images,recall)",
                        arguments: ["token": expectedToken, "images": !self.isResourceLimited && self.preferences[view.profileId]?.images == true,
                                    "recall": self.preferences[view.profileId]?.recall != false && view.webView.url.map { HistoryPolicy.allowsFeed($0, gmail: self.preferences[view.profileId]?.gmail == true) } == true], in: nil, in: HistoryCapture.world) { _ in }
                }
            }
        } else { stopCapture() }
        if !limited, let view { capturePreview(view) }
        refreshStatus()
        if canCaptureText { drain() }
        if Date().timeIntervalSince(lastWork) > 30 && !processing { worker.stop() }
    }
    /// One bounded preview per committed page, only after it settles in the foreground.
    /// Calls, private pages, exclusions and visible editable/sensitive content skip it.
    private func capturePreview(_ view: EngineView) {
        guard NSApp.isActive, !view.isHistoryPage, !view.webView.isLoading, !view.isSleeping, view.window?.isKeyWindow == true,
              view.webView.url?.isFileURL == false, view.webView.url?.host != "mail.google.com",
              preferences[view.profileId]?.images == true, let visit = visits[view.webviewId],
              visit.savedTitle != nil,
              !visit.previewAttempted, Date().timeIntervalSince(visit.seen) >= 2,
              view.webView.url?.absoluteString == visit.url, permits(profile: view.profileId, url: visit.url),
              view.webView.bounds.width > 100, view.webView.bounds.height > 80 else { return }
        visits[view.webviewId]?.previewAttempted = true
        let generation = revision, profile = view.profileId, days = preferences[profile]?.days ?? 90
        view.webView.evaluateJavaScript(HistoryCapture.validatePreview, in: nil, in: HistoryCapture.world) { [weak self, weak view] result in
            guard let self, let view, case .success(let allowed as Bool) = result, allowed,
                  !self.isResourceLimited, self.revision == generation, self.visits[view.webviewId]?.id == visit.id,
                  view.webView.url?.absoluteString == visit.url, view.window?.isKeyWindow == true else { return }
            let configuration = HistoryCapture.previewConfiguration(bounds: view.webView.bounds, scale: view.window?.backingScaleFactor ?? 1)
            let trackSnapshot = view.usesPersistentDataStore
            if trackSnapshot { PlaybackRecorder.shared.record(.historyPreview) }
            view.webView.takeSnapshot(with: configuration) { [weak self, weak view] image, _ in
                if trackSnapshot { PlaybackRecorder.shared.record(image == nil ? .snapshotFailed : .snapshotDone) }
                guard let self, let view, !self.isResourceLimited, self.revision == generation,
                      self.visits[view.webviewId]?.id == visit.id, view.webView.url?.absoluteString == visit.url,
                      let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let data = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.55]), data.count <= 64_000 else { return }
                Task {
                    do { let stats = try await self.repository.preview(profile: profile, id: visit.id, data: data, days: days, generation: generation); self.updateStats(stats, profile: profile) }
                    catch { self.workerError = "A page preview could not be saved. Visit history is still available." }
                }
            }
        }
    }
    private func stopCapture() {
        if let captureID, let view = EngineView.live[captureID] {
            view.webView.evaluateJavaScript("globalThis.__bowserHistory?.stop()", in: nil, in: HistoryCapture.world) { _ in }
        }
        captureID = nil; captureURL = ""; token = ""
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, canCaptureText,
              let id = captureID, let view = EngineView.live[id], message.webView === view.webView,
              NSApp.isActive, view.usesPersistentDataStore, !view.isSleeping, !view.isHistoryPage,
              BrowserWindowController.host(of: id)?.window?.isKeyWindow == true,
              BrowserWindowController.host(of: id)?.activeTab === view,
              let body = message.body as? [String: Any], body["token"] as? String == token,
              body["url"] as? String == captureURL, view.webView.url?.absoluteString == captureURL,
              permits(profile: view.profileId, url: captureURL),
              let records = body["records"] as? [[String: Any]], records.count <= 4 else { return }
        let profile = view.profileId, expected = token
        let local = view.webView.url?.isFileURL == true
        for raw in records {
            guard let url = raw["url"] as? String, let text = raw["text"] as? String,
                  HistoryPolicy.permits(url, exclusions: preferences[profile]?.exclusions ?? []),
                  local ? url == captureURL : URL(string: url)?.isFileURL == false else { continue }
            let post = raw["post"] as? Bool == true
            if post {
                guard forgottenPosts[id]?.contains(url) != true, preferences[profile]?.recall != false, let page = view.webView.url,
                      HistoryPolicy.allowsFeed(page, gmail: preferences[profile]?.gmail == true), let link = URL(string: url), link.host == page.host ||
                      (page.host == "www.x.com" && link.host == "x.com"), HistoryPolicy.allowsFeed(link, gmail: preferences[profile]?.gmail == true) else { continue }
            }
            let record = HistoryRecord(url: url, title: raw["title"] as? String ?? "", text: text, appearance: raw["appearance"] as? String ?? "")
            // An image without alt text has content only after its crop finishes.
            guard record.validated(requireContent: !(raw["image"] is [String: Any])) != nil else { continue }
            if !isResourceLimited, !local, preferences[profile]?.images == true, let rect = raw["image"] as? [String: Any], let src = rect["src"] as? String,
               let x = rect["x"] as? Double, let y = rect["y"] as? Double, let width = rect["width"] as? Double, let height = rect["height"] as? Double,
               [x,y,width,height].allSatisfy(\.isFinite), width >= (post ? 24 : 100), height >= (post ? 24 : 80), x >= 0, y >= 0,
               x+width <= view.webView.bounds.width, y+height <= view.webView.bounds.height {
                let configuration = WKSnapshotConfiguration()
                configuration.rect = CGRect(x: x, y: y, width: width, height: height)
                configuration.snapshotWidth = post ? 96 : 384; configuration.afterScreenUpdates = false
                view.webView.callAsyncJavaScript(HistoryCapture.validateImage, arguments: ["rect": ["x": x, "y": y, "width": width, "height": height], "src": src], in: nil, in: HistoryCapture.world) { [weak self, weak view] validation in
                    guard let self, let view, self.token == expected, self.canCaptureText,
                          NSApp.isActive, view.webView.url?.absoluteString == self.captureURL,
                          BrowserWindowController.host(of: id)?.window?.isKeyWindow == true,
                          BrowserWindowController.host(of: id)?.activeTab === view else { return }
                    guard !self.isResourceLimited, case .success(let valid as Bool) = validation, valid else { self.enqueue(record, profile: profile); return }
                    let trackSnapshot = view.usesPersistentDataStore
                    if trackSnapshot { PlaybackRecorder.shared.record(.thumbnail) }
                    view.webView.takeSnapshot(with: configuration) { [weak self, weak view] image, _ in
                        if trackSnapshot { PlaybackRecorder.shared.record(image == nil ? .snapshotFailed : .snapshotDone) }
                    guard let self, let view, self.token == expected, view.webView.url?.absoluteString == self.captureURL,
                          NSApp.isActive, BrowserWindowController.host(of: id)?.window?.isKeyWindow == true,
                          BrowserWindowController.host(of: id)?.activeTab === view, self.canCaptureText, self.permits(profile: profile, url: record.url) else { return }
                    var captured = record
                    if !self.isResourceLimited, let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                       let bytes = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.65]), bytes.count <= 128_000 { captured.image = bytes }
                    self.enqueue(captured, profile: profile)
                    }
                }
            } else { enqueue(record, profile: profile) }
        }
    }
    func enqueue(_ record: HistoryRecord, profile: String) {
        guard canCaptureText, record.validated() != nil, permits(profile: profile, url: record.url) else { return }
        if pending.count >= 48 { pending.removeFirst() }
        pending.append((profile, record)); drain()
    }
    private func drain() {
        guard !processing, canCaptureText else { return }
        if !pending.isEmpty {
            guard Date() >= captureRetry else { return }
            let (profile, value) = pending.removeFirst()
            let generation = revision
            processing = true
            Task {
                defer { processing = false; if !pending.isEmpty { drain() } }
                guard revision == generation, canCaptureText, permits(profile: profile, url: value.url) else { return }
                var record = value
                if isResourceLimited { record.image = nil }
                guard record.validated() != nil else { return }
                do {
                    let stats = try await repository.capture(profile: profile, value: record,
                        days: preferences[profile]?.days ?? 90, generation: generation)
                    guard revision == generation else { return }
                    captureErrors.removeValue(forKey: profile)
                    updateStats(stats, profile: profile)
                } catch {
                    guard revision == generation, canCaptureText else { return }
                    captureErrors[profile] = "Content couldn’t be saved. Retrying…"
                    captureRetry = Date().addingTimeInterval(10)
                    if pending.count < 48 { pending.insert((profile, record), at: 0) }
                    refreshStatus()
                }
            }
            return
        }
        guard !isResourceLimited, Date() >= retryAfter, modelReady,
              let profile = indexCounts.first(where: { $0.value > 0 && preferences[$0.key]?.enabled == true })?.key else { return }
        let request = HistoryRequest("index", profile: profile, days: preferences[profile]?.days ?? 90)
        processing = true; lastWork = Date()
        let generation = revision
        Task {
            defer { processing = false; if !pending.isEmpty { drain() } }
            guard revision == generation, !isResourceLimited else { return }
            do {
                let response = try await worker.send(request)
                guard revision == generation else { return }
                if let error = response.error { workerError = error; retryAfter = Date().addingTimeInterval(60) }
                else { workerError = nil }
                updateStats(response.stats, profile: profile)
            } catch { if revision == generation && !isResourceLimited { workerError = "History indexing paused. It will retry automatically."; retryAfter = Date().addingTimeInterval(60) } }
        }
    }
    fileprivate func updateStats(_ stats: HistoryStats?, profile: String) {
        guard let stats else { return }
        indexCounts[profile] = stats.pending
        profileStats[profile] = stats
        if selectedProfile == profile { presentStats() }
        else { objectWillChange.send() }
    }
    private func presentStats() {
        (storageText, storageWarning) = storage(for: selectedProfile)
    }
    fileprivate func storage(for profile: String) -> (String, String?) {
        guard let stats = profileStats[profile] else {
            return ("Up to 128 MB and 10,000 items per profile.", nil)
        }
        let storageText = "\((stats.visits ?? 0).formatted()) visits · \(stats.records.formatted()) content captures · \(ByteCountFormatter.string(fromByteCount: stats.bytes, countStyle: .memory)) of 128 MB · \(stats.pending) awaiting visual search"
        let storageWarning: String?
        switch stats.capacityState {
        case .normal: storageWarning = nil
        case .nearLimit:
            storageWarning = "History is nearing its limit. The oldest items will be removed automatically at 128 MB or 10,000 items."
        case .trimmed(let cleanup):
            let count = cleanup.removedCount.formatted(), noun = cleanup.removedCount == 1 ? "item" : "items"
            storageWarning = "History reached its limit. \(count) older \(noun) removed in total to stay within 128 MB and 10,000 items. Last removal: \(cleanup.lastRemovedAt.formatted(date: .abbreviated, time: .shortened))."
        }
        return (storageText, storageWarning)
    }
    static func item(_ hit: HistoryHit, profile: String = "") -> HistorySearchItem {
        let post = hit.record.isPost
        let link = URL(string: hit.record.url)
        let legacy = !post && hit.isVisit != true && link?.host == "x.com" && link?.pathComponents.contains("status") == true
        let title = legacy ? "@" + (link?.pathComponents.dropFirst().first ?? "") : hit.record.title
        return HistorySearchItem(id: profile + ":" + hit.id, url: hit.record.url, title: title,
            snippet: post ? hit.record.text : String(hit.record.content.prefix(legacy ? 800 : 240)), seen: hit.record.seen, image: hit.record.image,
            profile: profile, key: hit.id, isVisit: hit.isVisit == true, encounters: hit.encounters ?? [])
    }
    func sites(profile: String, query: String) async -> [HistorySearchItem] {
        guard let pref = preferences[profile] else { return [] }
        let generation = revision
        let sites = try? await repository.sites(profile: profile, query: query, days: pref.days, exclusions: pref.exclusions)
        guard generation == revision, !Task.isCancelled else { return [] }
        return (sites ?? []).map {
            HistorySearchItem(id: "site:" + $0.url, url: $0.url, title: $0.title,
                              snippet: "", seen: $0.seen, image: nil, profile: profile)
        }
    }

    private func rankingAccount(_ profile: String) -> String? {
        Profile.all.first { $0.id == profile }?.siteAccount
    }

    private func forgetRanking(_ profile: String) {
        guard let account = rankingAccount(profile) else { return }
        Task { try? await LocalRanking.shared.reset(account, kind: .history) }
    }

    func recordChoice(_ item: HistorySearchItem, query: String, results: [HistorySearchItem]) {
        let phrase = RecallQuery(query)?.text ?? query
        guard phrase.count >= 3, !phrase.contains("://"), results.contains(where: { $0.id == item.id }),
              let first = results.first, first.profile == item.profile,
              permits(profile: item.profile, url: item.url), let account = rankingAccount(item.profile) else { return }
        Task {
            await LocalRanking.shared.record(account, kind: .history, query: phrase,
                                             first: first.url, chosen: item.url)
        }
    }

    fileprivate func ranked(_ items: [HistorySearchItem], profile: String, query: String) async -> [HistorySearchItem] {
        guard items.count > 1, query.count >= 3, !isResourceLimited, preferences[profile]?.enabled == true,
              let account = rankingAccount(profile) else { return items }
        return await LocalRanking.shared.history(items, account: account, query: query)
    }

    func search(profile: String, query: String, personalize: Bool = true,
                onLocalMatches: (([HistorySearchItem]) -> Void)? = nil) async -> [HistorySearchItem] {
        guard preferences[profile] != nil else { return [] }
        let generation = revision
        lastWork = Date()
        do {
            let (hits, stats) = try await repository.browse(profile: profile, query: query, limit: 20, days: preferences[profile]?.days ?? 90)
            updateStats(stats, profile: profile)
            func uniquePages(_ hits: [HistoryHit]) -> [HistorySearchItem] {
                var seen = Set<String>()
                return hits.filter {
                    seen.insert($0.record.url).inserted && HistoryPolicy.permits($0.record.url, exclusions: self.preferences[profile]?.exclusions ?? [])
                }.prefix(20).map { Self.item($0, profile: profile) }
            }
            guard !Task.isCancelled, generation == revision else { return [] }
            var local = uniquePages(hits)
            let recall = RecallQuery(query)
            guard !query.isEmpty, recall?.isEmpty != true, !isResourceLimited else { return local }
            onLocalMatches?(local)
            if modelReady, local.count < 20 || recall != nil {
                let request = HistoryRequest("search", profile: profile, query: query, days: preferences[profile]?.days ?? 90)
                if let response = try? await worker.send(request), response.error == nil {
                    local = uniquePages(recall == nil ? hits + response.hits : response.hits + hits)
                }
            }
            guard !Task.isCancelled, generation == revision else { return [] }
            if personalize { local = await ranked(local, profile: profile, query: query) }
            return generation == revision && !Task.isCancelled ? local : []
        } catch { searchError = "History could not be read. Your saved data has not been cleared."; return [] }
    }
    /// Settings only needs the current storage figures, never a tab's search results.
    func search() {
        let profile = selectedProfile
        queryTask?.cancel()
        searchError = nil
        queryTask = Task {
            do {
                let (_, stats) = try await repository.browse(profile: profile, limit: 1, days: settings.days)
                if !Task.isCancelled { updateStats(stats, profile: profile) }
            } catch { if !Task.isCancelled { searchError = "History could not be read." } }
        }
    }
    func open(_ item: HistorySearchItem) {
        (NSApp.delegate as? AppDelegate)?.reopenHistoryPage(item.url, profile: item.profile.isEmpty ? selectedProfile : item.profile)
    }
    func delete(_ item: HistorySearchItem) { delete([item]) }
    func delete(_ items: [HistorySearchItem], onFailure: @escaping (String) -> Void = { _ in }) {
        revision += 1; worker.stop(); stopCapture(); pending.removeAll()
        let generation = revision
        let groups = Dictionary(grouping: items, by: { $0.profile.isEmpty ? selectedProfile : $0.profile })
        for (profile, removed) in groups {
            guard let account = rankingAccount(profile) else { continue }
            let urls = Set(removed.map(\.url))
            Task { await LocalRanking.shared.forget(account, kind: .history, ids: urls) }
        }
        let ids = Set(items.map(\.key))
        for item in items where !item.isVisit && (item.key.hasPrefix("post:") || item.url.contains("/status/")) {
            for view in EngineView.live.values where item.profile == view.profileId &&
                URL(string: item.url)?.host == view.webView.url?.host {
                forgottenPosts[view.webviewId, default: []].insert(item.url)
            }
        }
        for (id, visit) in visits.filter({ ids.contains($0.value.id) }) {
            suppressedPages[id] = visit.url; visits.removeValue(forKey: id)
        }
        Task {
            do {
                for (profile, items) in groups {
                    let stats = try await repository.delete(profile: profile, visits: items.filter(\.isVisit).map(\.key), records: items.filter { !$0.isVisit }.map(\.key), generation: generation)
                    updateStats(stats, profile: profile)
                }
                historyChanged.send(); search()
            } catch {
                historyChanged.send()
                onFailure("Some selected history could not be deleted. Retry to finish.")
            }
        }
    }
    func clear() {
        forgetRanking(selectedProfile)
        revision += 1; pending.removeAll { $0.0 == selectedProfile }
        for view in EngineView.live.values where view.profileId == selectedProfile {
            suppressedPages[view.webviewId] = view.webView.url?.absoluteString
        }
        worker.stop(); stopCapture()
        let profile = selectedProfile, generation = revision
        visits = visits.filter { EngineView.live[$0.key]?.profileId != profile }
        Task {
            do { let stats = try await repository.delete(profile: profile, all: true, generation: generation); updateStats(stats, profile: profile); historyChanged.send(); search() }
            catch { searchError = "History could not be cleared. Your saved data remains available." }
        }
    }
    func saveExclusions() {
        let rules = HistoryPolicy.normalizedExclusions(excludedSites)
        change { $0.exclusions = rules }
        guard settings.exclusions == rules else { return }
        forgetRanking(selectedProfile)
        excludedSites = rules.joined(separator: "\n")
        let profile = selectedProfile, generation = revision
        Task {
            do {
                for host in rules { let stats = try await repository.delete(profile: profile, host: host, generation: generation); updateStats(stats, profile: profile) }
                historyChanged.send(); search()
            } catch { searchError = "Excluded-site history could not be removed. Retry to finish." }
        }
    }
}

/// A History tab owns its search task, filters and cursor. Capture, storage and
/// the embedding worker remain shared with Settings and the command palette.
@MainActor final class HistoryTabModel: ObservableObject, HistoryPresentation {
    private let source: HistoryController
    private var subscriptions = Set<AnyCancellable>()
    private var queryTask: Task<Void, Never>?
    private var resultLimit = 60
    @Published var selectedProfile: String { didSet { search(clearResults: oldValue != selectedProfile) } }
    @Published var nearby: Date? { didSet { search(clearResults: true) } }
    @Published var recalling = false { didSet { search(clearResults: true) } }
    @Published var query = "" { didSet { search(clearResults: oldValue != query) } }
    @Published var allProfiles = false { didSet { search(clearResults: oldValue != allProfiles) } }
    @Published var dateFilter = "all" { didSet { search(clearResults: oldValue != dateFilter) } }
    @Published var siteFilter = "" { didSet { search(clearResults: oldValue != siteFilter) } }
    @Published private(set) var hasMore = false
    @Published private(set) var searchError: String?
    @Published private(set) var results: [HistorySearchItem] = []
    @Published private(set) var isSearching = false

    init(source: HistoryController, profile: String) {
        self.source = source
        selectedProfile = profile
        source.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        source.historyChanged.sink { [weak self] in self?.search(clearResults: true) }.store(in: &subscriptions)
    }

    var profiles: [ProfileDisplay] { source.profiles }
    var enabled: Bool { source.preferences[selectedProfile]?.enabled == true }
    var recordingIssue: String? { source.settingsError ?? source.recordingErrors[selectedProfile] }
    var status: String { source.status(for: selectedProfile) }
    var storageText: String { source.storage(for: selectedProfile).0 }
    var storageWarning: String? { source.storage(for: selectedProfile).1 }
    var captureNotice: String? {
        source.captureNotice(profile: allProfiles ? nil : selectedProfile, recalling: recalling)
    }
    var lastSaved: Date? {
        let date: KeyPath<HistoryStats, Date?> = recalling ? \.lastEncounter : \.lastVisit
        return allProfiles ? source.profileStats.values.compactMap { $0[keyPath: date] }.max() : source.profileStats[selectedProfile]?[keyPath: date]
    }
    func open(_ item: HistorySearchItem) {
        if !allProfiles && nearby == nil {
            source.recordChoice(item, query: recalling ? "recall: " + query : query, results: results)
        }
        source.open(item)
    }
    func delete(_ items: [HistorySearchItem]) {
        source.delete(items) { [weak self] error in self?.searchError = error }
    }
    func showSettings() {
        source.selectedProfile = selectedProfile
        source.showSettings()
    }
    func search() {
        search(clearResults: false)
    }
    private func search(clearResults: Bool) {
        resultLimit = 60
        performSearch()
        if clearResults {
            results = []
            hasMore = false
        }
    }
    func loadMore() { resultLimit += 60; performSearch() }
    private func performSearch() {
        queryTask?.cancel()
        let profiles = allProfiles ? self.profiles.map(\.id) : [selectedProfile]
        let contextTime = recalling ? nearby : nil
        let query = contextTime != nil ? "recall:" : (recalling ? "recall: " + query : query)
        let generation = source.revision, date = dateFilter, site = contextTime == nil ? siteFilter : "", limit = resultLimit
        isSearching = true
        searchError = nil
        queryTask = Task { [weak self] in
            guard let self else { return }
            if !query.isEmpty && limit == 60 {
                do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: Date())
            var after: Date?
            switch date {
            case "today": after = today
            case "yesterday": after = calendar.date(byAdding: .day, value: -1, to: today)
            case "week": after = calendar.date(byAdding: .day, value: -6, to: today)
            default: after = nil
            }
            var before: Date? = date == "yesterday" ? today : nil
            if let contextTime {
                after = contextTime.addingTimeInterval(-300)
                before = contextTime.addingTimeInterval(300)
            }
            var found: [HistorySearchItem] = []
            do {
                for profile in profiles {
                    let (hits, stats) = try await source.repository.browse(profile: profile, query: query, after: after, before: before, host: site, limit: limit + 1, days: source.preferences[profile]?.days ?? 90)
                    guard !Task.isCancelled, source.revision == generation else { return }
                    source.updateStats(stats, profile: profile)
                    found += hits.filter { HistoryPolicy.permits($0.record.url, exclusions: source.preferences[profile]?.exclusions ?? []) }.map { HistoryController.item($0, profile: profile) }
                }
                let recall = RecallQuery(query)
                if recall == nil || recall?.isEmpty == true { found.sort { $0.seen > $1.seen } }
                hasMore = found.count > limit
                results = Array(found.prefix(limit)); isSearching = false
                // Publish ordinary search first; semantic enrichment never blocks the list.
                if !query.isEmpty, recall?.isEmpty != true, !source.isResourceLimited, source.modelReady {
                    source.lastWork = Date()
                    for profile in profiles {
                        guard !Task.isCancelled, !source.isResourceLimited else { return }
                        guard let response = try? await source.worker.send(HistoryRequest("search", profile: profile, query: query, days: source.preferences[profile]?.days ?? 90)), response.error == nil else { continue }
                        guard !Task.isCancelled, source.revision == generation else { return }
                        let urls = Set(found.filter { $0.profile == profile }.map(\.url))
                        let extra = response.hits.filter { hit in
                            let host = URL(string: hit.record.url)?.host ?? ""
                            return (recall != nil || !urls.contains(hit.record.url)) && (after == nil || hit.record.seen >= after!) && (before == nil || hit.record.seen < before!)
                                && (site.isEmpty || host == site || host.hasSuffix("." + site))
                                && HistoryPolicy.permits(hit.record.url, exclusions: source.preferences[profile]?.exclusions ?? [])
                        }.map { HistoryController.item($0, profile: profile) }
                        if recall != nil {
                            let ranked = Set(extra.map(\.url))
                            found.removeAll { $0.profile == profile && ranked.contains($0.url) }
                            found.insert(contentsOf: extra, at: 0)
                        } else { found += extra }
                        results = Array(found.prefix(limit))
                    }
                }
                if profiles.count == 1, let profile = profiles.first, !query.isEmpty, contextTime == nil {
                    let ordered = await source.ranked(Array(found.prefix(limit)), profile: profile, query: query)
                    guard !Task.isCancelled, source.revision == generation else { return }
                    results = ordered
                }
            } catch {
                guard !Task.isCancelled, source.revision == generation else { return }
                isSearching = false; searchError = "History could not be read. Retry to reconnect; your saved data has not been cleared."
            }
        }
    }
}
